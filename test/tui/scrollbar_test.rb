# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/approval"
require "tlruby/tui/editor"
require "tlruby/tui/effects"
require "tlruby/tui/keybindings"
require "tlruby/tui/motion"
require "tlruby/tui/popup"
require "tlruby/tui/scrollbar"

class ScrollbarTest < Minitest::Test
  def parts
    { keys: TLRuby::TUI::Keybindings.new, effects: TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new(ENV)), mouse: true }
  end

  def test_scrollbar_math_and_drag_mapping
    assert_nil TLRuby::TUI::Scrollbar.thumb(total: 5, visible: 5, offset: 0)
    assert_nil TLRuby::TUI::Scrollbar.glyphs(total: 3, visible: 5, offset: 0)

    start_top, size = TLRuby::TUI::Scrollbar.thumb(total: 20, visible: 5, offset: 0)
    assert_equal 0, start_top
    assert_operator size, :>=, 1

    start_bot, = TLRuby::TUI::Scrollbar.thumb(total: 20, visible: 5, offset: 15)
    assert_equal 5 - size, start_bot

    glyphs = TLRuby::TUI::Scrollbar.glyphs(total: 20, visible: 5, offset: 0)
    assert_equal 5, glyphs.size
    assert_includes glyphs.map(&:first), TLRuby::TUI::Scrollbar::THUMB_CHAR
    assert_includes glyphs.map(&:first), TLRuby::TUI::Scrollbar::TRACK_CHAR

    assert_equal 0, TLRuby::TUI::Scrollbar.offset_for_row(row: 0, total: 20, visible: 5)
    assert_equal 15, TLRuby::TUI::Scrollbar.offset_for_row(row: 4, total: 20, visible: 5)
  end

  def test_editor_scroll_metrics_and_scroll_to
    editor = TLRuby::TUI::Editor.new((1..12).map { |i| "line #{i}" }.join("\n"))
    editor.resize(40, 4)
    editor.window(4)

    metrics = editor.scroll_metrics(4)
    assert_equal [12, 4, metrics[2]], metrics
    assert editor.scroll_to(0, 4)
    assert_equal [12, 4, 0], editor.scroll_metrics(4)
    assert editor.scroll_to(8, 4)
    assert_equal [12, 4, 8], editor.scroll_metrics(4)
  end

  def test_approval_popup_renders_scrollbar_drags_and_handles_page_keys
    long_text = (1..25).map { |i| "Detail line #{i} for approval review" }.join("\n")
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "echo ok" })
    win = TLRuby::TUI::Popup::Approval.new(long_text, call, clock: -> { 10.0 }, **parts) { |_v| }
    win.send(:lay, 60, 14)
    win.instance_variable_set(:@drawn, true)
    win.instance_variable_set(:@since, 0.0)

    metrics = win.body_scroll_metrics
    refute_nil metrics
    assert_operator metrics[0], :>, metrics[1]

    col = win.instance_variable_get(:@scrollbar_col)
    body = win.instance_variable_get(:@body)
    refute_nil col

    # Drag scrollbar to bottom
    assert_equal TLRuby::TUI::Conversation::REDRAW,
                 win.mouse({ action: :down, button: :left, column: col, row: body[1] + body[3] - 1 }, 10.0)
    assert_operator win.body_scroll_metrics[2], :>, 0
    assert_equal TLRuby::TUI::Conversation::REDRAW,
                 win.mouse({ action: :up, button: :left, column: col, row: body[1] + body[3] - 1 }, 10.0)

    # PageUp scrolls back up
    before = win.body_scroll_metrics[2]
    assert_equal :handled, win.key(:page_up, [], nil)
    assert_operator win.body_scroll_metrics[2], :<, before
  end
end
