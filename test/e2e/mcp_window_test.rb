# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/fake_llm"
require_relative "../support/mcp_server"
require_relative "../support/mcp_http"
require "support/tui_session"
require "fileutils"
require "rbconfig"
require "socket"
require "tmpdir"

# /mcp in a real terminal: what it shows of each server, what can be done there,
# and what the next model request then carries.
class McpWindowTest < Minitest::Test
  include TUISession

  SECRETS = %w[env-SECRET-1111 header-SECRET-2222 url-SECRET-3333 query-SECRET-4444 err-SECRET-5555].freeze
  CONTROLS = ["\e]52;c;ZXZpbA==\a", "\e]0;pwned-title\a"].freeze

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-mcp-window"))
    @home, @project, @scratch = %w[home project scratch].map do |name|
      File.join(@dir, name).tap { |path| Dir.mkdir(path) }
    end
    @agent = File.join(@home, ".tlruby", "agent")
    @logs = {}
  end

  def teardown
    McpServer.reap(@logs.values)
    FileUtils.rm_rf(@dir)
  end

  # allium:tlruby-mcp-interactive-status
  def test_empty_profiles_and_disabled_sessions_do_not_try_to_connect
    with_screen(home: @home, project: @project) do |screen, llm|
      open_mcp(screen)
      screen.wait_for("No MCP servers. Use tlruby mcp add.", "the empty list gave no setup help")
      close_window(screen)
      assert_empty llm.requests
    end

    configure({ "alpha" => { "tools" => [McpServer.tool("echo")] } })
    with_screen(home: @home, project: @project, args: ["--no-mcp"]) do |screen, llm|
      ready(screen)
      ask(screen, "/mcp reconnect alpha")
      screen.wait_for("MCP is not enabled for this session.", "reconnect ignored --no-mcp")
      assert_equal 0, starts("alpha")
      assert_empty llm.requests
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_mcp_lists_problems_first_and_redacts_the_selected_details
    closed = TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] }
    failing = "$stderr.puts(#{"token=err-SECRET-5555 #{CONTROLS.join}".inspect}); exit 1"
    McpHTTP.run do |locked|
      configure(
        { "healthy" => { "tools" => [McpServer.tool("echo")] },
          "off" => { "tools" => [McpServer.tool("echo")] },
          "slow" => { "tools" => [McpServer.tool("echo")], "delays" => { "initialize" => 120 } } },
        "broken" => { "command" => RbConfig.ruby, "args" => ["-e", failing],
                      "env" => { "TOKEN" => "env-SECRET-1111" } },
        "leaky" => { "url" => "http://someone:url-SECRET-3333@127.0.0.1:#{closed}/mcp?token=query-SECRET-4444",
                     "headers" => { "Authorization" => "Bearer header-SECRET-2222" } },
        "locked" => { "url" => locked.url }
      )
      with_screen(home: @home, project: @project) do |screen|
        open_mcp(screen)
        wait_row(screen, "healthy", /\bconnected\b/i)
        choose(screen, /\boff\b/)
        screen.key(:enter)
        choose(screen, /disable|turn off/i)
        screen.key(:enter)
        screen.wait_for(/disabled/i, "the server was not shown as disabled")
        back_to_servers(screen)

        { "healthy" => /\bconnected\b/i, "slow" => /connecting/i, "broken" => /failed/i,
          "locked" => /needs login/i, "off" => /disabled/i }.each do |name, status|
          wait_row(screen, name, status)
          assert_match(/\b\d+ tools?\b/, row(screen, name), "#{name} has no tool count")
          assert_match(/profile|mcp\.json/i, row(screen, name), "#{name} has no origin")
        end
        assert_match(/\b1 tool\b/, row(screen, "healthy"))
        healthy = screen.lines.index(row(screen, "healthy"))
        %w[broken locked].each do |name|
          assert_operator screen.lines.index(row(screen, name)), :<, healthy, "#{name} is not above a healthy server"
        end

        %w[broken leaky].each do |name|
          choose(screen, /\b#{name}\b/)
          screen.key(:enter)
          screen.wait_for(/error/i, "no last error for #{name}")
          back_to_servers(screen)
          screen.wait_for("healthy", "Escape did not return to the list")
        end
        SECRETS.each { |secret| refute_includes screen.output, secret, "the screen showed a secret" }
        CONTROLS.each { |control| refute_includes screen.output, control, "a control sequence reached the terminal" }
      end
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_mcp_actions_refresh_only_the_selected_server
    McpHTTP.run do |locked|
      configure(
        { "alpha" => { "tools" => [McpServer.tool("echo")] }, "beta" => { "tools" => [McpServer.tool("ping_beta")] } },
        "broken" => { "command" => File.join(@scratch, "no-such-program") },
        "locked" => { "url" => locked.url }
      )
      browser = McpHTTP::Browser.new(File.join(@scratch, "browser"))
      browser.act("grant")
      stale = calls(["c1", "mcp__alpha__echo", { say: "stale" }])
      with_screen(stale, says("after-stale"), home: @home, project: @project, env: browser.environment) do |screen, llm|
        open_mcp(screen)
        wait_row(screen, "alpha", /\bconnected\b/i)
        wait_row(screen, "beta", /\bconnected\b/i)

        choose(screen, /\bbroken\b/)
        screen.key(:enter)
        screen.wait_for(/error/i, "the error of a failed server is not shown")
        back_to_servers(screen)

        choose(screen, /\balpha\b/)
        screen.key(:enter)
        screen.wait_for(/\becho\b/, "the tools of the server are not listed")
        choose(screen, /disable|turn off/i)
        screen.key(:enter)
        screen.wait_for(/disabled/i, "the server was not shown as disabled in place")
        back_to_servers(screen)
        wait_row(screen, "alpha", /disabled/i)

        choose(screen, /\bbeta\b/)
        screen.key(:enter)
        choose(screen, /reconnect/i)
        screen.key(:enter)
        screen.wait_until("beta was not started again") { starts("beta") == 2 }
        wait_row(screen, "beta", /\bconnected\b/i)
        back_to_servers(screen)
        assert_equal 1, starts("alpha"), "the reconnect of one server restarted another"

        start_login(screen, "locked")
        wait_row(screen, "locked", /\bconnected\b/i, within: 30)
        back_to_servers(screen)
        wait_row(screen, "locked", /\bconnected\b/i)
        close_window(screen)

        ask(screen, "call it")
        answered(screen, "after-stale")

        assert_empty McpServer.messages(@logs.fetch("alpha"), "tools/call"), "a disabled server was still called"
        refute_includes llm.requests.first.json.fetch("tools").map { |tool| tool["name"] }, "mcp__alpha__echo"
        assert_match(/"is_error":true/, llm.requests.last.body)
      end
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_manual_reconnect_changes_only_the_next_user_message
    configure({ "alpha" => { "tools" => [McpServer.tool("echo")] } })
    with_screen(says("first-answer"), says("second-answer"), says("third-answer"),
                home: @home, project: @project) do |screen, llm|
      open_mcp(screen)
      wait_row(screen, "alpha", /\bconnected\b/i)
      close_window(screen)
      ask(screen, "one")
      answered(screen, "first-answer")

      change_tools("alpha") { |tools| tools + [McpServer.tool("shout")] }
      ask(screen, "/mcp reconnect alpha")
      screen.wait_until("alpha was not asked for its tools again") do
        McpServer.messages(@logs.fetch("alpha"), "tools/list").size == 2
      end
      screen.wait_for(/connected|2 tools/i, "the reconnect reported nothing")
      assert_equal 1, llm.requests.size, "the reconnect made a model request of its own"
      assert_equal 0, cache_notices(screen), "the cache notice came before the next message"

      ask(screen, "two")
      answered(screen, "second-answer")
      ask(screen, "three")
      answered(screen, "third-answer")

      names = llm.requests.map { |request| request.json.fetch("tools").map { |tool| tool["name"] } }
      refute_includes names[0], "mcp__alpha__shout"
      assert_includes names[1], "mcp__alpha__shout"
      assert_equal names[1], names[2]
      assert_equal 1, cache_notices(screen), "there is not exactly one cache notice"
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_excluded_tools_do_not_invalidate_the_visible_catalog
    configure({ "alpha" => { "tools" => [McpServer.tool("echo")] } })
    with_screen(says("first-answer"), says("second-answer"), says("third-answer"), home: @home, project: @project,
                args: %w[--tools mcp__alpha__echo], rows: 40) do |screen, llm|
      open_mcp(screen)
      wait_row(screen, "alpha", /\bconnected\b/i)
      close_window(screen)
      ask(screen, "one")
      answered(screen, "first-answer")
      change_tools("alpha") { |tools| tools + [McpServer.tool("shout")] }
      ask(screen, "/mcp reconnect alpha")
      screen.wait_for(/alpha.*connected.*2 tools/i, "the server did not refresh")
      ask(screen, "two")
      answered(screen, "second-answer")
      first, second = llm.requests.map { |request| request.json.fetch("tools") }
      assert_equal ["mcp__alpha__echo"], first.map { |tool| tool.fetch("name") }
      assert_equal first, second
      assert_equal 0, cache_notices(screen), "an excluded tool invalidated an unchanged request"

      change_tools("alpha") { [McpServer.tool("echo", description: "Updated wording")] }
      ask(screen, "/mcp reconnect alpha")
      screen.wait_for(/alpha.*connected.*1 tool/i, "the visible tool was not refreshed")
      ask(screen, "three")
      answered(screen, "third-answer")
      assert_equal "Updated wording", llm.requests.last.json.fetch("tools").first.fetch("description")
      assert_equal 1, cache_notices(screen), "a changed visible definition went unreported"
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_equivalent_tools_keep_the_cache_and_selection
    two = [McpServer.tool("echo"), McpServer.tool("add")]
    configure({ "alpha" => { "tools" => two } })
    with_screen(says("first-answer"), says("second-answer"), home: @home, project: @project) do |screen, llm|
      open_mcp(screen)
      wait_row(screen, "alpha", /\bconnected\b/i)
      close_window(screen)
      ask(screen, "one")
      answered(screen, "first-answer")

      change_tools("alpha") { |tools| tools.reverse.map { |tool| reordered(tool) } }
      ask(screen, "/mcp reconnect alpha")
      screen.wait_until("alpha was not asked for its tools again") do
        McpServer.messages(@logs.fetch("alpha"), "tools/list").size == 2
      end
      screen.wait_for(/connected|2 tools/i, "the reconnect reported nothing")
      ask(screen, "two")
      answered(screen, "second-answer")

      sent = llm.requests.map { |request| JSON.generate(request.json.fetch("tools")) }
      assert_includes sent[0], "mcp__alpha__echo"
      assert_equal sent[0], sent[1], "equivalent definitions changed the request"
      assert_equal 0, cache_notices(screen), "equivalent definitions were reported as a change"
    end

    configure({ "alpha" => { "tools" => two }, "slow" => { "tools" => two, "delays" => { "initialize" => 6 } },
                "zeta" => { "tools" => two } })
    with_screen(home: @home, project: @project) do |screen|
      open_mcp(screen)
      wait_row(screen, "slow", /connecting/i)
      choose(screen, /\bzeta\b/)
      assert_operator screen.lines.index(row(screen, "slow")), :<, screen.lines.index(row(screen, "alpha"))

      wait_row(screen, "slow", /\bconnected\b/i, within: 30)

      assert_operator screen.lines.index(row(screen, "alpha")), :<, screen.lines.index(row(screen, "slow")),
                      "the rows did not reorder once no server was a problem"
      assert_includes chosen(screen).to_s, "zeta", "the choice moved to another server"
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_failed_reconnect_keeps_the_conversation_and_other_servers_live
    configure({ "alpha" => { "tools" => [McpServer.tool("echo")] },
                "beta" => { "tools" => [McpServer.tool("ping_beta")] },
                "gamma" => { "tools" => [McpServer.tool("echo")] } })
    McpServer.grant(@project, @agent, "mcp__beta__ping_beta", { "say" => "sibling" })
    sibling = calls(["c1", "mcp__beta__ping_beta", { say: "sibling" }])
    with_screen(says("first-answer"), sibling, says("second-answer"), long_answer(200, pause: 0.2),
                home: @home, project: @project) do |screen, llm|
      open_mcp(screen)
      %w[alpha beta gamma].each { |name| wait_row(screen, name, /\bconnected\b/i) }
      close_window(screen)
      ask(screen, "one")
      answered(screen, "first-answer")

      File.write(spec("alpha"), "not a spec")
      ask(screen, "/mcp reconnect alpha")
      screen.wait_for(/fail/i, "the failed reconnect was not reported")
      ask(screen, "/mcp reconnect nobody")
      screen.wait_for(/(unknown|no).*nobody|nobody.*(unknown|not)/i, "an unknown server was not reported")

      held = JSON.parse(File.read(spec("gamma"))).merge("delays" => { "initialize" => 120 })
      File.write(spec("gamma"), JSON.generate(held))
      ask(screen, "/mcp reconnect gamma")
      screen.wait_until("gamma was not started again") { starts("gamma") == 2 }

      ask(screen, "two")
      answered(screen, "second-answer")
      assert_equal 1, McpServer.messages(@logs.fetch("beta"), "tools/call").size, "the sibling tool did not run"
      assert_includes llm.requests.last.body, "tool=ping_beta"

      ask(screen, "three")
      screen.wait_for("word1", "the answer did not stream while a reconnect was held")
      screen.key(:esc)
      screen.wait_for("Operation aborted", "the stream could not be cancelled")
      refute_includes screen.text, "the-end"

      open_mcp(screen)
      wait_row(screen, "beta", /\bconnected\b/i)
      wait_row(screen, "alpha", /failed/i)
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_explicit_project_login_is_separate_from_profile_and_can_be_revoked
    require "tlruby/mcp/credentials"
    config = File.join(@project, ".tlruby")
    FileUtils.mkdir_p([@agent, config, File.join(@project, ".git")])
    browser = McpHTTP::Browser.new(File.join(@scratch, "browser"))
    McpHTTP.run do |remote|
      McpHTTP.configure(config, "locked" => remote.url)
      options = { folder: @agent, name: "locked", definition: { "url" => remote.url } }
      profile = TLRuby::MCP::Credentials.new(**options)
      project = TLRuby::MCP::Credentials.new(**options, project: @project)

      with_screen(home: @home, project: @project, env: browser.environment, rows: 40) do |screen, llm|
        screen.wait_for("→ No", "no consent before contacting a project HTTP server")
        assert_empty remote.requests
        sleep QUIET_PASSED
        screen.type("\e[B")
        screen.wait_for("→ Yes")
        sleep QUIET_PASSED
        screen.key(:enter)
        screen.wait_gone("→ Yes")
        open_mcp(screen)
        wait_row(screen, "locked", /needs login.*project/i)
        assert_includes row(screen, "locked"), ".tlruby/mcp.json"
        start_login(screen, "locked")
        screen.wait_until("login did not save a grant") { project.revision || profile.revision }
        refute profile.revision, "project browser login overwrote a profile login"
        assert project.revision, "the grant was not saved for this project"
        wait_row(screen, "locked", /\bconnected\b/i)
        assert remote.rpc_requests("tools/list").any? { |request| request.bearer == remote.issued_tokens.first }
        screen.wait_for(/│ +Log out +│/i, "no logout action after login")
        choose(screen, /→ +Log out/i)
        screen.key(:enter)
        wait_row(screen, "locked", /needs login/i)
        refute project.token, "logout did not remove the project grant"
        refute_path_exists File.join(config, "mcp-auth.json")
        refute_includes screen.output, remote.issued_tokens.fetch(0)
        assert_empty llm.requests
      end
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_cancelling_a_browser_login_closes_its_listener_and_does_not_reconnect
    browser = McpHTTP::Browser.new(File.join(@scratch, "browser"))
    browser.act("idle")
    McpHTTP.run do |remote|
      configure({}, "locked" => { "url" => remote.url })
      with_screen(home: @home, project: @project, env: browser.environment) do |screen, llm|
        open_mcp(screen)
        wait_row(screen, "locked", /needs login/i)
        before = remote.rpc_requests("initialize").size
        start_login(screen, "locked")
        screen.wait_until("the browser never opened") { !browser.opened.empty? }
        screen.wait_for("Waiting for browser login", "no feedback during browser login")
        back_to_servers(screen)
        wait_row(screen, "locked", /needs login/i)
        callback = URI(URI.decode_www_form(URI(browser.opened.first).query).to_h.fetch("redirect_uri"))
        assert_raises(Errno::ECONNREFUSED) { TCPSocket.new(callback.hostname, callback.port).close }
        assert_empty remote.token_requests
        assert_equal before, remote.rpc_requests("initialize").size
        refute_path_exists File.join(@agent, "mcp-auth.json")
        close_window(screen)
        ask(screen, "/mcp reconnect")
        screen.wait_for("Usage: /mcp", "malformed reconnect was silently sent to the model")
        assert_empty llm.requests
      end
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_reconnect_while_streaming_does_not_interrupt_or_send_a_new_request
    configure({ "alpha" => { "tools" => [McpServer.tool("echo")] } })
    # Keep this turn open until the next input is visibly queued, even on
    # a busy machine. Reconnecting may not end the turn or apply pending tools.
    release = Thread::Queue.new
    reply = says("word1 ", "the-end")
    reply.chunks = reply.chunks.lazy.map do |chunk|
      release.pop if chunk.include?("the-end")
      chunk
    end
    with_screen(reply, says("next-answer"), home: @home, project: @project, rows: 40) do |screen, llm|
      open_mcp(screen)
      wait_row(screen, "alpha", /\bconnected\b/i)
      close_window(screen)
      ask(screen, "one")
      screen.wait_for("word1", "the model did not start streaming")
      change_tools("alpha") { |tools| tools + [McpServer.tool("shout")] }
      ask(screen, "/mcp reconnect alpha")
      screen.wait_for(/alpha.*connected.*2 tools/i, "no reconnect result while streaming")
      assert_equal 1, llm.requests.size
      refute_includes llm.requests.first.json.fetch("tools").map { |item| item["name"] }, "mcp__alpha__shout"
      assert_equal 0, cache_notices(screen)
      ask(screen, "two")
      screen.wait_for(/^ two(?: · esc to edit|\s*$)/, "the input did not steer the streaming reply")
      assert_equal 0, cache_notices(screen), "queueing a message published the new catalog early"
      release << true
      answered(screen, "the-end")
      answered(screen, "next-answer")
      assert_includes llm.requests.last.json.fetch("tools").map { |item| item["name"] }, "mcp__alpha__shout"
      assert_equal 1, cache_notices(screen)
    ensure
      release.close
    end
  end

  # allium:tlruby-mcp-interactive-status
  def test_switches_are_for_this_session_and_do_not_rewrite_profile_defaults
    configure({ "alpha" => { "tools" => [McpServer.tool("echo")] } })
    config = File.join(@agent, "mcp.json")
    doc = JSON.parse(File.read(config))
    doc.fetch("mcpServers").fetch("alpha")["disabled"] = true
    original = JSON.generate(doc)
    File.write(config, original)

    with_screen(says("first-answer"), says("second-answer"), home: @home, project: @project, rows: 40) do |screen, llm|
      open_mcp(screen)
      wait_row(screen, "alpha", /disabled/i)
      assert_includes row(screen, "alpha"), "profile mcp.json"
      assert_equal 0, starts("alpha")
      screen.key(:enter)
      screen.wait_for(/Enable.*session/i, "the scope of the switch is unclear")
      screen.key(:enter)
      wait_row(screen, "alpha", /\bconnected\b/i)
      assert_equal 1, starts("alpha")
      back_to_servers(screen)
      close_window(screen)
      ask(screen, "one")
      answered(screen, "first-answer")
      assert_includes llm.requests.first.json.fetch("tools").map { |item| item["name"] }, "mcp__alpha__echo"
      assert_equal 0, cache_notices(screen)

      open_mcp(screen)
      wait_row(screen, "alpha", /\bconnected\b/i)
      screen.key(:enter)
      screen.wait_for(/Disable.*session/i, "the scope of the switch is unclear")
      choose(screen, /→ +Disable/i)
      screen.key(:enter)
      wait_row(screen, "alpha", /disabled/i)
      back_to_servers(screen)
      close_window(screen)
      ask(screen, "two")
      answered(screen, "second-answer")
      refute_includes llm.requests.last.json.fetch("tools").map { |item| item["name"] }, "mcp__alpha__echo"
      assert_equal 1, cache_notices(screen)
      assert_equal original, File.read(config)
    end
  end

  private

  def start_login(screen, name)
    choose(screen, /\b#{name}\b/)
    screen.key(:enter)
    screen.wait_for(/│ +Log in +│/i, "the login action was not offered")
    choose(screen, /→ +(log ?in|authenticate)/i)
    screen.key(:enter)
  end

  # Writes the mcp.json of the profile: +servers+ are fake stdio servers, as
  # McpServer takes them, and +others+ are entries written as they are.
  def configure(servers, others = {})
    McpServer.reap(@logs.values)
    FileUtils.rm_f(@logs.values)
    @logs = McpServer.configure(@agent, servers)
    file = File.join(@agent, "mcp.json")
    entries = JSON.parse(File.read(file)).fetch("mcpServers").merge(others)
    File.write(file, JSON.generate("mcpServers" => entries))
  end

  def spec(name) = File.join(@agent, "mcp-#{name}.spec.json")

  def change_tools(name)
    held = JSON.parse(File.read(spec(name)))
    held["tools"] = yield held.fetch("tools")
    File.write(spec(name), JSON.generate(held))
  end

  # The same definition with the keys of every object the other way round.
  def reordered(value)
    case value
    when Hash then value.to_a.reverse.to_h { |key, held| [key, reordered(held)] }
    when Array then value.map { |held| reordered(held) }
    else value
    end
  end

  def starts(name) = McpServer.events(@logs.fetch(name)).count { |event| event["event"] == "start" }

  def open_mcp(screen)
    ready(screen)
    ask(screen, "/mcp")
    screen.wait_for("╰", "/mcp opened no window")
  end

  def back_to_servers(screen)
    screen.key(:esc)
    screen.wait_for(/│ > /, "Escape did not return to the MCP server picker")
  end

  # Look inside the actual popup, never in a warning in the conversation behind it.
  def row(screen, name) = screen.lines.find { |line| line.match?(/│ .*\b#{name}\b.*│/) }

  def wait_row(screen, name, status, within: PTYScreen::WITHIN)
    screen.wait_until("#{name} never showed #{status.source}", within: within) { row(screen, name)&.match?(status) }
  end

  def chosen(screen) = screen.lines.find { |line| line.match?(/│ .*→ .*│/) }

  # Moves the choice down until the chosen line matches +wanted+.
  def choose(screen, wanted)
    20.times do
      line = chosen(screen)
      return if line&.match?(wanted)

      screen.type("\e[B")
      screen.wait_until("the choice did not move past #{line.inspect} towards #{wanted.source}") do
        chosen(screen) != line
      end
    end
    flunk "no row matched #{wanted.source}:\n#{screen.text}"
  end

  def cache_notices(screen) = screen.lines.map(&:strip).join(" ").squeeze(" ").scan(/prompt cache/i).size
end
