# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/compat"
require "tlruby/tui/effects"
require "tlruby/tui/motion"
require "tlruby/tui/spinner"

class Ratatui060ExtensionsTest < Minitest::Test
  FakeTarget = Struct.new(:calls) do
    def set_cell(x, y, cell)
      calls << [x, y, cell]
    end
  end

  def test_spinner_ticks_and_renders_via_set_cell
    spinner = TLRuby::TUI::Spinner.new(name: :dots)
    first = spinner.symbol
    spinner.tick!
    refute_equal first, spinner.symbol

    target = FakeTarget.new([])
    area = Ratatui::Rect.new(3, 5, 1, 1)
    assert spinner.render(target, area)
    assert_equal 1, target.calls.length
    assert_equal [3, 5], target.calls.first[0, 2]

    empty_area = Ratatui::Rect.new(0, 0, 0, 0)
    assert spinner.render(target, empty_area)
    assert_equal 1, target.calls.length
  end

  # The newest characters, drawn over "old new 한" and the row below it.
  def glowing(arrivals, at, env = { "COLORTERM" => "truecolor" }, rows: 0..1)
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new(env))
    shown = nil
    Ratatui::Terminal.test(10, 2).draw do |frame|
      ["old new \u{D55C}", "ab"].each_with_index { |text, y| frame.render_widget(Ratatui::Line.new([Ratatui::Span.raw(text)]), Ratatui::Rect.new(0, y, 10, 1)) }
      effects.light(frame, effects.glow(arrivals, at: at), rows: rows, width: 10)
      shown = Array.new(2) { |y| Array.new(10) { |x| frame.cell(x, y).style } }
    end
    shown.map { |row| row.map { |style| [style.fg.to_s, style.has_modifier?(:bold)] } }
  end

  def test_new_text_fades_from_one_colour_of_the_glow_to_the_other
    from, upto = TLRuby::TUI::Theme::GLOW.fetch(nil).map { |colour| format("#%02X%02X%02X", *colour) }
    # Six characters: the two below, the wide one and "new".
    start = glowing([[0.0, 6]], 0.0)
    assert_equal [[from, true]] * 2, start[1].first(2)
    assert_equal [[from, true]] * 3, start[0][4..6]
    assert_equal [from, true], start[0][8]
    assert_equal [["Reset", false]] * 3, start[0].first(3), "old text lit up"

    shades = [0.0, 0.1, 0.2, 0.3].map { |at| glowing([[0.0, 6]], at)[0][4].first }
    assert_equal 4, shades.uniq.size, "it does not fade"
    assert_equal [upto, true], glowing([[0.0, 6]], 0.3999)[0][4]
    assert_equal ["Reset", false], glowing([[0.0, 6]], 0.4)[0][4]
  end

  def test_each_arrival_fades_by_its_own_age
    shown = glowing([[0.0, 4], [0.3, 2]], 0.3)
    refute_equal shown[1][0], shown[0][4]
    assert_equal [true, true], [shown[1][0].last, shown[0][4].last]
  end

  def test_more_new_text_than_there_are_rows_fades_what_is_shown
    shown = glowing([[0.0, 50]], 0.2, rows: 1..1)
    assert_equal ["Reset", false], shown[0][8]
    refute_equal TLRuby::TUI::Theme::GLOW.fetch(nil).map { |colour| format("#%02X%02X%02X", *colour) }.first, shown[1][0].first
  end

  def test_without_24_bit_colour_new_text_is_only_bold
    assert_equal ["Reset", true], glowing([[0.0, 2]], 0.2, { "TERM" => "xterm-256color" })[1][0]
  end

  def test_compat_detects_synchronized_draw_on_0_5_1_and_above
    assert TLRuby::TUI::Compat.synchronized_draw?
  end
end
