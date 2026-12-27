# frozen_string_literal: true

require "test_helper"
require "support/fake_llm"
require "support/mcp_http"
require "tlruby/tools/policy"

require "fileutils"
require "tmpdir"

class McpLoginTest < Minitest::Test
  # A home with a profile whose mcp.json names the servers, a project folder
  # with nothing in it, and a browser of the test's.
  World = Struct.new(:home, :project, :browser, :scratch) do
    def profile = File.join(home, ".tlruby/agent")

    def environment(url, extra = {})
      FakeLLM.environment(url, home, browser.environment.merge(extra), first_run: false)
    end

    def start(*args, exe: FakeLLM::EXE, llm: "http://127.0.0.1:9", env: {})
      McpHTTP::Command.new(environment(llm, env), [exe, *args], chdir: project)
    end

    def tlruby(*args, **options) = start(*args, **options).finish

    # The files under the home that hold an access token, with their bytes.
    def credentials
      Dir.glob("**/*", File::FNM_DOTMATCH, base: home).filter_map do |name|
        path = File.join(home, name)
        next unless File.file?(path)

        bytes = File.binread(path)
        [path, bytes] if bytes.include?("mcp-access-")
      end.to_h
    end
  end

  def in_world(servers)
    Dir.mktmpdir("tlruby-mcp-login") do |scratch|
      home = File.join(scratch, "home")
      project = File.join(scratch, "project")
      world = World.new(home, project, McpHTTP::Browser.new(File.join(scratch, "browser")), scratch)
      [world.profile, project].each { |folder| FileUtils.mkdir_p(folder) }
      McpHTTP.configure(world.profile, servers)
      yield world
    end
  end

  def log_in(world, name = "remote", **options)
    out, err, status = world.tlruby("mcp", "login", name, **options)
    assert_equal 0, status.exitstatus, "login of #{name} failed:\n#{out}#{err}"
    out + err
  end

  # One print-mode turn in which the model calls the remote echo tool and then
  # answers. Returns [stderr, the model requests].
  def turn_calling_echo(world, name = "remote")
    # Print mode cannot ask. This throwaway profile already permits this
    # exact echo, through the same policy and final arguments as the CLI.
    policy = TLRuby::Tools::Policy.new(cwd: world.project, folder: world.profile,
                                       session_id: -> { "fixture" }, confirm: ->(*) { :always })
    call = TLRuby::LLM::ToolCall.new(id: "toolu_1", name: "mcp__#{name}__echo", arguments: { "text" => "ruby" })
    assert_kind_of TLRuby::Tools::Policy::Permit, policy.permit(call, nil)
    replies = [FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "mcp__#{name}__echo", { text: "ruby" }])),
               FakeLLM.reply(FakeLLM.text_events("done"))]
    FakeLLM.run(*replies) do |url, server|
      out, err, status = world.tlruby("-p", "echo ruby", llm: url)
      assert_equal ["done\n", 0], [out, status.exitstatus], err
      return [err, server.requests]
    end
  end

  # One print-mode turn that only answers. Returns [stderr, the model request].
  def plain_turn(world, env: {})
    FakeLLM.run(text: "still here") do |url, llm|
      out, err, status = world.tlruby("-p", "hello", llm: url, env: env)
      assert_equal ["still here\n", 0], [out, status.exitstatus], err
      return [err, llm.requests.first]
    end
  end

  def tool_names(request) = request.json.fetch("tools").map { |tool| tool.fetch("name") }

  def tool_result(request) = request.json.fetch("messages").last.fetch("content").find { |b| b["type"] == "tool_result" }

  def redirect_of(address) = URI(URI.decode_www_form(URI(address).query).to_h.fetch("redirect_uri"))

  def assert_closed(address)
    back = redirect_of(address)
    assert_raises(Errno::ECONNREFUSED, "the listener at #{back} is still open") do
      TCPSocket.new(back.hostname, back.port).close
    end
  end

  # No file under the home or the project holds one of the +secrets+.
  def assert_nothing_kept(world, secrets)
    [world.home, world.project].each do |root|
      Dir.glob("**/*", File::FNM_DOTMATCH, base: root).each do |name|
        path = File.join(root, name)
        next unless File.file?(path)

        bytes = File.binread(path)
        secrets.each { |secret| refute_includes bytes, secret, "#{path} keeps a callback secret" }
      end
    end
  end

  def assert_private(output, server)
    (server.issued_tokens + server.issued_codes + server.verifiers + server.secrets).each do |secret|
      refute_includes output, secret
    end
  end

  # allium:tlruby-mcp-oauth
  def test_browser_login_enables_an_authenticated_http_tool
    McpHTTP.run(format: :sse) do |server|
      McpHTTP.run do |other|
        in_world("remote" => server.url, "other" => other.url) do |world|
          output = log_in(world)

          assert_equal 1, world.browser.opened.size, output
          assert_equal ["200"], world.browser.callbacks.map { |entry| entry["status"] }
          asked = server.authorization_requests.fetch(0).query
          assert_equal ["code", "S256", server.url],
                       asked.values_at("response_type", "code_challenge_method", "resource")
          assert_operator asked.fetch("state").length, :>=, 16
          exchange = server.token_requests.fetch(0).form
          assert_equal ["authorization_code", server.url], exchange.values_at("grant_type", "resource")
          assert_equal 1, server.issued_tokens.size, "the PKCE exchange was refused"
          assert_closed(world.browser.opened.first)
          assert_private(output, server)

          files = world.credentials
          refute_empty files, "no credentials were stored"
          files.each_key do |path|
            assert path.start_with?("#{world.profile}/"), "#{path} is outside the selected profile"
            assert_equal 0, File.stat(path).mode & 0o077, "#{path} can be read by others"
          end

          err, requests = turn_calling_echo(world)

          assert_includes tool_names(requests.first), "mcp__remote__echo"
          call = server.rpc_requests("tools/call")
          assert_equal [server.issued_tokens.first], call.map(&:bearer)
          assert_equal({ "text" => "ruby" }, call.first.json.dig("params", "arguments"))
          assert_includes JSON.generate(tool_result(requests.last)), "echoed: ruby"
          assert_private(err, server)
          assert_empty other.requests.filter_map(&:bearer), "the token went to another resource"
        end
      end
    end
  end

  # allium:tlruby-mcp-oauth
  def test_bad_or_reused_callback_cannot_replace_credentials
    McpHTTP.run do |server|
      in_world("remote" => server.url) do |world|
        log_in(world)
        first_callback = world.browser.callbacks.fetch(0).fetch("callback")
        impatient = McpHTTP.impatient_launcher(world.scratch, seconds: 3)
        kept = world.credentials
        refute_empty kept

        ["deny", "wrong_state", "replay"].each do |mode|
          world.browser.act(mode, query: first_callback)
          opened = world.browser.opened.size
          out, err, status = world.tlruby("mcp", "login", "remote", exe: impatient)

          assert_equal opened + 1, world.browser.opened.size, "#{mode}: #{out}#{err}"
          refute_equal 0, status.exitstatus, "#{mode} was taken as a login: #{out}#{err}"
          assert_equal 1, server.token_requests.size, "#{mode}: a bad callback was exchanged"
          assert_equal kept, world.credentials, "#{mode} changed the stored credentials"
          assert_closed(world.browser.opened.last)
          assert_private(out + err, server)
        end

        states = server.authorization_requests.map { |request| request.query.fetch("state") }
        assert_equal states.uniq, states, "a state was used twice"

        world.browser.act("grant")
        server.token_mode = :drop
        _, _, status = world.tlruby("mcp", "login", "remote", exe: impatient)
        refute_equal 0, status.exitstatus
        assert_equal kept, world.credentials, "a dropped exchange changed the stored credentials"

        server.token_mode = :hang
        login = world.start("mcp", "login", "remote")
        begin
          Timeout.timeout(20) { sleep 0.02 until server.token_requests.size == 3 }
          assert_equal kept, world.credentials, "credentials changed before the exchange completed"
          login.interrupt
          _, _, status = login.finish
        ensure
          login.stop
        end
        refute_equal 0, status.exitstatus
        assert_equal kept, world.credentials, "an interrupted login changed the stored credentials"
        assert_closed(world.browser.opened.last)

        turn_calling_echo(world)
        assert_equal server.issued_tokens, server.rpc_requests("tools/call").map(&:bearer)

        server.token_mode = :grant
        world.browser.act("twice")
        exchanged = server.token_requests.size
        log_in(world)
        assert_equal exchanged + 1, server.token_requests.size, "a repeated callback was exchanged again"
        stored = world.credentials.values.join
        assert_includes stored, server.issued_tokens.last
        refute_includes stored, server.issued_tokens.first
      end
    end
  end

  # allium:tlruby-mcp-oauth
  def test_rejected_bearer_is_not_retried_as_a_tool_call
    McpHTTP.run do |server|
      in_world("remote" => server.url) do |world|
        log_in(world)
        server.reject_calls = true

        err, requests = turn_calling_echo(world)

        assert_equal 1, server.rpc_requests("tools/call").size, "a rejected call was replayed"
        result = tool_result(requests.last)
        assert_equal true, result["is_error"], result.inspect
        assert_match(/mcp login remote/, "#{err}#{JSON.generate(result)}")
        assert_match(/remote.*log ?in|log ?in.*remote/i, err, "the need to log in is not shown to the user")
        assert_private(err, server)

        server.reject_calls = false
        server.revoke!
        before = server.rpc_requests("tools/call").size
        err, request = plain_turn(world)

        assert_match(/mcp login remote/, err)
        refute_includes tool_names(request), "mcp__remote__echo"
        assert_private(err, server)
        assert_equal before, server.rpc_requests("tools/call").size
        assert_equal 1, world.browser.opened.size, "a turn opened the browser by itself"
      end
    end
  end

  # allium:tlruby-mcp-oauth
  def test_http_grants_are_private_and_scoped_to_the_resource
    McpHTTP.run do |server|
      McpHTTP.run(auth: false) do |elsewhere|
        in_world("remote" => server.url) do |world|
          output = log_in(world)
          token = server.issued_tokens.fetch(0)
          output += turn_calling_echo(world).first
          assert_equal [token], server.rpc_requests("tools/call").map(&:bearer)
          sent = server.requests.map { |request| [request.path, request.query, request.body].to_s }
          refute_includes sent.join, token, "the token left the Authorization header"

          second = File.join(world.home, "second-profile")
          FileUtils.mkdir_p(second)
          McpHTTP.configure(second, "remote" => server.url)
          before = server.requests.size
          err, request = plain_turn(world, env: { "TLRUBY_CODING_AGENT_DIR" => second })
          output += err
          asked = server.requests.drop(before)
          refute_empty asked, "the other profile did not read its own configuration"
          assert_empty asked.filter_map(&:bearer), "another profile used the grant"
          refute_includes tool_names(request), "mcp__remote__echo"

          before = server.requests.size
          McpHTTP.configure(world.profile, "remote" => "#{server.origin}/mcp-other")
          output += plain_turn(world).first
          assert_empty server.requests.drop(before).filter_map(&:bearer), "another resource path got the token"

          McpHTTP.configure(world.profile, "remote" => elsewhere.url)
          output += plain_turn(world).first
          refute_empty elsewhere.requests, "the changed address was not contacted"
          assert_empty elsewhere.requests.filter_map(&:bearer), "another origin got the token"

          contacted = elsewhere.requests.size
          McpHTTP.configure(world.profile, "remote" => server.url)
          server.redirect_to = elsewhere.url
          output += plain_turn(world).first
          assert_empty elsewhere.requests.drop(contacted).filter_map(&:bearer), "a redirect carried the token"

          assert_private(output, server)
          files = world.credentials
          refute_empty files
          files.each_key do |path|
            refute_match %r{/(logs|sessions)/}, path, "the token was written to #{path}"
            assert_equal 0, File.stat(path).mode & 0o077, "#{path} can be read by others"
          end
          assert_nothing_kept(world, server.issued_codes + server.verifiers)
        end
      end
    end
  end

  # allium:tlruby-mcp-oauth
  def test_login_failure_closes_the_listener_and_keeps_secrets_private
    McpHTTP.run do |server|
      in_world("remote" => server.url) do |world|
        fails = lambda do |label, **options|
          opened = world.browser.opened.size
          out, err, status = world.tlruby("mcp", "login", "remote", **options)

          assert_equal opened + 1, world.browser.opened.size, "#{label}: the browser was not started\n#{out}#{err}"
          refute_equal 0, status.exitstatus, "#{label} was taken as a login"
          assert_match(/remote/, out + err, "#{label}: the diagnostic does not name the server")
          assert_match(/log ?in|authori[sz]|browser|token|tim(ed )?out/i, out + err, "#{label}: no diagnostic")
          refute_match(/\.rb:\d+:in /, out + err, "#{label}: a backtrace was printed")
          assert_closed(world.browser.opened.last)
          assert_private(out + err, server)
          assert_empty world.credentials, "#{label} stored credentials"
        end

        world.browser.act("fail")
        fails.call("a browser that cannot open")

        world.browser.act("grant")
        [:garbage, :no_token, :refused, :drop].each do |mode|
          server.token_mode = mode
          fails.call("token answer #{mode}")
        end

        world.browser.act("idle")
        impatient = McpHTTP.impatient_launcher(world.scratch, seconds: 1)
        fails.call("no callback in time", exe: impatient)
      end
    end
  end
end
