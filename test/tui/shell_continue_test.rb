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

  def test_record_shell_continues_llm_when_idle_but_not_for_private_shell
    motion = TLRuby::TUI::Motion.new({})
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    started = []
    app.instance_variable_set(:@agent, Object.new)
    app.define_singleton_method(:sendable?) { true }
    app.define_singleton_method(:flush_shell) { :flushed }
    app.define_singleton_method(:start) { |contents| started << contents }

    public_line = TLRuby::ShellLine.parse("!echo hi")
    public_exec = TLRuby::ShellLine::Execution.new(
      command: public_line.command,
      output: "hi\n",
      exit_code: 0,
      excluded: false,
      cancelled: false,
      truncated: false,
      full_output_path: nil,
      full_output_error: nil,
      timestamp: 1
    )
    app.send(:record_shell, public_exec)
    assert_equal [[[]]], started, "idle !command must continue the LLM turn after running"

    private_exec = TLRuby::ShellLine::Execution.new(
      command: "echo secret",
      output: "secret\n",
      exit_code: 0,
      excluded: true,
      cancelled: false,
      truncated: false,
      full_output_path: nil,
      full_output_error: nil,
      timestamp: 2
    )
    app.send(:record_shell, private_exec)
    assert_equal [[[]]], started, "private !!command must NOT trigger an LLM turn"
  end
end
