# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby"
require "tlruby/command_names"
require "tlruby/tui/commands"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/loop_command"
require_relative "../support/fake_host"

class LoopCommandTest < Minitest::Test
  LoopFakeSession = Struct.new(:id, :path)
  LoopFakeHost = Struct.new(:session, :notices, :popups, :prompts, keyword_init: true) do
    def notice(text, kind = :info) = notices << [text, kind]
    def open_popup(title, text) = popups << [title, text]
    def send_prompt(text) = prompts << text
  end

  def make_host(dir)
    sess = LoopFakeSession.new("sess-l1", File.join(dir, "sess-l1.jsonl"))
    LoopFakeHost.new(session: sess, notices: [], popups: [], prompts: [])
  end

  def test_loop_is_registered_in_command_names_and_builtin_commands
    assert_includes TLRuby::CommandNames::BUILTIN, "loop"
    assert_includes TLRuby::CommandNames::REPLACEABLE, "loop"

    commands = TLRuby::TUI::Commands.new { |_text, _kind| }
    TLRuby::TUI::BuiltinCommands.register(commands, FakeHost.new)
    assert_includes commands.names, "loop"
  end

  def test_interval_and_bounded_loop_parsing_status_and_stop
    Dir.mktmpdir do |dir|
      host = make_host(dir)

      TLRuby::TUI::LoopCommand.run("5m check CI status", host)
      assert_equal 1, host.prompts.size
      assert_includes host.prompts.first, "every 5m, 300s"
      assert_includes host.prompts.first, "delay_seconds=300"

      TLRuby::TUI::LoopCommand.run("status", host)
      assert_equal 1, host.popups.size
      assert_equal "Loop", host.popups.first[0]
      assert_includes host.popups.first[1], "Schedule: 5m"

      TLRuby::TUI::LoopCommand.run("stop", host)
      assert_includes host.notices.last[0], "Loop stopped"

      TLRuby::TUI::LoopCommand.run("3x fix failing tests", host)
      assert_equal 2, host.prompts.size
      assert_includes host.prompts.last, "3 iterations max"

      # Reject out-of-bounds intervals/counts
      TLRuby::TUI::LoopCommand.run("1s too fast", host)
      assert_equal :error, host.notices.last[1]

      TLRuby::TUI::LoopCommand.run("50x too many", host)
      assert_equal :error, host.notices.last[1]
    end
  end
end
