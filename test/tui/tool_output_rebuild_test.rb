# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"
require "tlruby/agent/events"
require "tlruby/llm/message"
require "tlruby/tools/pipeline"

# Ctrl+O in a long conversation on the screen: what is seen changes at once, the
# rest is built between frames, and a search or the entries wait for all of it.
class ToolOutputRebuildTest < Minitest::Test
  TURNS = 150

  def conversation_of(turns = TURNS)
    screen = ClockedApp.new(cols: 80, rows: 24)
    turns.times { turn(screen, _1) }
    screen.settle
    screen
  end

  def turn(screen, number)
    args = { "path" => "file#{number}.rb" }
    screen.app.receive(event("tool_execution_start", tool_call_id: "t#{number}", tool_name: "read", args: args))
    output = Array.new(30) { "out #{number} line #{_1}#{" needle" if _1 == 20}" }.join("\n")
    result = TLRuby::Tools::Result.new([TLRuby::LLM::Text.new(output)], details: {})
    screen.app.receive(event("tool_execution_end", tool_call_id: "t#{number}", tool_name: "read", result: result,
                                                   is_error: false))
  end

  def event(type, **fields) = TLRuby::Agent::Event.new(type: type, **fields)

  def press(screen, name, *modifiers)
    screen.app.handle({ type: :key, key: name, modifiers: modifiers, kind: :press })
  end

  def conversation(screen) = screen.app.instance_variable_get(:@conversation)

  def view(screen) = conversation(screen).transcript.view

  def test_ctrl_o_shows_the_output_at_once_builds_the_rest_between_frames_and_then_rests
    screen = conversation_of
    press(screen, "o", :ctrl)
    screen.draw

    assert screen.row_of("out #{TURNS - 1} line 29"), screen.lines.join("\n")
    refute_predicate view(screen), :settled?
    due = screen.app.due
    assert_in_delta screen.time, due, 0.005
    assert_operator due, :>, screen.time, "time is left for the keys to be read"

    screen.advance(2.0)
    assert_predicate view(screen), :settled?
    drawn = screen.draws
    screen.advance(5.0)
    assert_equal drawn, screen.draws, "nothing is left to draw"
  end

  def test_the_entries_read_right_after_ctrl_o_are_those_of_the_new_rendition
    screen = conversation_of
    press(screen, "o", :ctrl)

    entries = conversation(screen).transcript.entries.select { |kind, _| kind == :tool }

    assert_equal TURNS, entries.size
    assert(entries.all? { |_, text| text.include?("line 29") })
  end

  def test_a_search_opened_while_output_is_being_built_counts_all_of_it_from_the_place_read
    screens = [true, false].map do |wait|
      screen = conversation_of
      12.times { press(screen, :page_up) }
      screen.draw
      press(screen, "o", :ctrl)
      wait ? screen.advance(2.0) : screen.draw
      assert_equal wait, view(screen).settled?
      press(screen, "f", :ctrl, :shift)
      "needle".each_char { press(screen, _1) }
      screen.advance(2.0)
      screen
    end

    assert screens.last.lines.any? { _1.include?("/#{TURNS}") }, screens.last.lines.join("\n")
    assert_equal screens.first.lines, screens.last.lines
  end
end
