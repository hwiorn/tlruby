# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby"
require "tlruby/command_names"
require "tlruby/tui/commands"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/loop_command"
require "tlruby/tui/timer_command"
require_relative "../support/fake_host"

class LoopCommandTest < Minitest::Test
  LoopFakeSession = Struct.new(:id, :path)
  LoopFakeHost = Struct.new(:session, :notices, :popups, :prompts, :timers, :tasks_opened, keyword_init: true) do
    def notice(text, kind = :info) = notices << [text, kind]
    def open_popup(title, text) = popups << [title, text]
    def send_prompt(text) = prompts << text
    def schedule_timer(seconds, task)
      timers << [seconds, task]
      timers.size
    end
    def open_tasks(filter: nil) = tasks_opened << filter
    def running? = false
  end

  def make_host(dir)
    sess = LoopFakeSession.new("sess-l1", File.join(dir, "sess-l1.jsonl"))
    LoopFakeHost.new(session: sess, notices: [], popups: [], prompts: [], timers: [], tasks_opened: [])
  end

  def test_loop_and_timer_are_registered_in_command_names_and_builtin_commands
    assert_includes TLRuby::CommandNames::BUILTIN, "loop"
    assert_includes TLRuby::CommandNames::REPLACEABLE, "loop"
    assert_includes TLRuby::CommandNames::BUILTIN, "timer"
    assert_includes TLRuby::CommandNames::REPLACEABLE, "timer"

    commands = TLRuby::TUI::Commands.new { |_text, _kind| }
    TLRuby::TUI::BuiltinCommands.register(commands, FakeHost.new)
    assert_includes commands.names, "loop"
    assert_includes commands.names, "timer"
  end

  def test_interval_and_bounded_loop_parsing_status_and_stop
    Dir.mktmpdir do |dir|
      host = make_host(dir)

      TLRuby::TUI::LoopCommand.run("5m check CI status", host)
      assert_equal 1, host.prompts.size
      assert_includes host.prompts.first, "every 5m, 300s"
      assert_includes host.prompts.first, "seconds=300"

      TLRuby::TUI::LoopCommand.run("stop", host)
      TLRuby::TUI::LoopCommand.run("5min check again", host)
      assert_includes host.prompts.last, "every 5m, 300s"

      TLRuby::TUI::LoopCommand.run("stop", host)
      TLRuby::TUI::LoopCommand.run("5 check without unit", host)
      assert_includes host.prompts.last, "5 iterations max"

      TLRuby::TUI::LoopCommand.run("status", host)
      assert_equal 1, host.popups.size
      assert_equal "Loop", host.popups.first[0]
      assert_includes host.popups.first[1], "Schedule: 5x"

      TLRuby::TUI::LoopCommand.run("stop", host)
      assert_includes host.notices.last[0], "Loop stopped"

      TLRuby::TUI::LoopCommand.run("3x fix failing tests", host)
      assert_equal 4, host.prompts.size
      assert_includes host.prompts.last, "3 iterations max"

      # Reject out-of-bounds intervals/counts
      TLRuby::TUI::LoopCommand.run("1s too fast", host)
      assert_equal :error, host.notices.last[1]

      TLRuby::TUI::LoopCommand.run("101x too many", host)
      assert_equal :error, host.notices.last[1]

      TLRuby::TUI::LoopCommand.run("stop", host)
      TLRuby::TUI::LoopCommand.run("20m 20 check deployments", host)
      assert_includes host.prompts.last, "every 20m, 1200s, max 20 iterations"
      assert_includes host.prompts.last, "check deployments"
      assert_includes host.prompts.last, "seconds=1200"

      TLRuby::TUI::LoopCommand.run("stop", host)
      TLRuby::TUI::LoopCommand.run("20min 10x verify metrics", host)
      assert_includes host.prompts.last, "every 20m, 1200s, max 10 iterations"
      assert_includes host.prompts.last, "verify metrics"
    end
  end

  def test_loop_prompts_before_replacing_active_loop_and_supports_resume
    Dir.mktmpdir do |dir|
      sess = LoopFakeSession.new("sess-l2", File.join(dir, "sess-l2.jsonl"))
      prompts = []
      notices = []
      asked = []
      next_answer = false
      host = Object.new
      host.define_singleton_method(:session) { sess }
      host.define_singleton_method(:running?) { false }
      host.define_singleton_method(:prompts) { prompts }
      host.define_singleton_method(:notices) { notices }
      host.define_singleton_method(:send_prompt) { |text| prompts << text }
      host.define_singleton_method(:notice) { |text, kind = :info| notices << [text, kind] }
      host.define_singleton_method(:open_popup) { |*_args| }
      host.define_singleton_method(:ask_popup) do |title, text, choices, safe:, &cb|
        asked << [title, text, choices.map(&:title), safe]
        cb.call(next_answer)
      end

      TLRuby::TUI::LoopCommand.run("5m first check", host)
      assert_equal 1, prompts.size

      # Keep existing loop
      TLRuby::TUI::LoopCommand.run("10m second check", host)
      assert_equal 1, prompts.size
      assert_equal "Replace active loop?", asked.last[0]
      assert_equal %w[Replace Keep], asked.last[2]
      assert_equal false, asked.last[3]
      assert_includes notices.last[0], "Kept existing loop"

      # Replace existing loop
      next_answer = true
      TLRuby::TUI::LoopCommand.run("10m second check", host)
      assert_equal 2, prompts.size
      assert_includes prompts.last, "second check"

      # Stop and resume
      TLRuby::TUI::LoopCommand.run("stop", host)
      TLRuby::TUI::LoopCommand.run("resume", host)
      assert_equal 3, prompts.size
      assert_includes prompts.last, "second check"
      assert_includes notices.last[0], "Loop resumed"
    end
  end

  def test_timer_command_parses_units_and_schedules_task
    Dir.mktmpdir do |dir|
      host = make_host(dir)

      TLRuby::TUI::TimerCommand.run("5min 5분뒤에 알려", host)
      assert_equal [300, "5분뒤에 알려"], host.timers.last
      assert_includes host.notices.last[0], "Task #1"

      TLRuby::TUI::TimerCommand.run("1h 1시간뒤에 작업 진행해", host)
      assert_equal [3600, "1시간뒤에 작업 진행해"], host.timers.last

      TLRuby::TUI::TimerCommand.run("10 unitless minutes", host)
      assert_equal [600, "unitless minutes"], host.timers.last

      TLRuby::TUI::TimerCommand.run("status", host)
      assert_equal [:timer], host.tasks_opened

      TLRuby::TUI::TimerCommand.run("bad task", host)
      assert_equal :error, host.notices.last[1]
    end
  end
end
