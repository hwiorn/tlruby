# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tlruby/tui/buttons"
require "tlruby/tui/conversation"
require "tlruby/tui/scrollback"

class CodeCopyButtonTest < Minitest::Test
  def test_wide_code_fence_still_gets_copy_button_on_top_border
    sb = TLRuby::TUI::Scrollback.new(->(line, w) { TLRuby::TUI::Cells.layout(line, w, :dark) })
    btns = TLRuby::TUI::Buttons.new(sb, width: ->(c) { TLRuby::TUI::Cells.width(c) })
    btns.define(:copy, label: "copy", done: "copied")
    columns = 60
    top = "╭─ bash #{'─' * (columns - 8)}"
    body = "│ omnia herdr autopilot scope-grant 01a2c975 --run-id test"
    bottom = "╰#{'─' * (columns - 1)}"
    id = sb.append([
                     TLRuby::TUI::Scrollback::Line.new([[top, :dim]]),
                     TLRuby::TUI::Scrollback::Line.new([[body, :code]]),
                     TLRuby::TUI::Scrollback::Line.new([[bottom, :dim]])
                   ])
    btns.attach(id, :assistant) { "assistant text" }
    sb.resize(columns, 10)
    rows = sb.places(sb.shown)

    placed = btns.placements(rows, columns)
    copy_btn = placed.find { |p| p.press.action == :copy_code_0 }
    refute_nil copy_btn, "wide fenced code block should still render a copy button on its top border"
    assert_equal 0, copy_btn.row
    assert_equal columns - 4, copy_btn.column
    assert_equal "omnia herdr autopilot scope-grant 01a2c975 --run-id test", btns.snippet(copy_btn.press)
  end
end
