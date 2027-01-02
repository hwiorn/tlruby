# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tlruby/tui/buttons"
require "tlruby/tui/conversation"
require "tlruby/tui/effects"
require "tlruby/tui/motion"
require "tlruby/tui/mouse"
require "tlruby/tui/screen"
require "tlruby/tui/scrollback"
require "tlruby/tui/theme"

class ButtonHoverTest < Minitest::Test
  def setup
    @layout = ->(line, w) { TLRuby::TUI::Cells.layout(line, w, :dark) }
    @width = ->(c) { TLRuby::TUI::Cells.width(c) }
  end

  def test_screen_enables_all_motion_mouse_reporting
    assert_includes TLRuby::TUI::Screen::MOUSE_ON, "\e[?1003h"
    assert_includes TLRuby::TUI::Screen::MOUSE_OFF, "\e[?1003l"
  end

  def test_buttons_hover_transitions_and_preserves_done_state
    sb = TLRuby::TUI::Scrollback.new(@layout)
    btns = TLRuby::TUI::Buttons.new(sb, width: @width)
    id = sb.append([TLRuby::TUI::Scrollback::Line.new(runs: [["hello", :text]])])
    btns.attach(id, :assistant) { "hello" }
    sb.resize(40, 5)
    rows = sb.places(sb.shown)

    btn = btns.placements(rows, 40).first
    assert_equal :idle, btn.state

    assert btns.hover(btn.column, btn.row)
    refute btns.hover(btn.column, btn.row), "hovering the same button again should not report a change"
    assert_equal :hover, btns.placements(rows, 40).first.state

    btns.done(btn.press, 10.0)
    assert_equal :done, btns.placements(rows, 40).first.state, "done state should stay visible while hovered"

    assert btns.hover(0, 0)
    refute btns.hover(0, 0)
    assert_equal :done, btns.placements(rows, 40).first.state

    btns.expire(20.0)
    assert_equal :idle, btns.placements(rows, 40).first.state
  end

  def test_mouse_handle_moved_only_redraws_on_hover_change
    sb = TLRuby::TUI::Scrollback.new(@layout)
    mouse = TLRuby::TUI::Mouse.new(sb, width: @width, enabled: true)
    id = sb.append([TLRuby::TUI::Scrollback::Line.new(runs: [["hello", :text]])])
    mouse.buttons.attach(id, :assistant) { "hello" }
    sb.resize(40, 5)
    frame = mouse.draw(sb.shown, TLRuby::TUI::Mouse::Areas.new(conversation: 5, columns: 40))
    btn = frame.buttons.first

    assert_nil mouse.handle({ type: :mouse, action: :moved, button: nil, column: 0, row: 0, modifiers: [] }, 1.0)
    assert_equal TLRuby::TUI::Mouse::REDRAW,
                 mouse.handle({ type: :mouse, action: :moved, button: nil, column: btn.column, row: btn.row, modifiers: [] }, 1.1)
    assert_nil mouse.handle({ type: :mouse, action: :moved, button: nil, column: btn.column + 1, row: btn.row, modifiers: [] }, 1.2)
    assert_equal TLRuby::TUI::Mouse::REDRAW,
                 mouse.handle({ type: :mouse, action: :moved, button: nil, column: 0, row: 0, modifiers: [] }, 1.3)
  end

  def test_conversation_renders_button_hover_style
    assert_equal :button_hover, TLRuby::TUI::Conversation::BUTTON_STYLES[:hover]

    conv = TLRuby::TUI::Conversation.new(TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({})), mouse: true)
    entry = conv.transcript.said(:assistant, "hello\n")
    conv.transcript.send(:attach, entry.block, :assistant) { "hello" }
    conv.rows(40, 10)
    btn_row_idx = nil
    btn_col = nil
    conv.rows(40, 10).each_with_index do |runs, r|
      col = 0
      runs.each do |text, role|
        if role == :button
          btn_row_idx = r
          btn_col = col
          break
        end
        col += TLRuby::TUI::Cells.width(text)
      end
      break if btn_row_idx
    end
    refute_nil btn_row_idx, "expected a :button run in conversation"

    conv.mouse({ type: :mouse, action: :moved, button: nil, column: btn_col, row: btn_row_idx, modifiers: [] }, 1.0)
    hovered = conv.rows(40, 10).fetch(btn_row_idx).any? { |_, role| role == :button_hover }
    assert hovered, "expected hovered button to render with :button_hover role"

    conv.mouse({ type: :mouse, action: :moved, button: nil, column: 0, row: 0, modifiers: [] }, 1.1)
    restored = conv.rows(40, 10).fetch(btn_row_idx).any? { |_, role| role == :button }
    assert restored, "expected button to return to :button role after pointer leaves"
  end

  def test_theme_defines_distinct_button_hover_background
    [
      [:dark, :truecolor, nil],
      [:light, :truecolor, nil],
      [:dark, :indexed, nil],
      [:light, :indexed, nil],
      [:dark, :basic, nil],
      [:light, :basic, nil],
      [:dark, :truecolor, "dracula"],
      [:light, :truecolor, "one-light"]
    ].each do |ground, depth, palette|
      theme = TLRuby::TUI::Theme::Set.new(ground, depth, nil, palette: palette)
      idle = theme.fetch(:button)
      hover = theme.fetch(:button_hover)
      refute_nil hover.bg, "expected :button_hover to have a background for #{ground}/#{depth}/#{palette}"
      refute_equal idle.bg, hover.bg,
                   "expected :button_hover bg to differ from :button bg for #{ground}/#{depth}/#{palette}"
    end
  end
end
