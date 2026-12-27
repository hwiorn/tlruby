# frozen_string_literal: true

# A streamable HTTP MCP server with its own OAuth authorization server, and a
# fake browser, all on 127.0.0.1 on a port the system picks. Every identity and
# token here is made up on the spot and means nothing anywhere else.

require "digest"
require "json"
require "rbconfig"
require "securerandom"
require "socket"
require "timeout"
require "uri"

module McpHTTP
  Request = Struct.new(:verb, :path, :query, :headers, :body) do
    def json = JSON.parse(body)

    # The JSON-RPC method of an MCP request, nil for anything else.
    def rpc = (json["method"] if path == "/mcp" && verb == "POST")

    def bearer = headers["authorization"]&.delete_prefix("Bearer ")

    def form = URI.decode_www_form(body).to_h
  end

  # +auth+ false serves MCP with no token at all. +format+ is :json or :sse,
  # the two forms a streamable HTTP answer may take.
  class Server
    ECHO = { name: "echo", description: "Echoes the text.",
             inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] } }.freeze

    attr_accessor :tools, :format, :reject_calls
    # :grant, :hang, :drop, :garbage, :no_token or :refused.
    attr_accessor :token_mode
    # An address every MCP request is sent on to with a 307.
    attr_accessor :redirect_to
    attr_reader :issued_tokens, :issued_codes, :verifiers, :secrets

    def initialize(auth: true, format: :json, tools: [ECHO])
      @auth = auth
      @format = format
      @tools = tools
      @token_mode = :grant
      @reject_calls = false
      @requests = []
      @issued_tokens = []
      @valid_tokens = []
      @issued_codes = []
      @verifiers = []
      @secrets = []
      @codes = {}
      @clients = {}
      @lock = Mutex.new
      @held = Queue.new
      @threads = []
      @socket = TCPServer.new("127.0.0.1", 0)
      @accepting = Thread.new { accept }
    end

    def origin = "http://127.0.0.1:#{@socket.addr[1]}"

    def url = "#{origin}/mcp"

    def requests = @lock.synchronize { @requests.dup }

    def rpc_requests(method) = requests.select { |request| request.rpc == method }

    def authorization_requests = requests.select { |request| request.path == "/authorize" }

    def token_requests = requests.select { |request| request.path == "/token" }

    # Every access token handed out so far stops working.
    def revoke! = @lock.synchronize { @valid_tokens.clear }

    def close
      @held.close
      @accepting.kill.join
      @socket.close
      @threads.each { |thread| thread.join(2) || thread.kill }
    end

    private

    def accept
      loop do
        connection = @socket.accept
        @threads << Thread.new(connection) { |client| serve(client) }
      end
    end

    def serve(client)
      request = read(client) or return
      @lock.synchronize { @requests << request }
      answer(client, request)
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError
      # The caller went away, which some tests make it do.
    ensure
      client.close unless client.closed?
    end

    def read(client)
      line = client.gets or return
      verb, target, = line.split
      headers = {}
      while (header = client.gets) && header != "\r\n"
        name, value = header.split(":", 2)
        headers[name.downcase] = value.strip
      end
      body = client.read(headers.fetch("content-length", "0").to_i)
      path, query = target.split("?", 2)
      Request.new(verb, path, URI.decode_www_form(query.to_s).to_h, headers, body.to_s)
    end

    def answer(client, request)
      case request.path
      when "/mcp" then mcp(client, request)
      when %r{\A/\.well-known/oauth-protected-resource} then json(client, protected_resource)
      when %r{\A/\.well-known/(oauth-authorization-server|openid-configuration)} then json(client, metadata)
      when "/register" then register(client, request)
      when "/authorize" then authorize(client, request)
      when "/token" then token(client, request)
      else reply(client, "404 Not Found")
      end
    end

    def protected_resource = { resource: url, authorization_servers: [origin], bearer_methods_supported: ["header"] }

    def metadata
      { issuer: origin, authorization_endpoint: "#{origin}/authorize", token_endpoint: "#{origin}/token",
        registration_endpoint: "#{origin}/register", response_types_supported: ["code"],
        grant_types_supported: ["authorization_code"], code_challenge_methods_supported: ["S256"],
        token_endpoint_auth_methods_supported: ["none"] }
    end

    def register(client, request)
      id = "client-#{SecureRandom.hex(8)}"
      @lock.synchronize { @clients[id] = request.json.fetch("redirect_uris") }
      json(client, request.json.merge("client_id" => id), "201 Created")
    end

    def authorize(client, request)
      asked = request.query
      fit = asked["response_type"] == "code" && asked["code_challenge_method"] == "S256" &&
            !asked["code_challenge"].to_s.empty? && !asked["state"].to_s.empty? &&
            @clients.key?(asked["client_id"]) && loopback?(asked["redirect_uri"])
      return reply(client, "400 Bad Request") unless fit

      code = "code-#{SecureRandom.hex(16)}"
      @lock.synchronize do
        @codes[code] = asked
        @issued_codes << code
      end
      location = URI(asked["redirect_uri"])
      location.query = URI.encode_www_form(code: code, state: asked["state"])
      reply(client, "302 Found", { "Location" => location.to_s })
    end

    def loopback?(redirect)
      uri = URI(redirect.to_s)
      uri.scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].include?(uri.host)
    end

    def token(client, request)
      form = request.form
      @lock.synchronize { @verifiers << form["code_verifier"] if form["code_verifier"] }
      case @token_mode
      when :hang then @held.pop
      when :drop then nil
      when :garbage then bad(client, "200 OK", "not json MALFORMED-SECRET-#{secret}")
      when :no_token then bad(client, "200 OK", JSON.generate(token_type: "Bearer", note: "MALFORMED-SECRET-#{secret}"))
      when :refused
        bad(client, "400 Bad Request",
            JSON.generate(error: "invalid_grant", error_description: "MALFORMED-SECRET-#{secret}"))
      else exchange(client, form)
      end
    end

    def secret
      made = SecureRandom.hex(8)
      @lock.synchronize { @secrets << made }
      made
    end

    def bad(client, status, body) = reply(client, status, { "Content-Type" => "application/json" }, body)

    def exchange(client, form)
      asked = @lock.synchronize { @codes.delete(form["code"]) }
      return json(client, { error: "invalid_grant" }, "400 Bad Request") unless asked && matches?(asked, form)

      access = "mcp-access-#{SecureRandom.hex(16)}"
      @lock.synchronize do
        @issued_tokens << access
        @valid_tokens << access
      end
      json(client, { access_token: access, token_type: "Bearer", expires_in: 3600 })
    end

    def matches?(asked, form)
      challenge = [Digest::SHA256.digest(form["code_verifier"].to_s)].pack("m0").tr("+/", "-_").delete("=")
      form["grant_type"] == "authorization_code" && challenge == asked["code_challenge"] &&
        form["client_id"] == asked["client_id"] && form["redirect_uri"] == asked["redirect_uri"]
    end

    def mcp(client, request)
      return reply(client, "307 Temporary Redirect", { "Location" => @redirect_to }) if @redirect_to
      return reply(client, "200 OK") if request.verb == "DELETE"
      return reply(client, "405 Method Not Allowed") unless request.verb == "POST"
      return challenge(client) unless admitted?(request)
      return challenge(client) if @reject_calls && request.rpc == "tools/call"

      message = request.json
      return reply(client, "202 Accepted") unless message.key?("id") && message.key?("method")

      respond(client, message)
    end

    def admitted?(request) = !@auth || @lock.synchronize { @valid_tokens.include?(request.bearer) }

    def challenge(client)
      reply(client, "401 Unauthorized",
            { "WWW-Authenticate" => %(Bearer resource_metadata="#{origin}/.well-known/oauth-protected-resource") })
    end

    def respond(client, message)
      body = { jsonrpc: "2.0", id: message["id"] }.merge(outcome(message))
      return json(client, body, "200 OK", { "Mcp-Session-Id" => "session-1" }) if @format == :json

      reply(client, "200 OK", { "Content-Type" => "text/event-stream", "Mcp-Session-Id" => "session-1" },
            "event: message\ndata: #{JSON.generate(body)}\n\n")
    end

    def outcome(message)
      case message["method"]
      when "initialize"
        { result: { protocolVersion: message.dig("params", "protocolVersion"), capabilities: { tools: {} },
                    serverInfo: { name: "fake-remote", version: "1" } } }
      when "ping" then { result: {} }
      when "tools/list" then { result: { tools: @tools } }
      when "tools/call"
        { result: { content: [{ type: "text", text: "echoed: #{message.dig("params", "arguments", "text")}" }] } }
      else { error: { code: -32_601, message: "Method not found" } }
      end
    end

    def json(client, body, status = "200 OK", headers = {})
      reply(client, status, { "Content-Type" => "application/json" }.merge(headers), JSON.generate(body))
    end

    def reply(client, status, headers = {}, body = "")
      lines = headers.merge("Content-Length" => body.bytesize.to_s, "Connection" => "close")
      client.write("HTTP/1.1 #{status}\r\n#{lines.map { |name, value| "#{name}: #{value}\r\n" }.join}\r\n#{body}")
    end
  end

  # A program that stands where the user's browser would. tlruby starts it
  # through BROWSER or xdg-open with the address to open. +mode+ says what the
  # person at it does: "grant", "twice" (the callback is asked for twice),
  # "deny", "wrong_state", "replay" (an earlier callback is sent instead),
  # "fail" (the program cannot open) or "idle" (nothing is ever done).
  class Browser
    SCRIPT = <<~'RUBY'
      require "json"
      require "net/http"
      require "uri"

      here = __dir__
      address = ARGV.fetch(-1)
      asked = URI.decode_www_form(URI(address).query.to_s).to_h
      log = ->(entry) { File.open(File.join(here, "log"), "a") { |file| file.puts(JSON.generate(entry)) } }
      mode, earlier = JSON.parse(File.read(File.join(here, "mode"))).values_at("mode", "query")
      log.call(opened: address)
      exit 1 if mode == "fail"
      exit 0 if mode == "idle"

      back = URI(asked.fetch("redirect_uri"))
      answer = URI(Net::HTTP.get_response(URI(address)).fetch("location"))
      given = URI.decode_www_form(answer.query).to_h
      case mode
      when "deny" then answer.query = URI.encode_www_form(error: "access_denied", state: asked.fetch("state"))
      when "wrong_state" then answer.query = URI.encode_www_form(given.merge("state" => "not-the-state"))
      when "replay" then answer = back.dup.tap { |uri| uri.query = earlier }
      end
      (mode == "twice" ? 2 : 1).times do
        response = Net::HTTP.get_response(answer)
        log.call(callback: answer.query, status: response.code)
      rescue IOError, SystemCallError => error
        log.call(callback: answer.query, error: error.class.name)
      end
    RUBY

    attr_reader :path

    def initialize(folder)
      @folder = folder
      Dir.mkdir(folder)
      script = File.join(folder, "browser.rb")
      File.write(script, "#!#{RbConfig.ruby}\n#{SCRIPT}")
      File.chmod(0o700, script)
      @path = File.join(folder, "xdg-open")
      File.symlink(script, @path)
      File.symlink(script, File.join(folder, "open"))
      act("grant")
    end

    def act(mode, query: nil) = File.write(File.join(@folder, "mode"), JSON.generate(mode: mode, query: query))

    # The environment that makes a child open its pages here.
    def environment = { "BROWSER" => @path, "PATH" => "#{@folder}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}" }

    def entries
      file = File.join(@folder, "log")
      File.exist?(file) ? File.readlines(file).map { |line| JSON.parse(line) } : []
    end

    def opened = entries.filter_map { |entry| entry["opened"] }

    def callbacks = entries.select { |entry| entry.key?("callback") }
  end

  # A started command whose output is read while it runs, in a process group of
  # its own so that only it and what it started are ever ended.
  class Command
    attr_reader :pid

    def initialize(env, argv, chdir:)
      @out, out = IO.pipe
      @err, err = IO.pipe
      @pid = Process.spawn(env, *argv, in: File::NULL, out: out, err: err, chdir: chdir, pgroup: true)
      out.close
      err.close
      @readers = [@out, @err].map { |io| Thread.new { io.read } }
      @waiter = Process.detach(@pid)
    end

    def interrupt = Process.kill("INT", @pid)

    # [stdout, stderr, status]. Raises Timeout::Error, having ended the group,
    # when the command is still running after +within+ seconds.
    def finish(within: 30)
      unless @waiter.join(within)
        stop
        raise Timeout::Error, "still running after #{within}s: #{@readers.map(&:value).join}"
      end
      [*@readers.map { |reader| reader.value.force_encoding(Encoding::UTF_8) }, @waiter.value]
    end

    def stop
      Process.kill("KILL", -@pid)
    rescue Errno::ESRCH
      # It has already ended.
    ensure
      @waiter.join
    end
  end

  # Yields a server and closes it.
  def self.run(**options)
    server = Server.new(**options)
    yield server
  ensure
    server&.close
  end

  # Writes the mcp.json of a profile or project folder: names to addresses.
  def self.configure(folder, servers)
    File.write(File.join(folder, "mcp.json"),
               JSON.generate(mcpServers: servers.transform_values { |url| { url: url } }))
  end

  # A launcher of exe/tlruby that gives a login +seconds+ to be answered, passed
  # as the `mcp_login_seconds:` argument of CLI.run. Returns its path.
  def self.impatient_launcher(folder, seconds:)
    path = File.join(folder, "tlruby_with_short_login_wait")
    library = File.expand_path("../../lib/tlruby", __dir__)
    File.write(path, "#!#{RbConfig.ruby}\nrequire #{library.inspect}\n" \
                     "exit TLRuby::CLI.run(ARGV, mcp_login_seconds: #{Float(seconds)})\n")
    File.chmod(0o700, path)
    path
  end
end
