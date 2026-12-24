# frozen_string_literal: true

require "json"
require "open3"
require "openssl"
require "socket"
require "tmpdir"

# A local HTTP server that streams scripted Anthropic answers and records what
# it was asked. Connections stay open unless a reply says otherwise.
class FakeLLM
  EXE = File.expand_path("../../exe/tlruby", __dir__)

  # +finish+ is what happens after the chunks are written:
  #   :keep      the response ends and the connection stays open
  #   :close     the response ends and the server closes the idle connection
  #   :sever     like :close, but a TLS connection ends without its goodbye
  #   :truncate  the connection closes before the response ends
  #   :hang      the response never ends
  #   :drop      the connection closes without any response byte
  Reply = Struct.new(:status, :chunks, :finish, keyword_init: true)
  Request = Struct.new(:request_line, :headers, :body, :connection, keyword_init: true) do
    def json = JSON.parse(body)
  end

  attr_reader :url, :requests, :connections, :cert_store

  def self.run(*replies, text: nil, tls: false)
    replies = [reply(text_events(text))] if text
    server = new(replies, tls: tls)
    begin
      yield server.url, server
    ensure
      server.stop
    end
  end

  # A successful streamed reply made of +events+, one write per event.
  def self.reply(events, finish: :keep, status: 200)
    Reply.new(status: status, chunks: events.map { |event| sse(event) }, finish: finish)
  end

  # A reply made of exactly these writes.
  def self.raw(*chunks, status: 200, finish: :keep)
    Reply.new(status: status, chunks: chunks, finish: finish)
  end

  def self.sse(event) = "event: #{event.fetch(:type)}\ndata: #{JSON.generate(event)}\n\n"

  def self.message_start(usage = { input_tokens: 12, output_tokens: 1 }, model: "claude-opus-5-5")
    { type: "message_start", message: { id: "msg_test", type: "message", role: "assistant", model: model, content: [], usage: usage } }
  end

  def self.block(index, content_block, *deltas)
    [{ type: "content_block_start", index: index, content_block: content_block },
     *deltas.map { |delta| { type: "content_block_delta", index: index, delta: delta } },
     { type: "content_block_stop", index: index }]
  end

  def self.text_block(index, *pieces)
    block(index, { type: "text", text: "" }, *pieces.map { |piece| { type: "text_delta", text: piece } })
  end

  def self.message_end(stop_reason = "end_turn", usage = { output_tokens: 5 })
    [{ type: "message_delta", delta: { stop_reason: stop_reason }, usage: usage }, { type: "message_stop" }]
  end

  def self.text_events(*pieces, stop_reason: "end_turn")
    [message_start, *text_block(0, *pieces), *message_end(stop_reason)]
  end

  # Arguments that are a String are sent as they are, as the text of the JSON.
  def self.tool_block(index, id, name, arguments)
    json = arguments.is_a?(String) ? arguments : JSON.generate(arguments)
    block(index, { type: "tool_use", id: id, name: name, input: {} }, { type: "input_json_delta", partial_json: json })
  end

  # A reply in which the model calls tools, each given as [id, name, arguments].
  def self.tool_events(*calls)
    blocks = calls.each_with_index.flat_map { |(id, name, arguments), index| tool_block(index, id, name, arguments) }
    [message_start, *blocks, *message_end("tool_use")]
  end

  # Runs the real exe/tlruby against +url+ with a temporary HOME.
  # Returns stdout, stderr and the process status. +spawn+ takes what
  # Process.spawn does, such as chdir.
  def self.tlruby(url, *args, stdin: "", env: {}, home: nil, command: EXE, **spawn)
    Dir.mktmpdir("tlruby-home") do |temporary|
      out, err, status = Open3.capture3(environment(url, home || temporary, env), command, *args,
                                        stdin_data: stdin, binmode: true, **spawn)
      [out.force_encoding(Encoding::UTF_8), err.force_encoding(Encoding::UTF_8), status]
    end
  end

  def self.environment(url, home, extra = {})
    { "HOME" => home, "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url,
      "PI_CODING_AGENT_DIR" => nil }.merge(extra)
  end

  def initialize(replies, tls: false)
    @replies = replies
    @requests = []
    @connections = 0
    @lock = Mutex.new
    @threads = []
    @sockets = []
    tcp = TCPServer.new("127.0.0.1", 0)
    @server = tls ? tls_server(tcp) : tcp
    @url = "#{tls ? "https" : "http"}://127.0.0.1:#{tcp.addr[1]}"
    @acceptor = Thread.new { accept }
  end

  def stop
    @acceptor.kill.join
    @lock.synchronize { @threads.dup }.each { |thread| thread.kill.join }
    @sockets.each(&:close)
    @server.close
  end

  private

  def tls_server(tcp)
    key = OpenSSL::PKey::EC.generate("prime256v1")
    certificate = self_signed(key)
    @cert_store = OpenSSL::X509::Store.new
    @cert_store.add_cert(certificate)
    context = OpenSSL::SSL::SSLContext.new
    context.add_certificate(certificate, key)
    OpenSSL::SSL::SSLServer.new(tcp, context)
  end

  def self_signed(key)
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = 1
    certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
    certificate.public_key = key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 3600
    factory = OpenSSL::X509::ExtensionFactory.new(certificate, certificate)
    certificate.add_extension(factory.create_extension("subjectAltName", "IP:127.0.0.1"))
    certificate.sign(key, "SHA256")
  end

  def accept
    loop do
      socket = @server.accept
      @lock.synchronize do
        @connections += 1
        @sockets << socket
        @threads << Thread.new(socket, @connections) { |client, number| serve(client, number) }
      end
    rescue OpenSSL::SSL::SSLError
      # The client refused the certificate; keep accepting.
    end
  end

  def serve(socket, connection)
    while (request = read_request(socket, connection))
      reply = @lock.synchronize do
        @requests << request
        @replies.size > 1 ? @replies.shift : @replies.first
      end
      # A reply that depends on what was asked, such as a model that repeats a
      # call it cannot see the answer to.
      reply = reply.call(request) if reply.respond_to?(:call)
      break unless answer(socket, reply)
    end
    socket.close unless socket.closed?
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    # The client went away, which several tests do on purpose.
    socket.close
  end

  def read_request(socket, connection)
    request_line = socket.gets or return
    headers = {}
    while (line = socket.gets) && line != "\r\n"
      name, value = line.split(":", 2)
      headers[name.downcase] = value.strip
    end
    body = socket.read(headers.fetch("content-length", "0").to_i)
    Request.new(request_line: request_line.strip, headers: headers, body: body.force_encoding(Encoding::UTF_8),
                connection: connection)
  end

  # Returns whether the connection can take another request.
  def answer(socket, reply)
    return false if reply.finish == :drop

    type = reply.status == 200 ? "text/event-stream" : "application/json"
    socket.write("HTTP/1.1 #{reply.status} Scripted\r\nContent-Type: #{type}\r\nTransfer-Encoding: chunked\r\n\r\n")
    reply.chunks.each do |chunk|
      socket.write("#{chunk.bytesize.to_s(16)}\r\n", chunk, "\r\n") unless chunk.empty?
      socket.flush
    end
    return false if reply.finish == :truncate

    sleep if reply.finish == :hang
    socket.write("0\r\n\r\n")
    socket.flush
    socket.to_io.close if reply.finish == :sever
    reply.finish == :keep
  end
end
