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

  # The rows are counted again only for the lines that changed, and whatever
  # was done to the text the count is that of an editor that never saw it.
  def test_editor_scroll_metrics_follow_every_edit
    random = Random.new(5)
    editor = TLRuby::TUI::Editor.new
    editor.resize(24)
    edits = [-> { editor.insert_paste("한글 words that wrap over rows\nshort\n") }, -> { editor.insert_paste("x") },
             -> { editor.perform("tui.editor.deleteCharBackward") }, -> { editor.perform("tui.editor.deleteToLineStart") },
             -> { editor.perform("tui.editor.undo") }, -> { editor.perform("tui.editor.cursorUp") },
             -> { editor.perform("tui.editor.deleteWordBackward") }, -> { editor.resize(random.rand(8..40)) }]
    300.times do |number|
      edits.sample(random: random).call
      lines = editor.text.split("\n", -1)
      total = lines.empty? ? 1 : lines.sum { |line| editor.send(:wrap, line).size }
      assert_equal total, editor.send(:total_rows), "edit #{number}"
      places = lines.each_with_index.flat_map { |line, row| editor.send(:wrap, line).each_index.map { |part| [row, part] } }
      top = random.rand(0..total - 1)
      assert_equal places[top, 4], editor.send(:places_from, top, 4), "edit #{number}" unless lines.empty?
      assert_equal [places.index(editor.send(:visual)) - 3, 0].max, editor.send(:default_top, 4) unless lines.empty?
    end
  end

  def test_editor_scroll_metrics_wrap_no_line_again_when_only_the_cursor_moves
    editor = TLRuby::TUI::Editor.new
    editor.resize(40)
    editor.insert_paste(Array.new(500) { |number| "line #{number} 한글 내용 and some words that wrap" }.join("\n"))
    editor.scroll_metrics(4)
    editor.perform("tui.editor.cursorUp")
    before = GC.stat(:total_allocated_objects)
    editor.scroll_metrics(4)
    assert_operator GC.stat(:total_allocated_objects) - before, :<, 300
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

  def test_popup_scroll_metrics_count_rows_again_only_after_a_change
    window = TLRuby::TUI::Popup.new("Long", TLRuby::TUI::Popup.text("words that wrap over rows\n\n한글 줄\n" * 100), **parts)
    view = window.instance_variable_get(:@view)
    counted = lambda do
      heights = Array.new(view.size) { |index| view.height_of(index) }
      first = view.shown.first
      [heights.sum, window.instance_variable_get(:@body)[3], heights.first(first.line).sum + first.row]
    end
    [60, 20, 31].each do |width|
      window.send(:lay, width, 20)
      assert_equal counted.call, window.body_scroll_metrics, "width #{width}"
      window.scroll_body_to(37)
      assert_equal counted.call, window.body_scroll_metrics, "width #{width}, scrolled"
      assert_equal 37, window.body_scroll_metrics[2]
    end
    view.append(["one more line that wraps too"] * 5)
    assert_equal counted.call, window.body_scroll_metrics

    laid = 0
    view.define_singleton_method(:laid) { |index| (laid += 1) && super(index) }
    window.body_scroll_metrics
    assert_operator laid, :<, 40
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
