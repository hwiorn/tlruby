# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/tui/child_ruby"

class ChildRubyE2ETest < Minitest::Test
  def test_child_ruby_uses_graphics_or_a_safe_glyph_in_both_views
    gfx = TLRuby::TUI::ChildRuby.new(graphics_supported: true, effects_enabled: true)
    assert_equal :graphics, gfx.frame(state: :running, elapsed: 0.0).kind

    fallback = TLRuby::TUI::ChildRuby.new(graphics_supported: false, effects_enabled: true)
    f0 = fallback.frame(state: :running, elapsed: 0.0)
    f1 = fallback.frame(state: :running, elapsed: 0.4)
    assert_equal :glyph, f0.kind
    assert_equal :wine, f0.color
    refute_equal f0.glyph, f1.glyph
  end

  def test_child_ruby_stops_on_result_and_never_moves_with_effects_off
    anim = TLRuby::TUI::ChildRuby.new(graphics_supported: false, effects_enabled: true)
    done0 = anim.frame(state: :completed, elapsed: 0.0)
    done1 = anim.frame(state: :completed, elapsed: 1.0)
    assert_equal done0, done1
    assert_equal :ok, done0.color
    assert_equal "completed", done0.label

    fail_f = anim.frame(state: :failed, elapsed: 0.5)
    assert_equal :error, fail_f.color
    assert_equal "failed", fail_f.label

    off = TLRuby::TUI::ChildRuby.new(graphics_supported: false, effects_enabled: false)
    assert_equal off.frame(state: :running, elapsed: 0.0), off.frame(state: :running, elapsed: 0.8)
    refute off.needs_redraw?(states: [:running])
  end

  def test_child_ruby_releases_placements_on_every_terminal_transition
    gfx = TLRuby::TUI::ChildRuby.new(graphics_supported: true, effects_enabled: true)
    gfx.frame(state: :running, elapsed: 0.0)
    gfx.frame(state: :running, elapsed: 0.4)
    assert_equal 2, gfx.release_all
    assert_equal 0, gfx.release_all
  end

  def test_child_ruby_mod_and_graphics_failure_do_not_break_the_screen
    clean = TLRuby::TUI::ChildRuby.sanitize("evil\e_Ga=T\e\\payload\x07\nline")
    refute_includes clean, "\e"
    refute_includes clean, "\x07"
    refute_includes clean, "\n"

    fallback = TLRuby::TUI::ChildRuby.new(graphics_supported: false, effects_enabled: false)
    f = fallback.frame(state: :running, elapsed: 0.0)
    assert_equal :glyph, f.kind
    assert_equal "◈", f.glyph
    assert_equal "◇", fallback.frame(state: :queued, elapsed: 0.0).glyph
    assert_equal "◆", fallback.frame(state: :completed, elapsed: 0.0).glyph
    assert_equal "✕", fallback.frame(state: :failed, elapsed: 0.0).glyph
  end

  def test_child_ruby_frames_are_shared_and_idle_updates_stop
    gfx = TLRuby::TUI::ChildRuby.new(graphics_supported: true, effects_enabled: true)
    assert_operator gfx.frame_count, :<=, 8
    assert gfx.needs_redraw?(states: [:running])
    refute gfx.needs_redraw?(states: [:completed, :failed, :stopped])
  end
end
