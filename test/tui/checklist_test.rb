# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/tui/checklist"

class ChecklistTest < Minitest::Test
  def list
    TLRuby::TUI::Checklist.new("Take what?", [["settings", :settings, true], ["skills", :skills, true],
                                              ["keys", :keys, false]])
  end

  def shown(window) = window.rows.map { |runs| runs.map(&:first).join }

  def test_the_marks_are_shown_as_they_start
    rows = shown(list)

    assert_equal "Take what?", rows.first
    assert_includes rows, "→ [x] settings"
    assert_includes rows, "  [x] skills"
    assert_includes rows, "  [ ] keys"
  end

  def test_space_marks_and_unmarks_the_line_it_is_on
    window = list

    assert_equal :handled, window.type(" ")
    window.perform("tui.select.down")
    window.perform("tui.select.down")
    window.type(" ")

    assert_equal %i[skills keys], window.marked
    assert_includes shown(window), "→ [x] keys"
    assert_includes shown(window), "  [ ] settings"
  end

  def test_enter_takes_and_escape_cancels
    assert_equal :chosen, list.perform("tui.select.confirm")
    assert_equal :cancelled, list.perform("tui.select.cancel")
    assert_equal %i[settings skills], list.marked
  end

  def test_other_typed_characters_change_nothing
    window = list

    assert_equal :handled, window.type("y")
    assert_equal %i[settings skills], window.marked
  end
end
