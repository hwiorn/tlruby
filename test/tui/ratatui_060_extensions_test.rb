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

  def test_effects_fade_to_returns_false_without_tachyonfx
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    unless TLRuby::TUI::Compat.available_extensions[:tachyonfx] && TLRuby::TUI::Compat.frame_cells?
      area = Ratatui::Rect.new(0, 0, 2, 1)
      refute effects.fade_to(nil, area, rgb: [128, 128, 128], duration_ms: 200, elapsed_ms: 50)
    end

    still = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}, strength: "off"))
    area = Ratatui::Rect.new(0, 0, 2, 1)
    refute still.fade_to(Object.new, area, rgb: [128, 128, 128], duration_ms: 200, elapsed_ms: 50)
  end

  def test_compat_detects_synchronized_draw_on_0_5_1_and_above
    assert TLRuby::TUI::Compat.synchronized_draw?
  end
end
