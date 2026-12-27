# frozen_string_literal: true

require "test_helper"
require "support/mcp_http"
require "support/fake_llm"
require "async"
require "tlruby"
require "tlruby/mcp/http"
require "tlruby/mcp/server"

class McpHTTPTest < Minitest::Test
  def test_login_required_is_distinct_from_permanent_and_transient_failures
    problem = TLRuby::MCP::LoginRequired.new("Log in.")
    assert_kind_of StandardError, problem
    refute_kind_of TLRuby::MCP::Failure, problem
    refute_kind_of IOError, problem
  end
end

class McpStreamTest < Minitest::Test
  HTTP = TLRuby::MCP::HTTP
  Failure = TLRuby::MCP::Failure
  LoginRequired = TLRuby::MCP::LoginRequired
  VERSION = "2025-06-18"

  class FaultServer < McpHTTP::Server
    attr_accessor :fault

    def respond(client, message)
      case @fault
      when :wrong_id then json(client, { jsonrpc: "2.0", id: 42, result: {} })
      when :method_reply then json(client, { jsonrpc: "2.0", id: message["id"], method: "sample", result: {} })
      when :bad_reply then bad(client, "200 OK", "malformed Reply-Secret")
      when :huge then json(client, { jsonrpc: "2.0", id: message["id"], result: { data: "x" * 2_100_000 } })
      when :bad_session then json(client, { jsonrpc: "2.0", id: message["id"], result: {} }, "200 OK",
                                  { "Mcp-Session-Id" => "bad id" })
      when :unavailable then reply(client, "503 Unavailable")
      when :drop then nil
      when :hang then @held.pop
      when :structured
        fields = { tokens: [{ access_token: "short", password: "hidden" }], public: "safe" }
        json(client, { jsonrpc: "2.0", id: message["id"], result: { structuredContent: fields } })
      when :carriage
        answer = JSON.generate(jsonrpc: "2.0", id: message["id"], result: { message: "found" })
        reply(client, "200 OK", { "Content-Type" => "text/event-stream" }, "\uFEFFdata: #{answer}\r\r")
      when :stream
        client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nConnection: close\r\n\r\n")
        client.write(": keep alive\r\n\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n")
        client.write("data: {\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{}}\n\n")
        client.write("event: message\r\ndata: {\"jsonrpc\":\"2.0\",\r\ndata: \"id\":#{message["id"]},")
        client.write("\"result\":{\"message\":\"right\"}}\r\n\r\n")
        @held.pop
      else super
      end
    end
  end

  def setup
    @folder = Dir.mktmpdir("tlruby-http")
    @clients = []
    @server = FaultServer.new(auth: false)
  end

  def teardown
    @clients.each(&:close)
    @server.close
    FileUtils.remove_entry(@folder)
  end

  def options(url: @server.url, headers: nil)
    definition = { "url" => url }
    definition["headers"] = headers if headers
    { name: "remote", folder: @folder, definition: definition }
  end

  def connection(project: false, **settings)
    HTTP.new(**options(**settings), project: project).tap { |client| @clients << client }
  end

  def exchange(client, method = "initialize", id: 7, timeout: 3.0)
    message = { "jsonrpc" => "2.0", "method" => method, "params" => { "protocolVersion" => VERSION } }
    message["id"] = id if id
    client.exchange(message, timeout: timeout)
  end

  def test_json_and_event_stream_replies_and_notification_retain_session_identity
    [:json, :sse].each do |format|
      @server.format = format
      client = connection(headers: { "X-Project" => "fixture" })
      assert_equal VERSION, exchange(client).dig("result", "protocolVersion")
      assert_nil exchange(client, "notifications/initialized", id: nil)
      assert_equal "echo", exchange(client, "tools/list", id: 8).dig("result", "tools", 0, "name")
      first, initialized, list = @server.requests.last(3)
      assert_nil first.headers["mcp-session-id"]
      assert_includes first.headers["accept"], "text/event-stream"
      assert_includes first.headers["accept"], "application/json"
      [initialized, list].each do |request|
        assert_equal "fixture", request.headers["x-project"]
        assert_equal "session-1", request.headers["mcp-session-id"]
        assert_equal VERSION, request.headers["mcp-protocol-version"]
      end
      client.close
      client.close
      assert_raises(IOError) { exchange(client) }
    end
  end

  def test_stream_finishes_at_the_first_matching_reply_not_end_of_stream
    @server.fault = :stream
    reply = exchange(connection, "tools/call", timeout: 1.0)
    assert_equal "right", reply.dig("result", "message")
    assert_equal 1, @server.rpc_requests("tools/call").size
  end

  def test_oversized_wrong_or_malformed_responses_and_transient_failures_never_replay
    { wrong_id: Failure, bad_reply: Failure, huge: Failure, bad_session: Failure,
      unavailable: IOError, drop: IOError, hang: IOError }.each do |fault, error|
      @server.fault = fault
      before = @server.requests.size
      failure = assert_raises(error, fault.to_s) do
        exchange(connection, timeout: fault == :hang ? 0.25 : 2.0)
      end
      refute_includes failure.message, "Reply-Secret"
      assert_equal before + 1, @server.requests.size, "#{fault} replayed a request"
    end
  end

  def test_a_completed_session_is_released_once
    client = connection
    exchange(client)
    2.times { client.close }
    released = @server.requests.select { |request| request.verb == "DELETE" }
    assert_equal ["session-1"], released.map { |request| request.headers["mcp-session-id"] }
  end

  def test_stream_accepts_a_bom_and_carriage_return_event_boundaries
    @server.fault = :carriage
    assert_equal "found", exchange(connection, "tools/call").dig("result", "message")
  end

  def test_sensitive_structured_result_fields_are_hidden_even_for_unknown_short_values
    @server.fault = :structured
    result = exchange(connection, "tools/call").dig("result", "structuredContent")
    assert_equal "safe", result["public"]
    assert_equal ["[redacted]", "[redacted]"], result.dig("tokens", 0).values
  end

  def test_an_untrusted_tls_certificate_is_rejected_before_sending_any_payload
    FakeLLM.run(tls: true) do |url, server|
      client = connection(url: "#{url}/mcp", headers: { "Authorization" => SecureRandom.hex(12) })
      failure = assert_raises(Failure) { exchange(client) }
      assert_match(/TLS/, failure.message)
      assert_empty server.requests
    end
  end

  def test_a_stalled_http_handshake_leaves_the_reactor_and_a_healthy_server_running
    @server.fault = :hang
    connect = lambda do |name, url|
      launch = TLRuby::MCP::Launch.new(name, "profile", { "url" => url }, @folder)
      TLRuby::MCP::Server.new(launch, @folder, Queue.new) { true }
    end
    slow = connect.call("slow", @server.url)
    samples = []
    McpHTTP.run(auth: false) do |other|
      healthy = connect.call("healthy", other.url)
      Async do |task|
        task.with_timeout(5) do
          slow.start
          task.sleep(0.01) until @server.requests.any?
          healthy.start
          heartbeat = task.async do
            10.times do
              task.sleep(0.01)
              samples << slow.status.state
            end
          end
          task.sleep(0.01) while healthy.status.state == :connecting
          heartbeat.wait
        end
      end.wait
      assert_equal [:connecting] * 10, samples
      assert_equal :connected, healthy.status.state
      assert_equal ["echo"], healthy.catalog.keys
      assert_equal 1, @server.requests.size
    ensure
      slow.close
      healthy&.close
    end
  end

  def test_close_interrupts_a_stalled_exchange
    @server.fault = :hang
    client = connection
    worker = Thread.new do
      exchange(client, timeout: 15.0)
    rescue IOError
      :cancelled
    end
    Timeout.timeout(3) { sleep 0.01 until @server.requests.any? }
    client.close
    assert worker.join(1), "cancellation left a request waiting for its full network timeout"
    assert_equal :cancelled, worker.value
  ensure
    worker&.kill&.join
  end

  def test_an_active_authenticated_session_cannot_reuse_a_grant_after_logout
    store = TLRuby::MCP::Credentials.new(**options)
    token = SecureRandom.hex(12)
    store.save(token, expires_at: nil, expected: nil)
    client = connection
    exchange(client)
    assert_equal token, @server.requests.last.bearer
    exchange(connection(project: true))
    assert_nil @server.requests.last.bearer
    store.logout
    before = @server.requests.size
    assert_raises(LoginRequired) { exchange(client, "tools/call") }
    assert_equal before, @server.requests.size, "the old session still contacted the server"
  end

  def test_a_server_request_is_not_a_reply_even_when_it_copies_the_pending_id
    @server.fault = :method_reply
    assert_raises(Failure) { exchange(connection) }
    assert_equal 1, @server.requests.size
  end

  def test_oversized_custom_headers_and_reserved_aliases_fail_before_loading_secrets
    headers = 20.times.to_h { |index| ["X-Input-#{index}", "a" * 1000] }
    assert_raises(Failure) { connection(headers: headers) }
    assert_raises(Failure) { connection(headers: { "Content_Length" => "88" }) }
    assert_raises(Failure) { connection(headers: { "X_Key" => "first", "x-key" => "second" }) }
    assert_empty @server.requests
  end

  def test_insecure_endpoints_and_ambiguous_transport_headers_are_rejected_before_network
    ["http://fixture.invalid/mcp", "http://user:#{SecureRandom.hex(4)}@127.0.0.1/mcp", "#{@server.url}#fragment",
     "ftp://127.0.0.1/mcp", "/relative", "https:///mcp"].each do |url|
      assert_raises(Failure) { connection(url: url) }
    end
    [{ "Host" => "example.invalid" }, { "Authorization" => "one\r\nOther: value" },
     { "X-A" => "1", "x-a" => "2" }, { "Content-Length" => "1" }, { "Mcp-Session-Id" => "fake" },
     { "Proxy-Authorization" => "secret" }, { "bad:name" => "value" }, { "X-Key" => [] }].each do |headers|
      error = assert_raises(Failure) { connection(headers: headers) }
      refute_includes error.message, "secret"
    end
    assert_empty @server.requests
  end

  def test_a_redirect_never_receives_authorization
    McpHTTP.run(auth: false) do |other|
      @server.redirect_to = other.url
      token = SecureRandom.hex(12)
      client = connection(headers: { "Authorization" => "Bearer #{token}" })
      error = assert_raises(Failure) { exchange(client) }
      refute_includes error.message, token
      assert_equal token, @server.requests.first.bearer
      assert_empty other.requests
    end
  end

  def test_redaction_masks_credential_fields_unknown_to_key_mask_and_terminal_controls
    TLRuby::KeyMask::SHARED.add("already-known")
    secret = SecureRandom.hex(10)
    private_text = "Failed https://alice:#{secret}@test.invalid/mcp?tenant=hidden Authorization: Bearer #{secret} " \
                   'token=short {"client_secret":"new-secret","access_token":"at"} ' \
                   "already-\e[31mknown\e[0m\e]52;c;ZXZpbA==\a"
    shown = TLRuby::MCP::Redaction.text(private_text)
    assert_includes shown, "Failed"
    %W[alice #{secret} hidden Bearer short new-secret "at" known \e ZXZpbA==].each { |value| refute_includes shown, value }
  end
end
