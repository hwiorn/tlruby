# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/app"
require "tlruby/tui/commands"
require "tlruby/tui/builtin_commands"
require_relative "../support/fake_host"

class PromptHintTest < Minitest::Test
  def make_app
    commands = TLRuby::TUI::Commands.new { |_text, _kind| }
    TLRuby::TUI::BuiltinCommands.register(commands, FakeHost.new)
    app = TLRuby::TUI::App.allocate
    app.instance_variable_set(:@commands, commands)
    app
  end

  def test_slash_command_highlighted_only_at_prompt_start
    app = make_app

    assert_equal [["/goal", :ruby_strong], [" fix tests", :text]],
                 app.send(:highlight_prompt_runs, "/goal fix tests", first_line: true)
    assert_equal [["check /goal and /Users/a", :text]],
                 app.send(:highlight_prompt_runs, "check /goal and /Users/a", first_line: true)
    assert_equal [["/goal second line", :text]],
                 app.send(:highlight_prompt_runs, "/goal second line", first_line: false)
    assert_equal [["see ", :text], ["@app.rb", :accent_strong]],
                 app.send(:highlight_prompt_runs, "see @app.rb", first_line: false)
  end

  def test_command_ghost_hint_shown_after_known_slash_command_before_args
    app = make_app

    assert_equal " <objective> | status | resume | stop", app.send(:command_ghost_hint, "/goal")
    assert_equal "<objective> | status | resume | stop", app.send(:command_ghost_hint, "/goal ")
    assert_equal "<5min|3x|5> <prompt> | status | resume | stop", app.send(:command_ghost_hint, "/loop ")
    assert_nil app.send(:command_ghost_hint, "/goal fix tests")
    assert_nil app.send(:command_ghost_hint, "/unknown ")
    assert_nil app.send(:command_ghost_hint, "hello /goal ")
  end
end
