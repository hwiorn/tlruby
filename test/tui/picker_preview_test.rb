# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/tui/picker"

class PickerPreviewTest < Minitest::Test
  def test_picker_preview_slot_responsive
    items = [
      TLRuby::TUI::Picker::Item.new(value: "s1", title: "session-1", description: "main"),
      TLRuby::TUI::Picker::Item.new(value: "s2", title: "session-2", description: "feature")
    ]
    calls = 0
    picker = TLRuby::TUI::Picker.new(items, heading: "Resume", preview: lambda { |item|
      calls += 1
      ["Branch: #{item.description}", "Tokens: 12.4k ($0.02)"]
    })

    # Wide terminal shows preview
    picker.resize(100, 20)
    rendered = picker.rows.map { |runs| runs.map(&:first).join }.join("\n")
    assert_includes rendered, "Branch: main"
    assert_includes rendered, "Tokens: 12.4k ($0.02)"
    assert_equal 1, calls

    # Redraw uses cache (no duplicate callback)
    picker.rows
    assert_equal 1, calls

    # Narrow terminal hides preview gracefully
    picker.resize(50, 20)
    narrow = picker.rows.map { |runs| runs.map(&:first).join }.join("\n")
    refute_includes narrow, "Tokens: 12.4k"
  end

  def test_picker_preview_tracks_selection_and_sanitizes_ansi
    items = [
      TLRuby::TUI::Picker::Item.new(value: "s1", title: "first"),
      TLRuby::TUI::Picker::Item.new(value: "s2", title: "second")
    ]
    picker = TLRuby::TUI::Picker.new(items, preview: ->(item) { ["\e[31mPrompt:\e[0m #{item.title}"] })
    picker.resize(90, 20)
    picker.perform("tui.select.down")
    rendered = picker.rows.map { |runs| runs.map(&:first).join }.join("\n")
    assert_includes rendered, "Prompt: second"
    refute_includes rendered, "\e[31m"
  end

  def test_picker_preview_handles_empty_session
    items = [TLRuby::TUI::Picker::Item.new(value: "empty", title: "empty-session")]
    picker = TLRuby::TUI::Picker.new(items, preview: ->(_item) { nil })
    picker.resize(90, 20)
    refute_empty picker.rows
  end
end
