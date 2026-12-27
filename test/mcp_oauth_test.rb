# frozen_string_literal: true

require "test_helper"
require "support/mcp_http"
require "tlruby/mcp/oauth"
require "tlruby/mcp/http"

class McpOAuthTest < Minitest::Test
  Failure = TLRuby::MCP::Failure

  class Issuer < McpHTTP::Server
    attr_accessor :metadata_changes, :resource_changes, :token_changes, :callback_query

    private

    def metadata = super.merge(@metadata_changes || {})
    def protected_resource = super.merge(@resource_changes || {})

    def authorize(client, request)
      return super unless @callback_query

      uri = URI(request.query.fetch("redirect_uri"))
      uri.query = @callback_query.call(request.query)
      reply(client, "302 Found", { "Location" => uri.to_s })
    end

    def exchange(client, form)
      return super unless @token_changes
      if @token_changes == :short
        data = JSON.generate(token_type: "Bearer", access_token: SecureRandom.hex(12))
        return client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" \
                            "Content-Length: #{data.bytesize + 1}\r\nConnection: close\r\n\r\n#{data}")
      end

      json(client, { token_type: "Bearer", access_token: SecureRandom.hex(12), expires_in: 3600 }.merge(@token_changes))
    end
  end

  def setup
    @scratch = Dir.mktmpdir("mcp-login")
    @profile = File.join(@scratch, "profile")
    Dir.mkdir(@profile)
    @browser = McpHTTP::Browser.new(File.join(@scratch, "browser"))
    @issuer = Issuer.new
    @oauth = TLRuby::MCP::OAuth.new(name: "remote", folder: @profile, definition: { "url" => @issuer.url },
                                    browser: @browser.path)
  end

  def teardown
    @issuer.close
    FileUtils.remove_entry(@scratch)
  end

  def test_public_registration_pkce_and_private_exchange
    refute @oauth.logged_in?
    assert @oauth.login(timeout: 10.0)
    assert @oauth.logged_in?
    asked = @issuer.authorization_requests.fetch(0).query
    registered = @issuer.requests.find { |request| request.path == "/register" }.json
    assert_equal "none", registered.fetch("token_endpoint_auth_method")
    assert_equal [asked.fetch("redirect_uri")], registered.fetch("redirect_uris")
    refute_includes @browser.opened.first, @issuer.verifiers.first
    assert_operator @issuer.verifiers.first.length, :>=, 43
    assert_empty @issuer.requests.filter_map(&:bearer)
    assert @oauth.logout
    refute @oauth.logged_in?
    assert_empty @issuer.requests.filter_map(&:bearer)
  end

  def test_a_trusted_project_login_does_not_share_grants_with_a_profile_or_sibling
    root = File.join(@scratch, "workspace")
    peer = File.join(@scratch, "sibling")
    [root, peer].each { |path| Dir.mkdir(path) }
    settings = { name: "remote", folder: @profile, definition: { "url" => @issuer.url } }
    assert @oauth.login(timeout: 5.0)
    project = TLRuby::MCP::OAuth.new(**settings, browser: @browser.path, project: root)
    refute project.logged_in?
    assert project.login(timeout: 5.0)
    profile_token, project_token = @issuer.issued_tokens
    refute_equal profile_token, project_token

    ping = lambda do |scope|
      http = TLRuby::MCP::HTTP.new(**settings, project: scope)
      http.exchange({ "id" => 1, "jsonrpc" => "2.0", "method" => "ping" }, timeout: 3.0)
      @issuer.requests.last.bearer
    ensure
      http&.close
    end
    assert_equal profile_token, ping.call(false)
    assert_equal project_token, ping.call(File.join(root, "."))
    assert_raises(TLRuby::MCP::LoginRequired) { ping.call(peer) }
    assert_nil @issuer.requests.last.bearer
    project.logout
    refute project.logged_in?
    assert_equal profile_token, ping.call(false)
    refute_includes File.binread(File.join(@profile, "mcp-auth.json")), project_token
  end

  def test_issuer_resource_and_scope_are_validated_before_browser_or_token
    McpHTTP.run do |other|
      [{ issuer: other.origin }, { code_challenge_methods_supported: ["plain"] },
       { token_endpoint: "#{other.origin}/token" }, { authorization_endpoint: "http://untrusted.invalid/authorize" },
       { registration_endpoint: "#{other.origin}/register" }, { token_endpoint_auth_methods_supported: ["client_secret_post"] },
       { authorization_endpoint: "#{@issuer.origin}/authorize?state=duplicate" }].each do |changes|
        @issuer.metadata_changes = changes
        assert_raises(Failure, changes.keys.inspect) { @oauth.login(timeout: 5.0) }
      end
      @issuer.metadata_changes = {}
      [{ resource: other.url }, { authorization_servers: [] }, { bearer_methods_supported: ["body"] }].each do |changes|
        @issuer.resource_changes = changes
        assert_raises(Failure, changes.keys.inspect) { @oauth.login(timeout: 5.0) }
      end
      assert_empty @browser.opened
      assert_empty other.requests
      assert_empty @issuer.token_requests
      refute @oauth.logged_in?
    end
  end

  def test_missing_or_duplicate_state_and_mixed_error_code_never_reach_the_token_endpoint
    queries = [->(_) { "code=one" }, ->(asked) { "state=#{asked["state"]}&state=again&code=one" },
               ->(asked) { "state=#{asked["state"]}&code=one&code=two" },
               ->(asked) { "state=#{asked["state"]}&code=one&error=access_denied" },
               ->(asked) { "state=#{asked["state"]}&code=one&iss=other" }]
    queries.each do |query|
      @issuer.callback_query = query
      assert_raises(Failure) { @oauth.login(timeout: 5.0) }
      assert_empty @issuer.token_requests
      assert_listener_closed
    end
    assert_equal queries.size, @browser.opened.size
    refute @oauth.logged_in?
  end

  def test_invalid_token_type_lifetime_and_content_leave_prior_grant_intact
    assert @oauth.login(timeout: 5.0)
    file = File.join(@profile, "mcp-auth.json")
    before = File.binread(file)
    [{ expires_in: -1 }, { expires_in: "tomorrow" }, { token_type: "wrong" }, { access_token: "a\r\nb" }].each do |changes|
      @issuer.token_changes = changes
      assert_raises(Failure) { @oauth.login(timeout: 5.0) }
      assert_equal before, File.binread(file)
      assert_listener_closed
    end
    assert @oauth.logged_in?
  end

  def test_a_complete_json_value_in_a_truncated_http_response_is_not_a_grant
    @issuer.token_changes = :short
    assert_raises(Failure) { @oauth.login(timeout: 5.0) }
    refute @oauth.logged_in?
    assert_listener_closed
  end

  def test_grants_returned_for_a_different_resource_are_not_accepted
    @issuer.token_changes = { resource: "#{@issuer.url}-other" }
    assert_raises(Failure) { @oauth.login(timeout: 5.0) }
    refute @oauth.logged_in?
  end

  def test_a_configured_authorization_header_does_not_start_browser_authorization
    server = { "url" => @issuer.url, "headers" => { "Authorization" => SecureRandom.hex(12) } }
    oauth = TLRuby::MCP::OAuth.new(name: "remote", folder: @profile, definition: server, browser: @browser.path)
    assert_raises(Failure) { oauth.login(timeout: 5.0) }
    assert_empty @issuer.requests
    assert_empty @browser.opened
  end

  def test_interrupt_reaps_a_stalled_browser_opener
    opener = File.join(@scratch, "stalled browser")
    marker = File.join(@scratch, "opener.pid")
    File.write(opener, "#!#{RbConfig.ruby}\ntrap('TERM', 'IGNORE')\nFile.write(#{marker.dump}, Process.pid)\nsleep\n",
               perm: 0o700)
    oauth = TLRuby::MCP::OAuth.new(name: "remote", folder: @profile, definition: { "url" => @issuer.url },
                                    browser: opener)
    worker = Thread.new do
      oauth.login(timeout: 10.0)
    rescue Interrupt
      :interrupted
    end
    Timeout.timeout(5) { sleep 0.02 until File.exist?(marker) && !File.empty?(marker) }
    pid = Integer(File.read(marker))
    worker.raise(Interrupt)
    assert worker.join(3)
    assert_equal :interrupted, worker.value
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
    assert_empty @issuer.token_requests
  ensure
    worker&.kill&.join
  end

  def test_interrupt_during_callback_closes_the_listener
    @browser.act("idle")
    worker = Thread.new do
      @oauth.login(timeout: 60.0)
    rescue Interrupt
      :interrupted
    end
    Timeout.timeout(5) { sleep 0.02 until @browser.opened.any? }
    worker.raise(Interrupt)
    assert worker.join(3)
    assert_equal :interrupted, worker.value
    assert_listener_closed
    assert_empty @issuer.token_requests
    refute @oauth.logged_in?
  ensure
    worker&.kill&.join
  end

  private

  def assert_listener_closed
    asked = URI.decode_www_form(URI(@browser.opened.last).query).to_h
    back = URI(asked.fetch("redirect_uri"))
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new(back.hostname, back.port).close }
  end
end
