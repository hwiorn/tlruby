# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/child_ruby"

class ChildRubyE2ETest < Minitest::Test
  def test_child_ruby_uses_graphics_or_safe_glyph_stops_on_result_and_sanitizes_control_bytes
    # Unknown terminal / tmux falls back to pulsing glyph
    indicator = TLRuby::TUI::ChildRuby.new(graphics_supported: false, effects_enabled: true)
    f0 = indicator.frame(state: :running, elapsed: 0.0)
    f1 = indicator.frame(state: :running, elapsed: 0.4)
    assert_equal :glyph, f0.kind
    refute_equal f0.glyph, f1.glyph
    assert_equal :wine, f0.color

    # Terminal states stop animating and carry outcome color & state text
    done0 = indicator.frame(state: :completed, elapsed: 0.0)
    done1 = indicator.frame(state: :completed, elapsed: 1.0)
    assert_equal done0, done1
    assert_equal :ok, done0.color
    assert_equal "completed", done0.label

    err = indicator.frame(state: :failed, elapsed: 0.5)
    assert_equal :error, err.color
    assert_equal "failed", err.label

    # Effects off -> static glyph even while running
    still = TLRuby::TUI::ChildRuby.new(graphics_supported: false, effects_enabled: false)
    assert_equal still.frame(state: :running, elapsed: 0.0), still.frame(state: :running, elapsed: 0.7)
    refute still.needs_redraw?(states: [:completed, :failed])
    refute still.needs_redraw?(states: [:running])
    assert indicator.needs_redraw?(states: [:running])
    refute indicator.needs_redraw?(states: [:completed])

    # Graphics supported -> graphics mode with bounded shared frame count
    gfx = TLRuby::TUI::ChildRuby.new(graphics_supported: true, effects_enabled: true)
    g0 = gfx.frame(state: :running, elapsed: 0.0)
    assert_equal :graphics, g0.kind
    assert_operator gfx.frame_count, :<=, 8

    # Sanitization strips ANSI/control sequences from untrusted text
    clean = TLRuby::TUI::ChildRuby.sanitize("bad\e_Ga=T\e\\name\x07\nnext")
    refute_includes clean, "\e"
    refute_includes clean, "\x07"
    refute_includes clean, "\n"
  end
end
