# frozen_string_literal: true

require "support/pi_harness"
require "tlruby/tui/hooks_window"

class HooksWindowTest < Minitest::Test
  include PiHarness

  LOG = "/home/u/.tlruby/agent/logs/errors.jsonl"

  def window
    show = ->(title, text) { @looked = [title, text] }
    TLRuby::TUI::HooksWindow.new(hooks: @kernel.registry.hooks, log: LOG, show: show)
  end

  # The window over the list: its title and what it says now.
  def looked
    title, source = @looked
    "#{title}\n#{source.call}"
  end

  def text(shown)
    shown.resize(120, 60)
    shown.rows.map { |row| row.map(&:first).join }.join("\n")
  end

  # The titles of the list on the screen, walked from its first to its last.
  def titles(shown)
    shown.perform("tui.editor.cursorLineStart")
    seen = []
    while (item = shown.selected) && !seen.include?(item.title)
      seen << item.title
      shown.perform("tui.select.down")
    end
    seen
  end

  def point_at(shown, title)
    titles(shown)
    shown.perform("tui.editor.cursorLineStart")
    60.times { shown.perform("tui.select.down") unless shown.selected&.title == title }
    assert_equal title, shown.selected&.title
    shown.selected
  end

  def choose(shown, title)
    point_at(shown, title)
    shown.perform("tui.select.confirm")
  end

  def test_with_no_hook_set_it_says_so_and_still_offers_all_events
    shown = window

    assert_includes text(shown), "No hooks are set."
    assert_equal ["All events"], titles(shown)
  end

  def test_the_hooks_of_one_event_are_listed_in_the_order_they_run
    lines = []
    plugin("old") do |context|
      lines << (__LINE__ + 1)
      context.hook("tool_call") { |_call| nil }
    end
    plugin("one") do |context|
      lines << (__LINE__ + 1)
      context.on("tool_call") { |_event| nil }
    end
    plugin("two") do |context|
      lines << (__LINE__ + 1)
      context.on("tool_call", tool: "echo") { |_event| nil }
      context.on("turn_start") { |_event| nil }
    end
    shown = window

    assert_equal ["tool_call", "turn_start", "All events"], titles(shown)
    assert_equal "3 hooks", point_at(shown, "tool_call").description
    assert_equal "1 hook", point_at(shown, "turn_start").description
    choose(shown, "tool_call")
    assert_equal ["1. old", "2. one", "3. two"], titles(shown)
    # The RBS runtime check wraps the block given to a checked method, so under
    # it the place a block was written is that of the wrapper.
    placed = !ENV.key?("RBS_TEST_TARGET")
    assert_equal "#{__FILE__}:#{lines[1]} · blocks", point_at(shown, "2. one").description if placed

    choose(shown, "3. two")
    detail = looked
    ["Plugin: two", "Order: 3 of 3", "Blocks: yes", "Tools: echo", "Last run: not run yet", "Last error: none",
     "State: on"].each { |line| assert_includes detail, line }
    assert_includes detail, "Defined at: #{__FILE__}:#{lines[2]}" if placed
    run_agent([{ "say" => "a" }])
    assert_match(/Last run: [\d.]+ ms/, looked)
  end

  def test_escape_goes_back_one_screen_and_closes_from_the_first
    plugin("one") { |context| context.on("turn_start") { nil } }
    shown = window
    choose(shown, "turn_start")
    choose(shown, "1. one")

    assert_equal :handled, shown.perform("tui.select.confirm")
    assert_equal ["1. one"], titles(shown), "the list does not stay under the window of a hook"
    assert_equal :handled, shown.perform("tui.select.cancel")
    assert_equal "turn_start", shown.selected.title
    assert_equal :cancelled, shown.perform("tui.select.cancel")
  end

  def test_all_events_shows_every_event_of_pi_hooked_or_not
    plugin("one") { |context| context.on("turn_start") { nil } }
    shown = window
    choose(shown, "All events")

    assert_equal TLRuby::PiHooks::Events::ALL.keys, titles(shown)
    assert_equal "1 hook", point_at(shown, "turn_start").description
    assert_equal "0 hooks", point_at(shown, "input").description
    choose(shown, "input")
    assert_includes text(shown), "No hooks are set for this event."
  end

  def test_an_event_of_a_missing_feature_says_what_brings_it
    shown = window
    choose(shown, "All events")

    assert_equal "0 hooks", point_at(shown, "mcp_servers_change").description
    assert_equal "comes with custom providers", point_at(shown, "provider_stream_event").description
    choose(shown, "provider_stream_event")
    assert_includes text(shown), "Not available yet: it comes with custom providers."
  end

  def test_a_hook_of_a_built_in_mod_is_shown_and_marked
    @kernel.registry.built_in("tasks")
    plugin("tasks") { |context| context.on("turn_start") { nil } }
    shown = window
    choose(shown, "turn_start")
    choose(shown, "1. tasks")

    assert_includes looked, "Plugin: tasks (built-in)"
  end

  def test_a_plugin_unloaded_while_it_is_looked_at_is_said_to_be_gone
    plugin("one") { |context| context.on("turn_start") { nil } }
    plugin("two") { |context| context.on("turn_start") { nil } }
    shown = window
    choose(shown, "turn_start")
    choose(shown, "2. two")
    @kernel.unload("two")

    assert_includes looked, "This hook is gone: its plugin was unloaded."
    assert_equal ["1. one"], titles(shown)
    @kernel.unload("one")
    assert_includes text(shown), "No hooks are set for this event."
    shown.perform("tui.select.cancel")
    assert_equal ["All events"], titles(shown)
  end

  def test_opened_during_a_run_it_shows_the_hooks_and_changes_nothing
    plugin("one") { |context| context.on("tool_call") { |_event| nil } }
    seen = nil
    look = lambda do
      shown = window
      choose(shown, "tool_call")
      choose(shown, "1. one")
      seen = looked
    end
    @echo.define_singleton_method(:execute) do |arguments, signal: nil|
      look.call
      TLRuby::Tools::Result.text(arguments["say"].to_s)
    end
    before = @kernel.registry.who
    loop, = run_agent([{ "say" => "a" }, "done"])

    assert_includes seen, "Plugin: one"
    assert_equal before, @kernel.registry.who
    assert_equal ["a"], results(loop).map { |result| said(result) }
    assert_equal "", warnings
  end

  def test_a_plugin_stopped_by_its_errors_is_shown_as_off
    plugin("slow") { |context| context.on("turn_start", limit: 0.05) { sleep } }
    events.fire("turn_start") { {} }
    shown = window
    choose(shown, "turn_start")

    assert_equal "off after errors", point_at(shown, "1. slow").marks.first
    choose(shown, "1. slow")
    assert_includes looked, "State: off after errors"
    assert_includes looked, "Last error: did not finish within 0.05 s"
  end

  def test_control_characters_in_a_plugin_name_or_error_do_not_reach_the_screen
    plugin("ev\e[2Jil\u0007") { |context| context.on("turn_start") { raise "bad\e]0;x\u0007\nworse" } }
    events.fire("turn_start") { {} }
    shown = window
    screens = [text(shown)]
    choose(shown, "turn_start")
    screens << text(shown)
    shown.perform("tui.select.confirm")
    screens << looked

    screens.each { |screen| refute_match(/[[:cntrl:]&&[^\n]]/, screen) }
    assert_includes screens.last, "Last error: "
    # A line break in an error must not make a line that reads as the window's.
    assert_match(/^Last error: .*worse/, screens.last)
  end

  def test_the_last_error_and_the_place_of_the_error_log_are_shown
    plugin("bad") { |context| context.on("turn_start") { raise "broke" } }
    events.fire("turn_start") { {} }
    shown = window
    choose(shown, "turn_start")
    choose(shown, "1. bad")

    assert_includes looked, "Last error: broke (RuntimeError)"
    assert_includes looked, "Error log: #{LOG}"
  end

  def test_the_error_of_an_older_hook_is_kept_and_still_comes_out
    plugin("old") { |context| context.hook("note") { |_payload| raise "no" } }
    assert_raises(RuntimeError) { @kernel.emit("note", 1) }
    shown = window
    choose(shown, "note")
    choose(shown, "1. old")

    assert_includes looked, "Last error: no (RuntimeError)"
    assert_match(/Last run: [\d.]+ ms/, looked)
  end

  def test_with_all_hooks_disabled_no_hook_of_a_plugin_runs_blocking_ones_included
    ran = []
    @kernel.registry.built_in("session")
    plugin("session") { |context| context.hook("tool_execute") { |_call| ran << :own } }
    plugin("guard") do |context|
      context.on("tool_call") { |_event| { block: true } }
      context.hook("tool_call") { |_call| [:deny, "no"] }
      context.around("tool", guard: true) { |_value, _following| raise "no" }
    end
    @kernel.registry.disable_plugin_hooks
    loop, = run_agent([{ "say" => "a" }, "done"])
    answer = @kernel.registry.hooks.call("tool", "value") { |value| value }

    assert_equal [[:own], ["a"], "value"], [ran, results(loop).map { |result| said(result) }, answer]
    refute events.heard?("tool_call")
    shown = window
    assert_includes text(shown), "All hooks of plugins are off: disableAllHooks is set in your settings."
    choose(shown, "tool_call")
    choose(shown, "2. guard")
    assert_includes looked, "State: off: disableAllHooks"
  end

  def test_only_the_users_own_settings_can_disable_all_hooks
    Dir.mktmpdir do |home|
      Dir.mktmpdir do |cwd|
        mine = File.join(home, ".tlruby", "agent")
        theirs = File.join(cwd, ".tlruby")
        [mine, theirs].each { |folder| FileUtils.mkdir_p(folder) }
        load = -> { TLRuby::Config.load(home: home, cwd: cwd, env: {}) }
        File.write(File.join(theirs, "settings.json"), '{"disableAllHooks": true}')
        refute load.call.disable_all_hooks

        File.write(File.join(mine, "settings.json"), '{"disableAllHooks": true}')
        File.write(File.join(theirs, "settings.json"), '{"disableAllHooks": false}')
        config = load.call
        assert config.disable_all_hooks
        assert(config.notices.any? { |notice| notice.include?("disableAllHooks") })

        File.write(File.join(mine, "settings.json"), '{"disableAllHooks": "yes"}')
        assert_raises(TLRuby::Config::Invalid) { load.call }
      end
    end
  end
end
