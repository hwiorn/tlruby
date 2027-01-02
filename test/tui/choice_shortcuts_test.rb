# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/approval"
require "tlruby/tui/effects"
require "tlruby/tui/motion"
require "tlruby/tui/keybindings"
require "tlruby/tui/model_question"
require "tlruby/tui/picker"
require "tlruby/tui/popup"

class ChoiceShortcutsTest < Minitest::Test
  def parts
    { keys: TLRuby::TUI::Keybindings.new, effects: TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new(ENV)), mouse: true }
  end

  def test_picker_yes_no_accepts_number_shortcuts_and_mouse_click
    picker = TLRuby::TUI::Picker.yes_no("Proceed?")
    picker.resize(40, 10)
    picker.rows

    assert_equal :chosen, picker.type("1")
    assert_equal true, picker.selected.value

    assert_equal :chosen, picker.type("2")
    assert_equal false, picker.selected.value

    assert_equal :handled, picker.type("9")
    assert_equal false, picker.selected.value

    assert_equal :chosen, picker.click_row(1)
    assert_equal true, picker.selected.value
  end

  def test_popup_question_accepts_number_shortcuts_and_mouse_click
    picked = nil
    win = TLRuby::TUI::Popup::Question.new("Continue?", "Confirm action", TLRuby::TUI::Popup::Approval::CHOICES,
                                           safe: false, **parts) { |v| picked = v }
    win.instance_variable_set(:@drawn, true)
    assert_equal :close, win.key("1", [], "1")
    win.closed
    assert_equal true, picked

    picked2 = nil
    win2 = TLRuby::TUI::Popup::Question.new("Continue?", "Confirm action", TLRuby::TUI::Popup::Approval::CHOICES,
                                            safe: true, **parts) { |v| picked2 = v }
    win2.instance_variable_set(:@drawn, true)
    assert_equal :close, win2.key("2", [], "2")
    win2.closed
    assert_equal false, picked2

    picked3 = nil
    win3 = TLRuby::TUI::Popup::Question.new("Continue?", "Confirm action", TLRuby::TUI::Popup::Approval::CHOICES,
                                            safe: false, **parts) { |v| picked3 = v }
    Ratatui::Terminal.test(60, 20).draw { |frame| win3.draw(frame, 20) }
    top = win3.instance_variable_get(:@foot_top)
    wheel = { action: :scroll_up, button: nil, row: top, column: 5 }
    assert_equal TLRuby::TUI::Conversation::REDRAW, win3.mouse(wheel, 0.0)
    assert_equal :close, win3.mouse({ action: :down, button: :left, row: top, column: 5 }, 0.0)
    win3.closed
    assert_equal true, picked3
  end

  def test_popup_approval_respects_quiet_period_for_number_shortcuts
    now = 100.0
    picked = :unset
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "ls" })
    win = TLRuby::TUI::Popup::Approval.new("Allow?", call, clock: -> { now },
                                           choices: TLRuby::TUI::Popup::Approval::GRANTS, **parts) { |v| picked = v }
    win.instance_variable_set(:@drawn, true)
    win.instance_variable_set(:@since, now)

    # During QUIET window, digit does not approve.
    assert_equal :handled, win.key("1", [], "1")
    assert_equal :unset, picked

    # After QUIET window, digit 1 selects :once and closes.
    now = 101.0
    assert_equal :close, win.key("1", [], "1")
    win.closed
    assert_equal :once, picked
  end

  def test_model_question_accepts_number_shortcuts_for_single_and_multi
    single = nil
    mq = TLRuby::TUI::Popup::ModelQuestion.new("Pick one", %w[Alpha Beta], false, **parts) { |v| single = v }
    mq.instance_variable_set(:@drawn, true)
    assert_equal :close, mq.key("2", [], "2")
    mq.closed
    assert_equal "Beta", single

    multi = nil
    mq2 = TLRuby::TUI::Popup::ModelQuestion.new("Pick many", %w[Alpha Beta], true, **parts) { |v| multi = v }
    mq2.instance_variable_set(:@drawn, true)
    assert_equal :handled, mq2.key("1", [], "1")
    assert_equal :close, mq2.key("enter", [], nil)
    mq2.closed
    assert_equal ["Alpha"], multi
  end
end
