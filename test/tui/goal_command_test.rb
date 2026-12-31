# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby"
require "tlruby/command_names"
require "tlruby/tui/commands"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/goal_command"
require "tlruby/tools/goal"
require "tlruby/tui/history"
require "tlruby/tui/app"
require_relative "../support/fake_host"

class GoalCommandTest < Minitest::Test
  GoalFakeSession = Struct.new(:id, :path)
  GoalFakeHost = Struct.new(:session, :notices, :popups, :prompts, :running, keyword_init: true) do
    def notice(text, kind = :info) = notices << [text, kind]
    def open_popup(title, text) = popups << [title, text]
    def send_prompt(text) = prompts << text
    def running? = !!running
  end

  def make_host(dir, running: false)
    sess = GoalFakeSession.new("sess-g1", File.join(dir, "sess-g1.jsonl"))
    GoalFakeHost.new(session: sess, notices: [], popups: [], prompts: [], running: running)
  end

  def test_goal_is_registered_in_command_names_and_builtin_commands
    assert_includes TLRuby::CommandNames::BUILTIN, "goal"
    assert_includes TLRuby::CommandNames::REPLACEABLE, "goal"

    commands = TLRuby::TUI::Commands.new { |_text, _kind| }
    TLRuby::TUI::BuiltinCommands.register(commands, FakeHost.new)
    assert_includes commands.names, "goal"
  end

  def test_start_status_stop_and_resume_lifecycle
    Dir.mktmpdir do |dir|
      host = make_host(dir)

      TLRuby::TUI::GoalCommand.run("status", host)
      assert_includes host.notices.last[0], "No active goal"

      TLRuby::TUI::GoalCommand.run('Finish Stage 3 --max-iterations 12 --verify "bin/typecheck"', host)
      assert_equal 1, host.prompts.size
      assert_includes host.prompts.first, "Finish Stage 3"
      assert_includes host.prompts.first, "max 12 iterations"
      assert_includes host.prompts.first, "bin/typecheck"

      TLRuby::TUI::GoalCommand.run("status", host)
      assert_equal 1, host.popups.size
      assert_equal "Goal", host.popups.first[0]
      assert_includes host.popups.first[1], "Finish Stage 3"
      assert_includes host.popups.first[1], "State: running"

      TLRuby::TUI::GoalCommand.run("stop", host)
      assert_includes host.notices.last[0], "Goal paused"

      TLRuby::TUI::GoalCommand.run("resume", host)
      assert_equal 2, host.prompts.size
      assert_includes host.prompts.last, "Resume goal"
      assert_includes host.prompts.last, "Finish Stage 3"
    end
  end

  def test_duplicate_goal_and_resume_while_running_do_not_start_second_loop
    Dir.mktmpdir do |dir|
      host = make_host(dir, running: true)
      TLRuby::TUI::GoalCommand.run("Initial objective --max-iterations 2", host)
      assert_equal 1, host.prompts.size

      TLRuby::TUI::GoalCommand.run("Duplicate objective", host)
      assert_equal 1, host.prompts.size
      assert_includes host.notices.last[0], "Goal already running"

      TLRuby::TUI::GoalCommand.run("resume", host)
      assert_equal 1, host.prompts.size
      assert_includes host.notices.last[0], "already running in the current loop"
    end
  end

  def test_next_continuation_advances_until_max_iterations_and_respects_pause
    Dir.mktmpdir do |dir|
      host = make_host(dir)
      TLRuby::TUI::GoalCommand.run("Ship fix --max-iterations 2 --verify \"bundle exec ruby -v\"", host)

      p1 = TLRuby::TUI::GoalCommand.next_continuation(host)
      refute_nil p1
      assert_includes p1, "iteration 1/2"
      assert_includes p1, "Ship fix"

      p2 = TLRuby::TUI::GoalCommand.next_continuation(host)
      refute_nil p2
      assert_includes p2, "iteration 2/2"

      assert_nil TLRuby::TUI::GoalCommand.next_continuation(host)
      assert_includes host.notices.last[0], "Goal stopped after 2 iterations"

      TLRuby::TUI::GoalCommand.run("stop", host)
      assert_nil TLRuby::TUI::GoalCommand.next_continuation(host)
    end
  end

  def test_leading_integer_shorthand_sets_max_iterations
    obj, max_iter, verify = TLRuby::TUI::GoalCommand.parse_options("20 Implement widget suite")
    assert_equal "Implement widget suite", obj
    assert_equal 20, max_iter
    assert_nil verify

    obj2, max_iter2, verify2 = TLRuby::TUI::GoalCommand.parse_options('15x Run checks --verify "rake test"')
    assert_equal "Run checks", obj2
    assert_equal 15, max_iter2
    assert_equal "rake test", verify2

    obj3, max_iter3, _ = TLRuby::TUI::GoalCommand.parse_options("20 Fix bug --max-iterations 5")
    assert_equal "Fix bug", obj3
    assert_equal 5, max_iter3
  end

  def test_agent_goal_tool_stops_done_blocks_and_reports_status
    Dir.mktmpdir do |dir|
      host = make_host(dir)
      tool = TLRuby::Tools::Goal.new(host.session)

      empty = tool.execute({ "action" => "status" }, signal: nil)
      assert_includes empty.content.first.text, "No active goal"

      TLRuby::TUI::GoalCommand.run("Finish refactor --max-iterations 5", host)
      assert_includes host.prompts.first, "call the goal tool"

      status = tool.execute({ "action" => "status" }, signal: nil)
      assert_includes status.content.first.text, "State: running"
      assert_includes status.content.first.text, "Finish refactor"

      stopped = tool.execute({ "action" => "stop", "reason" => "awaiting user review" }, signal: nil)
      assert_includes stopped.content.first.text, "marked paused"
      assert_nil TLRuby::TUI::GoalCommand.next_continuation(host)

      TLRuby::TUI::GoalCommand.run("resume", host)
      done = tool.execute({ "action" => "done", "reason" => "all tests green" }, signal: nil)
      assert_includes done.content.first.text, "marked done"
      assert_nil TLRuby::TUI::GoalCommand.next_continuation(host)

      TLRuby::TUI::GoalCommand.run("Second goal --max-iterations 3", host)
      blocked = tool.execute({ "action" => "blocked", "reason" => "missing credentials" }, signal: nil)
      assert_includes blocked.content.first.text, "marked blocked"
      assert_nil TLRuby::TUI::GoalCommand.next_continuation(host)

      invalid = tool.execute({ "action" => "nope" }, signal: nil)
      assert invalid.is_error
    end
  end

  def test_sort_out_records_slash_commands_in_history_for_ctrl_r
    history = TLRuby::TUI::History.new
    app = TLRuby::TUI::App.allocate
    app.instance_variable_set(:@history, history)
    app.define_singleton_method(:command?) { |text| text.start_with?("/goal") }
    app.send(:sort_out, "/goal 20 Fix rendering")
    assert_includes history.entries, "/goal 20 Fix rendering"
  end

  def test_goal_prompts_before_replacing_active_goal
    Dir.mktmpdir do |dir|
      sess = GoalFakeSession.new("sess-g2", File.join(dir, "sess-g2.jsonl"))
      prompts = []
      notices = []
      asked = []
      next_answer = false
      host = Object.new
      host.define_singleton_method(:session) { sess }
      host.define_singleton_method(:running?) { true }
      host.define_singleton_method(:send_prompt) { |text| prompts << text }
      host.define_singleton_method(:notice) { |text, kind = :info| notices << [text, kind] }
      host.define_singleton_method(:open_popup) { |*_args| }
      host.define_singleton_method(:ask_popup) do |title, text, choices, safe:, &cb|
        asked << [title, text, choices.map(&:title), safe]
        cb.call(next_answer)
      end

      TLRuby::TUI::GoalCommand.run("First goal", host)
      assert_equal 1, prompts.size

      # Keep existing goal
      TLRuby::TUI::GoalCommand.run("Second goal", host)
      assert_equal 1, prompts.size
      assert_equal "Replace active goal?", asked.last[0]
      assert_equal %w[Replace Keep], asked.last[2]
      assert_equal false, asked.last[3]
      assert_includes notices.last[0], "Kept existing goal"

      # Replace existing goal
      next_answer = true
      TLRuby::TUI::GoalCommand.run("Second goal", host)
      assert_equal 2, prompts.size
      assert_includes prompts.last, "Second goal"
      records = File.readlines(TLRuby::TUI::GoalCommand.checkpoint_path(host), chomp: true).map { |l| JSON.parse(l) }
      assert_equal "paused", records[-2]["state"]
      assert_equal "replaced by new goal", records[-2]["reason"]
      assert_equal "running", records[-1]["state"]
      assert_equal "Second goal", records[-1]["objective"]
    end
  end
end
