# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tlruby"
require "tlruby/tui/app"

class ShellContinueTest < Minitest::Test
  def test_run_command_clears_shell_cancel_when_finished
    motion = TLRuby::TUI::Motion.new({})
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    cancel = TLRuby::Agent::Cancel.new
    app.instance_variable_set(:@shell_cancel, cancel)
    app.instance_variable_set(:@shell_run, Object.new)
    tool = app.instance_variable_get(:@transcript).tool("bash", { "command" => "echo hi" }, began: 0.0)
    app.instance_variable_set(:@shell_tool, tool)

    line = TLRuby::ShellLine.parse("!echo hi")
    app.send(:run_command, line, tool, cancel)

    assert_nil app.instance_variable_get(:@shell_cancel),
               "@shell_cancel must be cleared after shell command finishes so wakes/goals/loops continue"
    assert_nil app.instance_variable_get(:@shell_run)
    assert_nil app.instance_variable_get(:@shell_tool)
    assert_nil app.send(:stoppable)
  end
end
