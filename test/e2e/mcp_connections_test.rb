# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/tui_session"
require_relative "../support/mcp_server"
require "json"
require "rbconfig"

# What one bad, late or dropped MCP server does to a session, as the real
# program shows it in a terminal and sends it to the model.
class McpConnectionsTest < Minitest::Test
  include TUISession

  # A private fault server. Each start takes the next entry of "starts" (the
  # last repeats): "tools", "call" ("die" or "answer"), "hold" (a method that
  # waits for the file "release"), "exit_at_start", "stale" (answers first with
  # the id of the call an earlier connection never answered) and
  # "change_after_call" (announces other tools once it has answered).
  FAULTY = <<~'RUBY'
    require "json"

    spec = JSON.parse(File.read(ARGV.fetch(0)))
    log = spec.fetch("log")
    record = ->(event) { File.write(log, "#{JSON.generate(event)}\n", mode: "a") }
    before = File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line) } : []
    starts = before.count { |event| event["event"] == "start" }
    mine = spec.fetch("starts")[starts] || spec.fetch("starts").last
    record.call("event" => "start", "pid" => Process.pid)
    exit 1 if mine["exit_at_start"]

    $stdout.sync = true
    send_message = ->(message) { $stdout.puts(JSON.generate({ "jsonrpc" => "2.0" }.merge(message))) }
    tools = mine["tools"]
    $stdin.each_line do |line|
      message = JSON.parse(line)
      record.call("event" => "message", "message" => message)
      next unless message.key?("id") && message.key?("method")

      sleep 0.02 while mine["hold"] == message["method"] && !File.exist?(spec.fetch("release"))
      id = message["id"]
      case message["method"]
      when "initialize"
        send_message.call("id" => id, "result" => {
          "protocolVersion" => message.dig("params", "protocolVersion"),
          "capabilities" => { "tools" => { "listChanged" => true } },
          "serverInfo" => { "name" => "faulty", "version" => "1" }
        })
      when "tools/list"
        send_message.call("id" => id, "result" => { "tools" => tools })
        record.call("event" => "listed")
      when "tools/call"
        exit!(1) if mine["call"] == "die"
        if mine["stale"]
          old = before.filter_map { |event| event["message"] }.reverse.find { |sent| sent["method"] == "tools/call" }
          send_message.call("id" => old["id"], "result" => { "content" => [{ "type" => "text", "text" => "STALE" }] })
        end
        send_message.call("id" => id, "result" => {
          "content" => [{ "type" => "text", "text" => "child=#{Process.pid} fresh" }]
        })
        if mine["change_after_call"]
          tools = mine["change_after_call"]
          send_message.call("method" => "notifications/tools/list_changed")
          record.call("event" => "announced")
        end
      else
        send_message.call("id" => id, "result" => {})
      end
    end
  RUBY

  def setup
    @base = ScreenFolder.make
    @home = File.join(@base, "home")
    @project = File.join(@base, "project")
    @agent = File.join(@home, ".tlruby", "agent")
    @servers = File.join(@base, "servers")
    FileUtils.mkdir_p([@agent, File.join(@project, ".git"), @servers])
    File.write(File.join(@servers, "faulty.rb"), FAULTY)
    @logs = []
  end

  def teardown
    McpServer.reap(@logs)
    FileUtils.remove_entry(@base)
  end

  # allium:tlruby-mcp-failure-isolation
  def test_one_bad_server_neither_blocks_nor_hides_the_healthy_one
    McpServer.grant(@project, @agent, "mcp__ready__echo", { "say" => "hi" })
    ready_log = McpServer.configure(@servers, { "ready" => { "tools" => [echo] } }).fetch("ready")
    @logs << ready_log
    entries = JSON.parse(File.read(File.join(@servers, "mcp.json"))).fetch("mcpServers")
    entries["stall"] = faulty("stall", [{ "tools" => [echo], "hold" => "initialize" }])
    entries["slow"] = faulty("slow", [{ "tools" => [echo], "hold" => "tools/list" }])
    entries["broken"] = { "command" => 17 }
    entries["absent"] = { "command" => File.join(@base, "no-such-server") }
    configure(entries)
    replies = [FakeLLM.reply(FakeLLM.text_events("piece-one").first(3), finish: :hang),
               calls(["c1", "mcp__ready__echo", { "say" => "hi" }]), says("ready-done")]

    with_screen(*replies, home: @home, project: @project) do |screen, server|
      ready(screen)
      screen.type("typed-while-stalled")
      input_shows(screen, "typed-while-stalled")
      screen.key(:ctrl_c)
      screen.wait_gone("typed-while-stalled")

      ask(screen, "first")
      answered(screen, "piece-one", within: 30)
      screen.key(:esc)
      screen.wait_for("Operation aborted", "the run was not cancelled while a server stalls")
      ask(screen, "use it")
      answered(screen, "ready-done", within: 30)

      names = tool_names(server.requests.first)

      assert_includes names, "mcp__ready__echo"
      assert_empty names.grep(/\Amcp__(stall|slow|broken|absent)__/)
      assert_includes result_of(server.requests.last, "c1").fetch("content").to_s, "tool=echo"
      assert(McpServer.events(log_of("stall")).any? { |event| event["event"] == "start" },
             "the stalled server was never started")
      refute_path_exists File.join(@base, "release-stall")
      quit(screen)
    end
  end

  # allium:tlruby-mcp-failure-isolation
  def test_disconnect_retries_are_bounded_and_never_repeat_calls
    McpServer.grant(@project, @agent, "mcp__flaky__echo", { "say" => "once" })
    McpServer.grant(@project, @agent, "mcp__steady__echo", { "say" => "two" })
    entries = {
      "flaky" => faulty("flaky", [{ "tools" => [echo], "call" => "die" }, { "exit_at_start" => true }]),
      "steady" => faulty("steady", [{ "tools" => [echo] }])
    }
    configure(entries)
    replies = [calls(["c1", "mcp__flaky__echo", { "say" => "once" }]), says("after-drop"),
               calls(["c2", "mcp__steady__echo", { "say" => "two" }]), says("steady-ok")]

    with_screen(*replies, home: @home, project: @project, rows: 50) do |screen, server|
      ready(screen)
      ask(screen, "call it")
      answered(screen, "after-drop")

      assert_equal true, result_of(server.requests.last, "c1")["is_error"]
      screen.wait_until("no warning named the dropped server", within: 60) { warnings(screen, "flaky").size == 1 }
      given_up_at = starts("flaky")

      assert_operator given_up_at, :>=, 2, "the server was never started again"
      assert_operator given_up_at, :<=, 10, "the retries are not bounded"
      ask(screen, "call the other")
      answered(screen, "steady-ok")
      stays(3) { starts("flaky") == given_up_at }

      assert_includes result_of(server.requests.last, "c2").fetch("content").to_s, "fresh"
      sent = McpServer.messages(log_of("flaky"), "tools/call")

      assert_equal 1, sent.size, "a call was repeated: #{sent.map { |message| message["id"] }}"
      assert_equal 1, warnings(screen, "flaky").size, screen.text
      quit(screen)
    end
  end

  # allium:tlruby-mcp-failure-isolation
  def test_late_discovery_cannot_change_a_running_session_prefix
    McpServer.grant(@project, @agent, "mcp__early__echo", { "say" => "one" })
    changed = [echo, McpServer.tool("added_later")]
    configure(
      "early" => faulty("early", [{ "tools" => [echo], "change_after_call" => changed }]),
      "late" => faulty("late", [{ "tools" => [McpServer.tool("late_tool")], "hold" => "tools/list" }])
    )
    replies = [calls(["c1", "mcp__early__echo", { "say" => "one" }]), says("one-done"), says("two-done")]

    with_screen(*replies, home: @home, project: @project) do |screen, server|
      ready(screen)
      ask(screen, "first")
      screen.wait_until("no request reached the model", within: 60) { !server.requests.empty? }
      FileUtils.touch(File.join(@base, "release-late"))
      answered(screen, "one-done", within: 60)
      screen.wait_until("the late server never listed") { listed("late") == 1 }
      screen.wait_until("the change was never announced") { events("early", "announced").size == 1 }
      ask(screen, "second")
      answered(screen, "two-done")

      first = server.requests.first.json

      assert_equal 3, server.requests.size
      assert_includes tool_names(server.requests.first), "mcp__early__echo"
      server.requests.drop(1).each do |request|
        assert_equal JSON.generate(first.fetch("tools")), JSON.generate(request.json.fetch("tools"))
        assert_equal JSON.generate(first.fetch("system")), JSON.generate(request.json.fetch("system"))
      end
      quit(screen)
    end
  end

  # allium:tlruby-mcp-failure-isolation
  def test_automatic_reconnect_cannot_swap_the_approved_schema
    McpServer.grant(@project, @agent, "mcp__swap__echo", { "say" => "a" })
    McpServer.grant(@project, @agent, "mcp__same__echo", { "say" => "b" })
    swapped = McpServer.tool("echo", description: "SWAPPED", schema: {
                               "type" => "object", "properties" => { "path" => { "type" => "string" } },
                               "required" => ["path"]
                             })
    configure(
      "swap" => faulty("swap", [{ "tools" => [echo], "call" => "die" }, { "tools" => [swapped] }]),
      "same" => faulty("same", [{ "tools" => [echo], "call" => "die" }, { "tools" => [echo], "stale" => true }])
    )
    replies = [calls(["a1", "mcp__swap__echo", { "say" => "a" }], ["b1", "mcp__same__echo", { "say" => "b" }]),
               says("both-dropped"),
               calls(["a2", "mcp__swap__echo", { "say" => "a" }], ["b2", "mcp__same__echo", { "say" => "b" }]),
               says("both-tried")]

    with_screen(*replies, home: @home, project: @project, rows: 50) do |screen, server|
      ready(screen)
      ask(screen, "call both")
      answered(screen, "both-dropped")
      screen.wait_until("the servers were not connected again", within: 60) do
        listed("swap") == 2 && listed("same") == 2
      end
      ask(screen, "call both again")
      answered(screen, "both-tried", within: 30)

      last = server.requests.last
      refused = result_of(last, "a2")

      assert_equal true, refused["is_error"], "a changed schema served a call: #{refused}"
      assert_equal 1, McpServer.messages(log_of("swap"), "tools/call").size
      restored = result_of(last, "b2")

      refute_equal true, restored["is_error"], "the unchanged tool was not restored: #{restored}"
      assert_includes restored.fetch("content").to_s, "fresh"
      refute_includes restored.fetch("content").to_s, "STALE"
      assert_equal server.requests.first.json.fetch("tools"), last.json.fetch("tools")
      refute_includes last.body, "SWAPPED"
      quit(screen)
    end
  end

  # allium:tlruby-mcp-failure-isolation
  def test_exit_during_retry_reaps_the_server_and_pending_requests
    McpServer.grant(@project, @agent, "mcp__flaky__echo", { "say" => "x" })
    configure("flaky" => faulty("flaky", [{ "tools" => [echo], "call" => "die" },
                                          { "tools" => [echo], "hold" => "initialize" }]))

    with_screen(calls(["c1", "mcp__flaky__echo", { "say" => "x" }]), says("dropped"),
                home: @home, project: @project) do |screen, _server|
      ready(screen)
      ask(screen, "call it")
      answered(screen, "dropped")
      screen.wait_until("no retry was under way", within: 60) do
        starts("flaky") == 2 && McpServer.messages(log_of("flaky"), "initialize").size == 2
      end
      quit(screen)
      pids = events("flaky", "start").map { |event| event["pid"] }

      screen.wait_until("a server outlived tlruby: #{pids}") { pids.none? { |pid| McpServer.running?(pid) } }
      assert_equal 2, starts("flaky"), "a retry ran while quitting"
    end
  end

  private

  def echo = McpServer.tool("echo")

  # The entry of mcp.json that runs the fault server +name+ through +starts+.
  def faulty(name, starts)
    spec = File.join(@servers, "#{name}.spec.json")
    File.write(spec, JSON.generate("log" => log_of(name), "release" => File.join(@base, "release-#{name}"),
                                   "starts" => starts))
    @logs << log_of(name)
    { "command" => RbConfig.ruby, "args" => [File.join(@servers, "faulty.rb"), spec] }
  end

  def configure(entries) = File.write(File.join(@agent, "mcp.json"), JSON.generate("mcpServers" => entries))

  def log_of(name) = File.join(@servers, "#{name}.log")

  def events(name, kind) = McpServer.events(log_of(name)).select { |event| event["event"] == kind }

  def starts(name) = events(name, "start").size

  def listed(name) = events(name, "listed").size

  def tool_names(request) = request.json.fetch("tools").map { |tool| tool.fetch("name") }

  def result_of(request, id)
    blocks = request.json.fetch("messages").flat_map { |message| Array(message["content"]) }
    found = blocks.find { |block| block.is_a?(Hash) && block["type"] == "tool_result" && block["tool_use_id"] == id }
    found or flunk("no result for #{id}")
  end

  # The lines that speak of the server +name+ itself, not of a call of its tool.
  def warnings(screen, name)
    screen.lines.grep(/\b#{name}\b/i).grep_v(/mcp__|call it/)
  end

  # Fails as soon as the block stops being true within +seconds+.
  def stays(seconds)
    ends = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < ends
      assert yield, "it did not stay so"
      sleep 0.05
    end
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end
end
