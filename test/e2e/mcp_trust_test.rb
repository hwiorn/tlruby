# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/tui_session"
require_relative "../support/mcp_server"
require_relative "../support/mcp_http"
require "json"
require "rbconfig"

# Whether a project's MCP servers start before the user said yes to exactly
# what would run, as seen from a marker of each child and a loopback listener.
class McpTrustTest < Minitest::Test
  include TUISession

  DOWN = "\e[B"
  # The quiet the screen asks for before it takes a yes.
  QUIET = 0.6
  SECRET = "sk-fake-secret-0123456789"

  def setup
    @base = ScreenFolder.make
    @home = File.join(@base, "home")
    @project = File.join(@base, "project")
    @agent = File.join(@home, ".tlruby", "agent")
    @config = File.join(@project, ".tlruby")
    FileUtils.mkdir_p([@agent, @config, File.join(@project, ".git")])
    @logs = []
  end

  def teardown
    McpServer.reap(@logs)
    FileUtils.remove_entry(@base)
  end

  # allium:tlruby-mcp-executable-trust
  def test_mcp_only_project_requires_an_explicit_answer_before_starting
    log = serve(@config, "proj")
    McpHTTP.run(auth: false) do |http|
      add(File.join(@config, "mcp.json"), "web", { "url" => http.url })

      with_screen(says("done"), home: @home, project: @project, rows: 50) do |screen, server|
        screen.wait_for("→ No", "no question before the project's servers")

        assert_includes plain(screen), "mcp.json"
        assert_empty McpServer.events(log), "the command ran before the answer"
        assert_empty http.requests, "a connection opened before the answer"
        approve(screen) { started(log) == 1 && !http.requests.empty? }
        ask(screen, "hi")
        answered(screen, "done", within: 30)

        names = server.requests.last.json.fetch("tools").map { |tool| tool.fetch("name") }

        assert_includes names, "mcp__proj__echo"
        assert_includes names, "mcp__web__echo"
        quit(screen)
      end
    end
  end

  # allium:tlruby-mcp-executable-trust
  def test_declined_or_unavailable_consent_runs_no_project_server
    log = serve(@config, "proj", "args" => ["--token", SECRET])
    serve(@agent, "mine")
    McpHTTP.run(auth: false) do |http|
      add(File.join(@config, "mcp.json"), "web", { "url" => "#{http.url}?token=#{SECRET}" })

      # Escape first: the next start asking again shows that nothing was kept.
      shown = +""
      refused(:esc, shown)
      refused(:enter, shown)

      assert_includes shown, "mcp.json"
      assert_includes shown, "project"
      assert_includes shown, "mcp_server.rb"
      assert_includes shown, "127.0.0.1:#{URI(http.url).port}"
      refute_includes shown, SECRET

      FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("printed"))) do |url, server|
        out, err, status = FakeLLM.tlruby(url, "-p", "hi", home: @home, chdir: @project)

        assert_predicate status, :success?, err
        assert_equal "printed\n", out
        names = server.requests.last.json.fetch("tools").map { |tool| tool.fetch("name") }

        assert_includes names, "mcp__mine__echo"
        assert_empty names.grep(/\Amcp__(proj|web)__/)
      end

      File.write(File.join(@agent, "executable-trust.json"), "{ not json", perm: 0o600)
      with_screen(says("still-here"), home: @home, project: @project, rows: 50) do |screen, server|
        ready(screen)
        screen.wait_until("the unreadable store was not reported") { plain(screen).include?("executable-trust.json") }
        ask(screen, "hi")
        answered(screen, "still-here", within: 30)

        names = server.requests.last.json.fetch("tools").map { |tool| tool.fetch("name") }

        assert_includes names, "mcp__mine__echo"
        assert_empty names.grep(/\Amcp__(proj|web)__/)
        quit(screen)
      end

      assert_empty McpServer.events(log), "a declined command ran"
      assert_empty http.requests, "a declined connection opened"
    end
  end

  # allium:tlruby-mcp-executable-trust
  def test_reconnect_revalidates_the_approved_launch_snapshot
    log = serve(@config, "proj")
    script = File.join(@project, "serve")
    launcher(script, "first")
    edit_entry("proj") { |entry| { "command" => script, "args" => entry.fetch("args") } }

    with_screen(home: @home, project: @project, rows: 50) do |screen, _server|
      screen.wait_for("→ No", "no question")
      approve(screen) { started(log) == 1 }
      quit(screen)
    end
    with_screen(home: @home, project: @project, rows: 50) do |screen, _server|
      ready(screen)
      screen.wait_until("the approved server did not start again") { started(log) == 2 }

      refute_includes screen.output, "→ No", "identical inputs were asked about again"
      assert_equal 1, running(log), "a duplicate child runs"

      launcher(script, "replaced")
      ask(screen, "/mcp reconnect proj")
      screen.wait_for("→ No", "a replaced executable was not asked about")

      assert_equal 2, started(log), "the replaced executable ran before the answer"
      sleep QUIET
      screen.key(:enter)
      screen.wait_gone("→ No")
      stays(1) { started(log) == 2 }
      quit(screen)
    end
    launcher(script, "first")
    edit_entry("proj") { |entry| entry.merge("args" => [*entry.fetch("args"), "--other"]) }
    with_screen(home: @home, project: @project, rows: 50) do |screen, _server|
      screen.wait_for("→ No", "different arguments were not asked about")

      assert_equal 2, started(log)
      quit_at_question(screen)
      assert_equal 2, started(log), "quitting the question must not start a server"
    end
  end

  # allium:tlruby-mcp-executable-trust
  def test_a_changed_config_cannot_take_a_pending_yes
    log = serve(@config, "proj")
    later = File.join(@base, "later-ran")
    changed = File.join(@project, "later")
    File.write(changed, "#!/bin/sh\n: > #{later}\nsleep 30\n", perm: 0o755)

    with_screen(home: @home, project: @project, rows: 50) do |screen, _server|
      screen.wait_for("→ No", "no question")
      edit_entry("proj") { |_| { "command" => changed, "args" => [] } }
      answer_yes(screen)
      screen.wait_until("the yes was neither discarded nor applied to what was shown") do
        screen.text.include?("→ No") || started(log) == 1 || screen.text.match?(/changed/i)
      end
      stays(1) { !File.exist?(later) }

      refute_path_exists later, "the edit made while the question was open ran"
      assert_empty McpServer.events(log), "a stale launch snapshot inherited the answer"
    end
  end

  # allium:tlruby-mcp-executable-trust
  def test_project_settings_and_inherited_skill_trust_cannot_grant_execution
    log = serve(@config, "proj")
    mine = serve(@agent, "shared")
    add(File.join(@config, "mcp.json"), "shared", entry_of("proj"))
    grants = JSON.generate(@base => true, @project => true)
    File.write(File.join(@agent, "trust.json"), grants, perm: 0o600)
    File.write(File.join(@config, "trust.json"), grants)
    File.write(File.join(@config, "executable-trust.json"), grants)
    File.write(File.join(@config, "settings.json"),
               JSON.generate("trust" => true, "enableAllProjectMcpServers" => true))

    with_screen(says("kept"), home: @home, project: @project, rows: 50) do |screen, server|
      screen.wait_for("→ No", "a grant for skills or from the project stood for the answer")
      sleep QUIET
      screen.key(:enter)
      screen.wait_gone("→ No")
      ask(screen, "hi")
      answered(screen, "kept", within: 30)

      assert_empty McpServer.events(log)
      assert_equal 1, started(mine), "the project's name hid the user's server"
      assert_includes server.requests.last.json.fetch("tools").map { |tool| tool.fetch("name") },
                      "mcp__shared__echo"
      quit(screen)
    end

    outside = File.join(@base, "outside")
    marker = File.join(@base, "escaped-ran")
    File.write(outside, "#!/bin/sh\n: > #{marker}\nsleep 30\n", perm: 0o755)
    File.symlink(outside, File.join(@project, "inside"))
    File.write(File.join(@config, "mcp.json"),
               JSON.generate("mcpServers" => { "link" => { "command" => File.join(@project, "inside") } }))
    FileUtils.rm_f(File.join(@agent, "trust.json"))
    with_screen(says("linked"), home: @home, project: @project, rows: 50) do |screen, _server|
      screen.wait_until("the link out of the project was neither refused nor asked about") do
        screen.text.include?("→ No") || screen.text.match?(/link.*(outside|symlink|not used)/i)
      end

      refute_path_exists marker, "a link out of the project ran unasked"
    end
  end

  private

  # Configures one echo server +name+ in +folder+ and returns its log.
  def serve(folder, name, **options)
    spec = { "tools" => [McpServer.tool("echo")] }.merge(options.transform_keys(&:to_s))
    log = McpServer.configure(folder, { name => spec }).fetch(name)
    @logs << log
    log
  end

  def entries(path) = JSON.parse(File.read(path)).fetch("mcpServers")

  def add(path, name, entry)
    File.write(path, JSON.generate("mcpServers" => entries(path).merge(name => entry)))
  end

  def entry_of(name) = entries(File.join(@config, "mcp.json")).fetch(name)

  def edit_entry(name)
    path = File.join(@config, "mcp.json")
    add(path, name, yield(entry_of(name)))
  end

  # A program of the project that starts the fake server.
  def launcher(path, version)
    File.write(path, "#!/bin/sh\n# #{version}\nexec #{RbConfig.ruby} \"$@\"\n", perm: 0o755)
  end

  def started(log) = McpServer.events(log).count { |event| event["event"] == "start" }

  def running(log)
    McpServer.events(log).count { |event| event["event"] == "start" && McpServer.running?(event["pid"]) }
  end

  # The screen's words without the frame and the wrapping.
  def plain(screen) = screen.lines.map { |line| line.gsub(/[│╭╮╰╯─]/, "").strip }.join

  def answer_yes(screen)
    sleep QUIET
    screen.type(DOWN)
    screen.wait_for("→ Yes")
    sleep QUIET
    screen.key(:enter)
  end

  # Says yes to every question, one for each server or one for all, until the
  # block holds.
  def approve(screen)
    until yield
      answer_yes(screen)
      screen.wait_until("the approved servers did not start") { yield || screen.text.include?("→ No") }
    end
  end

  # Declines every question with +key+ and adds what each one said to +shown+.
  def refused(key, shown)
    with_screen(says("answered"), home: @home, project: @project, rows: 50) do |screen, _server|
      screen.wait_for("→ No", "no question")
      while screen.text.include?("→ No")
        shown << plain(screen)
        before = plain(screen)
        sleep QUIET if key == :enter
        screen.key(key)
        screen.wait_until("the question stayed") { plain(screen) != before }
        screen.wait_until("the screen did not settle") { screen.text.include?("───") }
      end
      ask(screen, "hi")
      answered(screen, "answered", within: 30)
      quit(screen)
    end
  end

  def stays(seconds)
    ends = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < ends
      assert yield, "it did not stay so"
      sleep 0.05
    end
  end

  def quit_at_question(screen)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end
end
