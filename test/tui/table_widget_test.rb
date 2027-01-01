# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/table_widget"

class TableWidgetTest < Minitest::Test
  def test_builds_and_renders_native_table_on_buffer
    rect = Ratatui::Rect.new(0, 0, 30, 4)
    buf = Ratatui::Buffer.empty(rect)

    rendered = TLRuby::TUI::TableWidget.render(
      buf,
      rect,
      header: %w[Task Status],
      rows: [%w[RB41 done], %w[RB42 pending]],
      widths: [15, 15],
      selected: 0,
      header_style: Ratatui::Style.new.add_modifier(:bold),
      highlight_style: Ratatui::Style.new.add_modifier(:reversed)
    )
    assert rendered
  end

  def test_returns_false_for_empty_area
    rect = Ratatui::Rect.new(0, 0, 0, 0)
    buf = Ratatui::Buffer.empty(rect)

    refute TLRuby::TUI::TableWidget.render(buf, rect, rows: [%w[a b]], widths: [1, 1])
  end
end
