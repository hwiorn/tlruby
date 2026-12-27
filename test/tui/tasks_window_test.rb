# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"
require "tlruby/tasks"
require "tlruby/tui/tasks_window"

class TasksWindowTest < Minitest::Test
  class Source
    attr_accessor :rows, :text
    attr_reader :cancelled, :reads

    def initialize
      @reads = []
      @text = ""
      @rows = []
    end

    def snapshot = rows

    def cancel(key)
      @cancelled = key
      :stopping
    end

    def page(key, offset, bytes)
      return unless text && rows.any? { |row| row.key == key }

      @reads << bytes
      from = offset.negative? ? [text.bytesize + offset, 0].max : offset
      [text.byteslice(from, bytes).to_s.scrub, text.bytesize]
    end
  end

  def setup
    @source = Source.new
    keys = TLRuby::TUI::Keybindings.new
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    @terminal = Ratatui::Terminal.test(100, 40)
    @window = TLRuby::TUI::TasksWindow.new(@source, keys: keys, effects: effects) { |detail| @detail = detail }
    @first = TLRuby::Tasks::Key.new(Object.new, :command, 1)
    @source.rows = [row(@first)]
  end

  def row(key)
    TLRuby::Tasks::Row.new(key, :running, "check", Time.now, 1.0, nil, "/tmp", nil, nil, nil)
  end

  def draw(window)
    @terminal.draw { |frame| window.draw(frame, 40) }
    @terminal.lines.join("\n")
  end

  def test_a_stale_view_never_cancels_a_new_job_with_the_same_number
    assert_includes draw(@window), "check"
    @source.rows = [row(TLRuby::Tasks::Key.new(Object.new, :command, 1))]
    @window.key("x", [], "x")
    assert_equal @first, @source.cancelled
  end

  def test_static_output_does_not_reread_the_same_page_on_each_tick
    draw(@window)
    @source.text = "abcd" * 40_000 + "\nfirst tail"
    @window.key(:enter, [], nil)
    assert_includes draw(@detail), "first tail"
    @source.reads.clear
    10.times { |tick| @detail.tick(tick.to_f) }
    assert_operator @source.reads.sum, :<=, 10
    @source.text += "\nnext tail"
    @detail.tick(20.0)
    assert_includes draw(@detail), "next tail"
    @detail.key("/", [], "/")
    @detail.paste("not here")
    20.times { |tick| @detail.tick(30.0 + tick) }
    assert_includes draw(@detail), "No match"
    @source.reads.clear
    10.times { |tick| @detail.tick(80.0 + tick) }
    assert_operator @source.reads.sum, :<=, 10
  end

  def test_mouse_scroll_retains_the_reading_position_as_new_output_arrives
    draw(@window)
    @source.text = (1..80).map { |n| "line #{n}" }.join("\n")
    @window.key(:enter, [], nil)
    assert_includes draw(@detail), "line 80"
    wheel = { type: :mouse, action: :scroll_up, button: nil, column: 50, row: 18, modifiers: [] }
    @detail.mouse(wheel, 0.0)
    @detail.tick(0.1)
    refute_includes draw(@detail), "line 80"
    @source.text += "\nline 81"
    @detail.tick(1.0)
    refute_includes draw(@detail), "line 81"
  end

  def test_log_search_spans_pages_and_disappears_on_a_replaced_log
    draw(@window)
    # Split the UTF-8 character inside the query at the start of the last page.
    suffix = " across\n" + "row\n" * 8000 + "end of file\n"
    padding = TLRuby::TUI::TasksWindow::Detail::PAGE - suffix.bytesize - 2
    @source.text = "row\n" * 45_000 + "needle-한" + suffix.sub("row", " " * padding + "row")
    @window.key(:enter, [], nil)
    assert_includes draw(@detail), "end of file"
    @detail.key("/", [], "/")
    @detail.paste("needle-한")
    20.times do |n|
      @detail.tick(n.to_f)
      break if draw(@detail).include?("needle-한  across")
    end
    assert_includes draw(@detail), "needle-한  across"
    assert_operator @source.reads.max, :<=, 65_536
    @source.text = nil
    @detail.tick(100.0)
    assert_includes draw(@detail), "unavailable"
    refute_includes draw(@detail), "needle-한  across"
  end
end
