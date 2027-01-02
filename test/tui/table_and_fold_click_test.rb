# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tlruby/tui/effects"
require "tlruby/tui/motion"
require "tlruby/tui/transcript"

class TableAndFoldClickTest < Minitest::Test
  def setup
    @effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    @transcript = TLRuby::TUI::Transcript.new(@effects, auto_fold_tools: false)
    @transcript.shown(40, 30)
  end

  def test_table_only_toggles_on_hint_or_collapsed_bottom_border
    md = <<~MD
      | Column A | Column B | Column C | Column D |
      | --- | --- | --- | --- |
      | value one long | value two long | value three long | value four long |

      after
    MD
    entry = @transcript.said(:assistant, md)
    @transcript.shown(40, 30)
    assert entry.has_table?

    view = @transcript.view
    places = view.places(view.shown).select { |pl| pl.block == entry.block }
    cell_place = places.find { |pl| %i[table_head table_odd table_even].include?(view.line(pl.shown.line)&.kind) }
    bottom_place = places.find { |pl| view.line(pl.shown.line)&.runs&.first&.first.to_s.start_with?("└─") }
    refute_nil cell_place
    refute_nil bottom_place

    # Clicking a table cell must NOT toggle the table.
    refute @transcript.toggle_block(entry.block, line: cell_place.shown.line)
    refute entry.table_expanded?

    # Clicking the collapsed table's bottom border (with expand cue) expands it.
    assert @transcript.toggle_block(entry.block, line: bottom_place.shown.line)
    assert entry.table_expanded?

    @transcript.shown(40, 30)
    expanded_places = view.places(view.shown).select { |pl| pl.block == entry.block }
    hint_place = expanded_places.find { |pl| view.line(pl.shown.line)&.kind == :table_hint }
    body_place = expanded_places.find { |pl| view.line(pl.shown.line)&.runs&.first&.first.to_s.start_with?("│ ") }
    refute_nil hint_place
    refute_nil body_place

    # Clicking an expanded table content row must NOT collapse it.
    refute @transcript.toggle_block(entry.block, line: body_place.shown.line)
    assert entry.table_expanded?

    # Clicking the "expanded table · click to collapse" hint row collapses it.
    assert @transcript.toggle_block(entry.block, line: hint_place.shown.line)
    refute entry.table_expanded?
  end

  def test_expanded_thinking_block_only_toggles_on_header_line
    entry = @transcript.said(:thinking, "line one\nline two\nline three\n")
    @transcript.finish_reply
    @transcript.shown(60, 20)
    assert entry.foldable?

    # Expand if folded, or collapse if expanded — check both directions cleanly.
    view = @transcript.view
    unless entry.folded?
      assert @transcript.toggle_block(entry.block)
    end
    assert entry.folded?

    @transcript.shown(60, 20)
    collapsed_place = view.places(view.shown).find { |p| p.block == entry.block }
    refute_nil collapsed_place

    # Clicking the collapsed summary header expands it.
    assert @transcript.toggle_block(entry.block, line: collapsed_place.shown.line)
    refute entry.folded?

    @transcript.shown(60, 20)
    places = view.places(view.shown).select { |pl| pl.block == entry.block }
    body_place = places.find { |pl| pl.shown.runs.map(&:first).join.include?("line two") }
    refute_nil body_place

    # Clicking a body line inside an expanded thinking block must NOT collapse it.
    refute @transcript.toggle_block(entry.block, line: body_place.shown.line)
    refute entry.folded?
  end

  def test_tool_block_click_uses_public_collapsed_and_ignores_body_lines
    tool = @transcript.tool("bash", { "command" => "ls" })
    tool.finish(TLRuby::Tools::Result.new([TLRuby::LLM::Text.new("file1.rb\nfile2.rb\nfile3.rb")]), false)
    @transcript.shown(60, 20)

    view = @transcript.view
    places = view.places(view.shown).select { |pl| pl.block == tool.block }
    header_place = places.find { |pl| pl.shown.runs.map(&:first).join.include?("◆") }
    body_place = places.find { |pl| pl.shown.runs.map(&:first).join.include?("file2.rb") }
    refute_nil header_place
    refute_nil body_place

    # Clicking body line must NOT raise NoMethodError or collapse the expanded tool.
    refute @transcript.toggle_block(tool.block, line: body_place.shown.line)

    # Clicking header line toggles cleanly without raising private method error.
    assert @transcript.toggle_block(tool.block, line: header_place.shown.line)
  end
end
