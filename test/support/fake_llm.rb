# frozen_string_literal: true

require_relative "clean_environment"
require "fileutils"
require "json"
require "open3"
require "openssl"
require "socket"
require "tmpdir"

# A local HTTP server that streams scripted Anthropic answers and records what
# it was asked. Connections stay open unless a reply says otherwise.
class FakeLLM
  EXE = File.expand_path("../../exe/tlruby", __dir__)
  # What tlruby keeps under HOME once it has said that tools run without asking.
  NOTICE_MARKER = ".tlruby/agent/tools-notice-shown"

  # +finish+ is what happens after the chunks are written:
  #   :keep      the response ends and the connection stays open
  #   :close     the response ends and the server closes the idle connection
  #   :sever     like :close, but a TLS connection ends without its goodbye
  #   :truncate  the connection closes before the response ends
  #   :hang      the response never ends
  #   :drop      the connection closes without any response byte
  #   :silent    the server takes the request and never answers
  # +pause+ is the seconds the server waits before each chunk.
  Reply = Struct.new(:status, :chunks, :finish, :headers, :pause, keyword_init: true)
  Request = Struct.new(:request_line, :headers, :body, :connection, keyword_init: true) do
    def json = JSON.parse(body)

    # As +json+, without the session facts tlruby puts before a first message:
    # for tests of what else a request carries.
    def spoken
      json.tap do |sent|
        %w[messages input].each { |list| sent[list]&.reject! { |said| FakeLLM.facts?(said) } }
      end
    end

    # The text of each message of the user's side, without the notes tlruby puts
    # behind them: a message typed before a run had quite ended has one behind
    # it, so the last message of a request need not be what was typed last.
    def user_texts
      json.fetch("messages").filter_map do |message|
        next unless message["role"] == "user"

        content = message.fetch("content")
        blocks = content.is_a?(String) ? [content] : content.filter_map { |block| block["text"] }
        words = blocks.reject { |text| FakeLLM.note?(text) }
        words.join unless words.empty? && !blocks.empty?
      end
    end

    # What the user said last.
    def last_said = user_texts.reject(&:empty?).last
  end

  NOTE_OPENINGS = ["<tlruby-note>\n", "<todo-list>\n"].freeze

  def self.note?(text) = NOTE_OPENINGS.any? { |opening| text.start_with?(opening) }

  def self.facts?(said)
    content = said["content"]
    content = content.first["text"] if content.is_a?(Array)
    content.to_s.start_with?("<tlruby-note>\nSession facts.\n")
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
  def self.reply(events, finish: :keep, status: 200, pause: nil)
    Reply.new(status: status, chunks: events.map { |event| sse(event) }, finish: finish, pause: pause)
  end

  # A reply made of exactly these writes, with these response headers.
  def self.raw(*chunks, status: 200, finish: :keep, headers: {})
    Reply.new(status: status, chunks: chunks, finish: finish, headers: headers)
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

  # Standard error without the line that names a model the catalog does not
  # list, which a test with a made-up model name does not ask about.
  def self.but_unlisted(err) = err.lines.grep_v(/\AWarning: tlruby knows nothing of /).join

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

  # The environment of a command that talks to +url+ from +home+. Unless it is
  # the +first_run+, +home+ is marked as told that tools run without asking.
  def self.environment(url, home, extra = {}, first_run: false)
    mark_told(home) unless first_run
    { "HOME" => home, "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url,
      "OPENAI_API_KEY" => nil, "OPENAI_BASE_URL" => nil, "OPENAI_API" => nil,
      "PI_CODING_AGENT_DIR" => nil }.merge(extra)
  end

  # Marks +home+, once, as one where tlruby has said that tools run without
  # asking. Folders and file are private, as tlruby makes them.
  def self.mark_told(home)
    marker = File.join(home, NOTICE_MARKER)
    return if home.empty? || File.exist?(marker)

    FileUtils.mkdir_p(File.dirname(marker), mode: 0o700)
    File.write(marker, "", perm: 0o600)
  rescue Errno::EACCES, Errno::ENOTDIR
    # A test made this HOME unusable: tlruby cannot record there either.
  end

  # A Chat Completions server sends data lines that name no event.
  def self.data(object) = "data: #{JSON.generate(object)}\n\n"

  def self.chunk(delta = {}, finish: nil, **extra)
    { id: "chatcmpl-test", object: "chat.completion.chunk", model: "gpt-test",
      choices: [{ index: 0, delta: delta, finish_reason: finish }], **extra }
  end

  def self.completion(chunks, done: true, finish: :keep)
    raw(*chunks.map { |chunk| data(chunk) }, *("data: [DONE]\n\n" if done), finish: finish)
  end

  def self.completion_text(*pieces, finish: "stop")
    [*pieces.map { |piece| chunk({ content: piece }) }, chunk({}, finish: finish)]
  end

  # The chunks of calls, each given as [id, name, arguments].
  def self.completion_calls(*calls)
    deltas = calls.each_with_index.map do |(id, name, arguments), index|
      chunk({ tool_calls: [{ index: index, id: id, type: "function",
                             function: { name: name, arguments: JSON.generate(arguments) } }] })
    end
    [*deltas, chunk({}, finish: "tool_calls")]
  end

  # The events of one message item of the Responses API.
  def self.message_item(index, *pieces, id: "msg_#{index}", phase: nil)
    item = { type: "message", id: id, role: "assistant", phase: phase }.compact
    text = { type: "output_text", text: pieces.join, annotations: [] }
    [{ type: "response.output_item.added", output_index: index, item: item.merge(content: []) },
     *pieces.map { |piece| { type: "response.output_text.delta", output_index: index, delta: piece } },
     { type: "response.output_item.done", output_index: index, item: item.merge(content: [text]) }]
  end

  def self.call_item(index, call_id, name, arguments, id: "fc_#{index}")
    item = { type: "function_call", id: id, call_id: call_id, name: name }
    [{ type: "response.output_item.added", output_index: index, item: item.merge(arguments: "") },
     { type: "response.function_call_arguments.delta", output_index: index, delta: arguments },
     { type: "response.function_call_arguments.done", output_index: index, arguments: arguments },
     { type: "response.output_item.done", output_index: index, item: item.merge(arguments: arguments) }]
  end

  def self.response_end(status = "completed", type: "response.#{status}", usage: {}, **response)
    counts = { input_tokens: 12, output_tokens: 5, total_tokens: 17 }.merge(usage)
    { type: type, response: { id: "resp_test", status: status, usage: counts, **response } }
  end

  def self.response(*items, final: response_end)
    reply([{ type: "response.created", response: { id: "resp_test" } }, *items.flatten(1), final])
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
    # A client killed while it was sending leaves no whole request.
    size = headers.fetch("content-length", "0").to_i
    body = socket.read(size)
    return unless body && body.bytesize == size

    Request.new(request_line: request_line.strip, headers: headers, body: body.force_encoding(Encoding::UTF_8),
                connection: connection)
  end

  # Returns whether the connection can take another request.
  def answer(socket, reply)
    return false if reply.finish == :drop

    sleep if reply.finish == :silent
    type = reply.status == 200 ? "text/event-stream" : "application/json"
    extra = reply.headers.to_h.map { |name, value| "#{name}: #{value}\r\n" }.join
    socket.write("HTTP/1.1 #{reply.status} Scripted\r\nContent-Type: #{type}\r\n#{extra}Transfer-Encoding: chunked\r\n\r\n")
    reply.chunks.each do |chunk|
      sleep reply.pause if reply.pause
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

# Streams one request from an LLM client at a FakeLLM server. A test class
# gives the client's class as +client_class+.
module ClientDriver
  Tool = Data.define(:name, :description, :parameters)
  KEY = "sk-test-openai-key"

  def user(content) = TLRuby::LLM::UserMessage.new(content: content)

  def text(string) = TLRuby::LLM::Text.new(string)

  def image = TLRuby::LLM::Image.new(data: "aGk=", mime_type: "image/png")

  def call(id, arguments = { "path" => "a" }) = TLRuby::LLM::ToolCall.new(id: id, name: "read", arguments: arguments)

  def result(id, *content, is_error: false)
    TLRuby::LLM::ToolResultMessage.new(tool_call_id: id, tool_name: "read", content: content, is_error: is_error)
  end

  def with_client(url, klass: client_class, **options)
    http = TLRuby::LLM::HTTP.new
    yield klass.new(api_key: options.fetch(:api_key, KEY), http: http, base_url: url,
                    **options.except(:api_key))
  ensure
    http&.close
  end

  # Returns [message, events as hashes, requests].
  def stream(*replies, messages: [user("hi")], model: "gpt-test", path: "/v1", client: {}, **request)
    FakeLLM.run(*replies) do |url, server|
      events = []
      message = with_client("#{url}#{path}", **client) do |llm|
        llm.stream(TLRuby::LLM::Request.new(model: model, messages: messages, **request)) do |event|
          events << event.to_h
        end
      end
      [message, events, server.requests]
    end
  end

  def content(message) = message.content.map(&:to_h)

  def types(events) = events.map { |event| event[:type] }

  def assert_failed(message, events, text)
    assert_equal ["error", text], [message.stop_reason, message.error_message]
    assert_equal ["error", "error", text],
                 [events.last[:type], events.last[:reason], events.last[:error][:errorMessage]]
  end

  # Runs outside this process, so that the RBS runtime check, which adds its own
  # time to every call, is never part of what is measured.
  def seconds_to_stream(library_file, class_name, reply)
    script = <<~RUBY
      require "#{library_file}"
      http = TLRuby::LLM::HTTP.new
      client = TLRuby::LLM::#{class_name}.new(api_key: "test-key", base_url: ARGV.fetch(0), http: http)
      request = TLRuby::LLM::Request.new(model: "m", messages: [TLRuby::LLM::UserMessage.new(content: "hi")])
      deltas = 0
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      message = client.stream(request) { |event| deltas += 1 if event.type == "text_delta" }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      puts deltas, message.content.fetch(0).text.length, elapsed
    RUBY
    FakeLLM.run(reply) do |url|
      out, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script, url)
      assert status.success?, out
      deltas, length, elapsed = out.split
      assert_equal %w[20000 100000], [deltas, length], out
      elapsed.to_f
    end
  end
end
