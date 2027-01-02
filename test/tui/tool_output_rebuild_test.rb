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

  # Unfolding is for the eye: what is out of sight is open at once and made later.
  def test_only_the_blocks_in_sight_unfold
    screen = conversation_of
    press(screen, "o", :ctrl)
    unfolding = conversation(screen).transcript.instance_variable_get(:@expand_anims).keys

    assert_equal (TURNS - TLRuby::TUI::Transcript::UNFOLDING + 1..TURNS).to_a, unfolding.map { |block| block - unfolding.last + TURNS }
    screen.advance(2.0)
    texts = conversation(screen).transcript.entries.filter_map { |kind, text| text if kind == :tool }
    assert_equal TURNS, texts.count { |text| text.include?("line 29") }
  end

  # But for the few blocks in sight, which unfold for a moment.
  def test_the_entries_read_right_after_ctrl_o_are_those_of_the_new_rendition
    screen = conversation_of
    press(screen, "o", :ctrl)

    entries = conversation(screen).transcript.entries.select { |kind, _| kind == :tool }

    assert_equal TURNS, entries.size
    hidden = TURNS - TLRuby::TUI::Transcript::UNFOLDING
    assert(entries.first(hidden).all? { |_, text| text.include?("line 29") })
  end

  def test_a_search_opened_while_output_is_being_built_counts_all_of_it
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
  end

  # allium:fitting-single-run-layout
  # What fits is handed on as it came, so nobody may change a row in place.
  def test_a_short_single_ascii_run_skips_row_scanning_and_is_not_kept_by_wrap
    text = +"hello"
    pair = [text, :text]
    line = TLRuby::TUI::Scrollback::Line.new(runs: [pair])
    entries = 0
    trace = TracePoint.new(:call) { entries += 1 }
    trace.enable(target: TLRuby::TUI::Cells.method(:ascii_wrap))
    begin
      assert_equal [[["hello", :text]], [["!", :text]]], TLRuby::TUI::Cells.wrap([["hello!", :text]], 5)
      assert_operator entries, :>, 0, "an overflow of the same width is wrapped"
      entries = 0

      assert_equal [[["hello", :text]]], TLRuby::TUI::Cells.wrap(line.runs, 5)
      assert_equal [[[" ", :text], ["hello", :text]]], TLRuby::TUI::Cells.layout(line, 20)

      text.replace("bye")
      assert_equal [[["bye", :text]]], TLRuby::TUI::Cells.wrap(line.runs, 5)
      # An indent of half the width or more is dropped before the fit is measured.
      assert_equal [[["ab", :text]]], TLRuby::TUI::Cells.wrap([["ab", :text]], 10, indent: 9)
      scanned = entries
    ensure
      trace.disable
    end

    assert_equal 0, scanned, "a short ASCII run that fits was scanned for rows"
  end

  # allium:fitting-single-run-layout
  def test_output_rows_keep_exact_styles_indentation_and_graphemes_at_the_width_boundary
    wrap = ->(runs, wide, indent = 0) { TLRuby::TUI::Cells.wrap(runs, wide, indent: indent) }
    said = ->(text) { [[text, :output]] }

    assert_equal [said.call("  ab  ")], wrap.call(said.call("  ab  "), 6)
    assert_equal [said.call("  ab  ")], wrap.call(said.call("  ab   "), 6)
    assert_equal [said.call("")], wrap.call(said.call(""), 6)
    assert_equal [[]], wrap.call([], 6)

    mixed = [["ab", :text], ["cd", :text], ["ef", :code]]
    assert_equal [mixed], wrap.call(mixed, 6), "a line that fits was taken apart"
    assert_equal [[["abcd", :text], ["e", :code]], [["f", :code]]], wrap.call(mixed, 5)

    assert_equal [said.call("한글")], wrap.call(said.call("한글"), 4)
    assert_equal [said.call("한"), said.call("글")], wrap.call(said.call("한글"), 3)
    assert_equal [said.call("e\u0301x")], wrap.call(said.call("e\u0301x"), 2)
    assert_equal [said.call("e\u0301"), said.call("x")], wrap.call(said.call("e\u0301x"), 1)
    family = "👨\u200D👩\u200D👧"
    cells = TLRuby::TUI::Cells.width(family)
    assert_equal [said.call("#{family}a")], wrap.call(said.call("#{family}a"), cells + 1)
    assert_equal [said.call(family), said.call("a")], wrap.call(said.call("#{family}a"), cells)

    margin = ["  ", :text]
    assert_equal [said.call("abcd")], wrap.call(said.call("abcd"), 6, 2)
    assert_equal [said.call("abcd"), [margin, ["e", :output]]], wrap.call(said.call("abcde"), 6, 2)
    assert_equal [said.call("abcd"), [margin, ["ef", :output]]], wrap.call(said.call("abcd ef"), 6, 2)
    assert_equal [said.call("abcd")], wrap.call(said.call("abcd"), 4, 2)
    assert_equal [said.call("abcd"), said.call("e")], wrap.call(said.call("abcde"), 4, 2)

    line = TLRuby::TUI::Scrollback::Line.new(runs: said.call("abcdef"))
    space = [" ", :text]
    assert_equal [[space, ["abcdef", :output]]], TLRuby::TUI::Cells.layout(line, 8)
    assert_equal [[space, ["abcde", :output]], [space, ["f", :output]]], TLRuby::TUI::Cells.layout(line, 7)
    narrow = TLRuby::TUI::Scrollback::Line.new(runs: said.call("ab"))
    [1, 2, 3].each do |width|
      assert_equal [[space, ["a", :output]], [space, ["b", :output]]], TLRuby::TUI::Cells.layout(narrow, width)
    end

    screen = ClockedApp.new(cols: 20, rows: 24)
    screen.start_tool
    screen.draw
    screen.end_tool(failed: true, said: "\e[31m#{"a" * 14}\e[0m\n#{"b" * 15}")
    press(screen, "o", :ctrl)
    screen.settle
    screen.draw
    rows = screen.lines.map(&:rstrip)
    at = rows.index("   #{"a" * 14}")

    assert at, rows.join("\n")
    assert_equal ["", "   #{"b" * 15}"], rows[at + 1, 2], rows.join("\n")
    assert screen.row_of("failed"), rows.join("\n")
    refute(rows.any? { _1.include?("\e") || _1.include?("[31m") }, rows.join("\n"))
  end
end
