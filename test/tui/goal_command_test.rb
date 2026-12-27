# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby"
require "tlruby/command_names"
require "tlruby/tui/commands"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/goal_command"
require_relative "../support/fake_host"

class GoalCommandTest < Minitest::Test
  GoalFakeSession = Struct.new(:id, :path)
  GoalFakeHost = Struct.new(:session, :notices, :popups, :prompts, keyword_init: true) do
    def notice(text, kind = :info) = notices << [text, kind]
    def open_popup(title, text) = popups << [title, text]
    def send_prompt(text) = prompts << text
  end

  def make_host(dir)
    sess = GoalFakeSession.new("sess-g1", File.join(dir, "sess-g1.jsonl"))
    GoalFakeHost.new(session: sess, notices: [], popups: [], prompts: [])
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
end
