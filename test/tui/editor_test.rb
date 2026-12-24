# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/tui/editor"
require "support/input_box"
require "support/timing"

# Expected values are Pi's: its tui/test/editor.test.ts,
# word-navigation.test.ts and editor-history-keybindings.test.ts (9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.
class EditorTest < Minitest::Test
  include Timing

  # Every action of Pi's the editor takes but the one that breaks the line.
  ACTIONS = %w[
    cursorUp cursorDown cursorLeft cursorRight cursorWordLeft cursorWordRight cursorLineStart cursorLineEnd
    jumpForward jumpBackward pageUp pageDown deleteCharBackward deleteCharForward deleteWordBackward
    deleteWordForward deleteToLineStart deleteToLineEnd yank yankPop undo historyPrevious historyNext
  ].map { |name| "tui.editor.#{name}" }.freeze

  def test_undoes_a_deleted_korean_word
    editor = TLRuby::TUI::Editor.new("안녕 세상")
    editor.perform("tui.editor.deleteWordBackward")
    assert_equal "안녕 ", editor.text
    editor.perform("tui.editor.undo")
    assert_equal "안녕 세상", editor.text, "undo did not restore the word"
  end

  # ledger: REQ-TUI-4 "빈 입력창"
  def test_every_action_leaves_an_empty_input_box_as_it_is
    editor = editor()
    ACTIONS.each do |action|
      editor.perform(action)
      assert_equal ["", [0, 0]], [editor.text, editor.cursor], action
    end
    editor.cancel_jump

    assert_equal [[""], [0, 0]], editor.window(8)
    assert_empty editor
    assert_equal "", editor.submit

    act(editor, "tui.input.newLine")
    assert_equal ["\n", [1, 0]], [editor.text, editor.cursor]
    act(editor, "undo")
    assert_equal "", editor.text
  end

  # ledger: REQ-TUI-4 "한글 단어"
  def test_moves_deletes_and_yanks_korean_words_whole
    editor = editor("안녕하세요 세상아 반가워")
    act(editor, "cursorWordLeft")
    assert_equal [0, 10], editor.cursor
    act(editor, "cursorWordLeft")
    assert_equal [0, 6], editor.cursor

    act(editor, "deleteWordForward")
    assert_equal "안녕하세요  반가워", editor.text
    act(editor, "yank")
    assert_equal "안녕하세요 세상아 반가워", editor.text

    act(editor, "deleteWordBackward")
    assert_equal "안녕하세요  반가워", editor.text
    act(editor, "undo")
    assert_equal ["안녕하세요 세상아 반가워", [0, 9]], [editor.text, editor.cursor]
  end

  def test_never_splits_a_grapheme
    jamo = "\u1112\u1161\u11AB\u1100\u1173\u11AF"
    editor = editor(jamo)
    act(editor, "deleteCharBackward")
    assert_equal "\u1112\u1161\u11AB", editor.text, "half a Hangul syllable was left"
    act(editor, "cursorLeft")
    assert_equal [0, 0], editor.cursor
    act(editor, "cursorRight")
    assert_equal [0, 3], editor.cursor

    family = "👨\u200D👩\u200D👧"
    editor = editor("a#{family}🇰🇷")
    act(editor, "deleteCharBackward")
    assert_equal "a#{family}", editor.text
    act(editor, "cursorLeft")
    act(editor, "deleteCharForward")
    assert_equal "a", editor.text

    editor = typed(editor(), "😀👍🎉")
    act(editor, "cursorLeft", 2)
    editor.type("x")
    assert_equal "😀x👍🎉", editor.text
  end

  def test_keeps_the_cursor_off_the_middle_of_a_grapheme_that_grows
    editor = typed(editor(), "e\u0301")
    assert_equal [0, 2], editor.cursor
    act(editor, "deleteCharBackward")
    assert_equal "", editor.text

    editor = editor("\u0301")
    act(editor, "cursorLineStart")
    editor.type("e")
    assert_equal ["e\u0301", [0, 2]], [editor.text, editor.cursor]
  end

  # ledger: REQ-TUI-4 "여러 줄 글"
  def test_edits_several_lines_as_pi_does
    editor = editor("첫 줄\n둘째 줄\n셋째 줄")
    assert_equal [2, 4], editor.cursor
    act(editor, "cursorUp")
    assert_equal [1, 4], editor.cursor
    act(editor, "cursorLineStart")
    act(editor, "deleteToLineStart")
    assert_equal ["첫 줄둘째 줄\n셋째 줄", [0, 3]], [editor.text, editor.cursor]
    act(editor, "undo")
    assert_equal "첫 줄\n둘째 줄\n셋째 줄", editor.text

    act(editor, "cursorLineEnd")
    act(editor, "deleteToLineEnd")
    assert_equal "첫 줄\n둘째 줄셋째 줄", editor.text
    act(editor, "tui.input.newLine")
    assert_equal ["첫 줄\n둘째 줄\n셋째 줄", [2, 0]], [editor.text, editor.cursor]

    act(editor, "cursorLeft")
    assert_equal [1, 4], editor.cursor
    act(editor, "cursorRight")
    assert_equal [2, 0], editor.cursor
    act(editor, "deleteCharBackward")
    assert_equal "첫 줄\n둘째 줄셋째 줄", editor.text
  end

  # ledger: REQ-TUI-4 "화면보다 긴 줄"
  def test_wraps_and_moves_through_a_line_longer_than_the_screen
    editor = editor("short\n123456789012345678901234567890")
    editor.resize(15)

    assert_equal [%w[short 12345678901234 56789012345678 90], [2, 3]], editor.window(8)
    assert_equal [%w[56789012345678 90], [2, 1]], editor.window(2)
    act(editor, "cursorUp")
    assert_equal [1, 16], editor.cursor
    act(editor, "cursorUp")
    assert_equal [1, 2], editor.cursor
    act(editor, "cursorUp")
    assert_equal 0, editor.cursor.first
  end

  def test_wraps_after_spaces_and_between_wide_characters_as_pi_does
    { "hello world" => ["hello ", "world"], "abcdefghij" => %w[abcdef ghij], "가나다라마" => %w[가나다 라마],
      "ab 가나다" => ["ab 가", "나다"], "hello     x" => ["hello ", "    x"] }.each do |text, rows|
      editor = editor(text)
      editor.resize(7)

      assert_equal rows, editor.window(8).first, text
    end
  end

  def test_shows_the_rows_that_end_at_the_cursor_and_the_cursor_in_cells
    editor = editor("가나다\n라마")
    assert_equal [%w[가나다 라마], [4, 1]], editor.window(8)
    assert_equal [%w[라마], [4, 0]], editor.window(1)
    act(editor, "cursorUp")
    assert_equal [%w[가나다 라마], [4, 0]], editor.window(8)
  end

  # ledger: REQ-TUI-4 "되돌리기 뒤에 새로 입력"
  def test_typing_after_an_undo_can_be_undone_again
    editor = typed(editor(), "hello")
    act(editor, "undo")
    assert_equal "", editor.text
    typed(editor, "세상")
    act(editor, "undo")
    assert_equal "", editor.text

    editor = editor("abc")
    act(editor, "deleteWordBackward")
    act(editor, "undo")
    typed(editor, " x")
    assert_equal "abc x", editor.text
    act(editor, "undo")
    assert_equal "abc", editor.text
  end

  # ledger: REQ-TUI-4 "Ctrl+7로 들어온 되돌리기"
  def test_ctrl_7_brings_back_a_deleted_korean_word
    box = InputBox.new
    box.type("안녕 세상")
    box.press("w", :ctrl)
    assert_equal "안녕", box.text, "undo did not restore the word: ctrl+w deleted nothing"
    box.press("7", :ctrl)

    assert_equal "안녕 세상", box.text, "undo did not restore the word"
  end

  # ledger: REQ-TUI-4 "1만 줄 입력에서 키당 10ms 이하"
  def test_keys_take_at_most_10_ms_in_a_10000_line_input
    box = InputBox.new
    box.paste(Array.new(10_000) { |number| "line #{number} 한글 내용 and some words" }.join("\n"))
    keys = [["x"], [:backspace], [:up], [:down], [:left, :ctrl], [:right, :ctrl], ["w", :ctrl], ["y", :ctrl],
            ["-", :ctrl], [:enter, :shift], ["k", :ctrl], ["a", :ctrl], ["u", :ctrl], [:page_up], [:page_down],
            ["]", :ctrl], ["w"], ["?"]]
    box.draw
    times = 12.times.flat_map do
      keys.map do |key|
        timed(Process::CLOCK_PROCESS_CPUTIME_ID) do
          box.press(*key)
          box.draw
        end
      end
    end

    assert_operator timing("CPU time of a key and its frame in a 10,000-line input", times).p95, :<=, 10.0
  end

  def test_deletes_words_as_pi_does
    { "foo bar baz" => "foo bar ", "foo bar   " => "foo ", "foo bar..." => "foo bar", "foo.bar" => "foo.",
      "foo:bar" => "foo:", "line one\nline two" => "line one\nline ", "line one\n" => "line one",
      "foo 😀😀 bar" => "foo 😀😀 ", "foo 😀😀 " => "foo " }.each do |text, rest|
      editor = editor(text)
      act(editor, "deleteWordBackward")

      assert_equal rest, editor.text, text.inspect
    end
  end

  def test_stops_between_words_where_pi_does
    assert_equal [11, 7, 4], columns(editor("foo bar... baz"), "cursorWordLeft", 3)
    assert_equal [4, 3, 0], columns(editor("foo.bar"), "cursorWordLeft", 3)
    assert_equal [8, 7, 5, 4, 0], columns(editor("path/to/file"), "cursorWordLeft", 5)
    assert_equal [2, 0], columns(editor("  hello  "), "cursorWordLeft", 2)
    assert_equal [6, 3, 0], columns(editor("foo...bar"), "cursorWordLeft", 3)
    assert_equal [3, 2, 0], columns(editor("你好，世界"), "cursorWordLeft", 3)
    assert_equal [13, 8, 7, 5, 0], columns(editor("hello你好，world世界"), "cursorWordLeft", 5)
  end

  def test_stops_after_words_where_pi_does
    { "path/to/file" => [4, 5, 7, 8, 12], "  hello  " => [7, 9], "foo...bar" => [3, 6, 9],
      "foo.bar baz" => [3, 4, 7], "   foo bar" => [6], "hello你好，world世界" => [5, 7, 8, 13, 15] }
      .each do |text, stops|
      editor = editor(text)
      act(editor, "cursorLineStart")

      assert_equal stops, columns(editor, "cursorWordRight", stops.size), text
    end
  end

  def test_moves_between_lines_by_word
    editor = editor("one\ntwo")
    act(editor, "cursorLineStart")
    act(editor, "cursorWordLeft")
    assert_equal [0, 3], editor.cursor
    act(editor, "cursorWordRight")
    assert_equal [1, 0], editor.cursor
  end

  def test_yanks_the_latest_kill_and_pops_older_ones
    editor = editor()
    act(editor, "yank")
    assert_equal "", editor.text
    %w[first second third].each { |word| replaced_and_killed(editor, word) }

    act(editor, "yank")
    assert_equal "third", editor.text
    %w[second first third].each do |word|
      act(editor, "yankPop")
      assert_equal word, editor.text
    end
  end

  def test_pops_only_after_a_yank_and_only_with_another_entry
    editor = editor("test")
    act(editor, "deleteWordBackward")
    typed(editor, "other")
    act(editor, "yankPop")
    assert_equal "other", editor.text

    editor = editor("only")
    act(editor, "deleteWordBackward")
    act(editor, "yank")
    act(editor, "yankPop")
    assert_equal "only", editor.text
  end

  def test_kills_in_a_row_become_one_entry
    editor = editor("one two three")
    act(editor, "deleteWordBackward", 3)
    act(editor, "yank")
    assert_equal "one two three", editor.text

    editor = editor("line1\nline2\nline3")
    ["line1\nline2\n", "line1\nline2", "line1\n", "line1", ""].each do |rest|
      act(editor, "deleteToLineStart")
      assert_equal rest, editor.text
    end
    act(editor, "yank")
    assert_equal "line1\nline2\nline3", editor.text

    editor = editor("1\n2\n3")
    act(editor, "deleteWordBackward", 5)
    act(editor, "yank")
    assert_equal "1\n2\n3", editor.text

    editor = editor("hello world test")
    act(editor, "cursorLineStart")
    act(editor, "deleteWordForward", 2)
    assert_equal " test", editor.text
    act(editor, "yank")
    assert_equal "hello world test", editor.text
  end

  def test_kills_to_the_end_of_a_line_and_then_the_line_break
    editor = typed(editor(), "ab")
    act(editor, "tui.input.newLine")
    typed(editor, "cd")
    act(editor, "cursorUp")
    act(editor, "cursorLineEnd")
    act(editor, "deleteToLineEnd")
    assert_equal "abcd", editor.text
    act(editor, "deleteToLineEnd")
    assert_equal "ab", editor.text
    act(editor, "yank")
    assert_equal "ab\ncd", editor.text

    editor = editor("line1\nline2")
    act(editor, "cursorUp")
    act(editor, "cursorLineEnd")
    act(editor, "deleteWordForward")
    assert_equal "line1line2", editor.text
    act(editor, "yank")
    assert_equal "line1\nline2", editor.text
  end

  def test_anything_else_ends_a_run_of_kills_and_yanks
    editor = editor("foo bar baz")
    act(editor, "deleteWordBackward")
    editor.type("x")
    act(editor, "deleteWordBackward")
    act(editor, "yank")
    assert_equal "foo bar x", editor.text
    act(editor, "yankPop")
    assert_equal "foo bar baz", editor.text

    editor.type("!")
    act(editor, "yankPop")
    assert_equal "foo bar baz!", editor.text
  end

  def test_yanks_several_lines_into_the_middle_and_pops_them
    editor = editor("SINGLE")
    act(editor, "deleteWordBackward")
    editor.replace("A\nB")
    act(editor, "deleteToLineStart", 3)
    editor.replace("hello world")
    act(editor, "cursorLineStart")
    act(editor, "cursorRight", 6)
    act(editor, "yank")
    assert_equal "hello A\nBworld", editor.text
    act(editor, "yankPop")
    assert_equal "hello SINGLEworld", editor.text
  end

  def test_takes_back_exactly_what_was_yanked_when_it_joins_a_grapheme
    editor = editor()
    %w[z e].each { |word| replaced_and_killed(editor, word) }
    editor.replace("\u0301")
    act(editor, "cursorLineStart")
    act(editor, "yank")
    assert_equal ["e\u0301", [0, 2]], [editor.text, editor.cursor]
    act(editor, "yankPop")

    assert_equal ["z\u0301", [0, 2]], [editor.text, editor.cursor]
  end

  def test_undoes_typing_a_word_at_a_time
    editor = typed(editor(), "hello  ")
    ["hello ", "hello", ""].each do |text|
      act(editor, "undo")
      assert_equal text, editor.text
    end

    editor = typed(editor(), "hello")
    act(editor, "tui.input.newLine")
    typed(editor, "world")
    ["hello\n", "hello", ""].each do |text|
      act(editor, "undo")
      assert_equal text, editor.text
    end
    act(editor, "undo")
    assert_equal "", editor.text
  end

  def test_undoes_each_delete_and_each_yank
    editor = editor("abcdef")
    act(editor, "deleteCharBackward", 2)
    act(editor, "cursorLineStart")
    act(editor, "deleteCharForward")
    assert_equal "bcd", editor.text
    %w[abcd abcde abcdef].each do |text|
      act(editor, "undo")
      assert_equal text, editor.text
    end

    editor = editor("hello ")
    act(editor, "deleteWordBackward")
    act(editor, "yank")
    act(editor, "undo")
    assert_equal "", editor.text
  end

  def test_a_delete_that_deletes_nothing_leaves_nothing_to_undo
    editor = editor()
    typed(editor, "hello")
    act(editor, "deleteWordBackward", 3)
    act(editor, "undo")

    assert_equal "hello", editor.text
  end

  def test_moving_the_cursor_starts_a_new_undo_step
    editor = editor("hello world")
    act(editor, "cursorLeft", 5)
    typed(editor, "lol")
    assert_equal "hello lolworld", editor.text
    act(editor, "undo")
    assert_equal "hello world", editor.text
    editor.type("|")
    assert_equal "hello |world", editor.text
  end

  def test_pasted_text_is_one_undo_step
    editor = typed(editor(), "hello world")
    act(editor, "cursorLeft", 6)
    editor.insert_paste("line1\r\nline2\rline3\tx\u0007\e[31m")
    assert_equal "helloline1\nline2\nline3    x world", editor.text
    act(editor, "undo")
    editor.type("|")
    assert_equal "hello| world", editor.text

    editor = editor()
    editor.insert_paste("line1\nline2\nline3")
    assert_equal [2, 5], editor.cursor
    act(editor, "undo")
    assert_equal "", editor.text
  end

  def test_replacing_the_text_can_be_undone_and_sending_it_cannot
    editor = editor("hello world")
    editor.replace("")
    act(editor, "undo")
    assert_equal "hello world", editor.text

    assert_equal "hello world", editor.submit
    assert_equal "", editor.text
    act(editor, "undo")
    assert_equal "", editor.text
  end

  def test_sends_the_text_without_the_space_around_it
    editor = editor(" \n　안녕\u00A0 세상 \n\n")

    assert_equal "안녕\u00A0 세상", editor.submit
  end

  def test_a_backslash_before_the_cursor_turns_enter_into_a_new_line
    editor = typed(editor(), "\\")
    assert_nil editor.submit
    assert_equal "\n", editor.text

    editor = typed(editor(), "\\\\\\")
    assert_nil editor.submit
    assert_equal "\\\\\n", editor.text

    assert_equal "\\x", typed(editor(), "\\x").submit
  end

  def test_jumps_to_a_character
    editor = editor("hello world")
    act(editor, "cursorLineStart")
    assert_equal [4, 7], Array.new(2) { jumped(editor, "jumpForward", "o").last }
    act(editor, "cursorLineEnd")
    assert_equal [0, 7], jumped(editor, "jumpBackward", "o")

    editor = editor("abc\ndef\nghi")
    assert_equal [0, 0], jumped(editor, "jumpBackward", "a")
    assert_equal [2, 0], jumped(editor, "jumpForward", "g")
    assert_equal [2, 0], jumped(editor, "jumpForward", "q")

    editor = editor("foo(bar) = baz;")
    act(editor, "cursorLineStart")
    assert_equal [[0, 3], [0, 9]], [jumped(editor, "jumpForward", "("), jumped(editor, "jumpForward", "=")]

    editor = editor("Hello World")
    act(editor, "cursorLineStart")
    assert_equal [0, 0], jumped(editor, "jumpForward", "h")
    assert_equal [0, 6], jumped(editor, "jumpForward", "W")
    assert_equal "Hello World", editor.text
  end

  def test_jumping_never_lands_inside_a_grapheme
    editor = editor("e\u0301 e")
    act(editor, "cursorLineStart")

    assert_equal [0, 3], jumped(editor, "jumpForward", "e")
    assert_equal [0, 3], jumped(editor, "jumpBackward", "\u0301")
  end

  def test_another_action_ends_the_wait_for_a_character
    editor = editor("hello world")
    act(editor, "cursorLineStart")
    act(editor, "jumpForward", 2)
    refute_predicate editor, :jumping?
    editor.type("o")
    assert_equal "ohello world", editor.text

    act(editor, "jumpBackward")
    act(editor, "deleteCharForward")
    editor.type("o")
    assert_equal "ooello world", editor.text
  end

  def test_typing_after_a_jump_is_its_own_undo_step
    editor = editor("hello world")
    act(editor, "cursorLineStart")
    editor.type("x")
    jumped(editor, "jumpForward", "o")
    editor.type("Y")
    assert_equal "xhellYo world", editor.text
    act(editor, "undo")
    assert_equal "xhello world", editor.text
  end

  def test_keeps_the_column_across_an_empty_line
    editor = at(editor("2222222222x222\n\n1111111111_111111111111"), 2, 10)
    assert_equal [[1, 0], [0, 10]], cursors(editor, "cursorUp", 2)
    assert_equal [[1, 0], [2, 10]], cursors(editor, "cursorDown", 2)

    editor = at(editor("1234567890\nab\ncd\nef\n1234567890"), 4, 7)
    assert_equal [[3, 2], [2, 2], [1, 2], [0, 7]], cursors(editor, "cursorUp", 4)
    assert_equal [[1, 2], [2, 2], [3, 2], [4, 7]], cursors(editor, "cursorDown", 4)
  end

  def test_moving_sideways_or_editing_forgets_the_kept_column
    text = "1234567890\n\n1234567890"
    { "cursorLeft" => 4, "cursorRight" => 6, "deleteCharBackward" => 4 }.each do |action, column|
      editor = at(editor(text), 2, 5)
      act(editor, "cursorUp", 2)
      act(editor, action)
      act(editor, "cursorDown", 2)

      assert_equal [2, column], editor.cursor, action
    end

    editor = at(editor(text), 2, 8)
    act(editor, "cursorUp", 2)
    editor.type("X")
    act(editor, "cursorDown", 2)
    assert_equal [2, 9], editor.cursor

    editor = at(editor(text), 2, 8)
    act(editor, "cursorUp")
    act(editor, "cursorLineStart")
    act(editor, "cursorUp")
    assert_equal [0, 0], editor.cursor
  end

  def test_word_moves_and_line_ends_set_a_new_column
    editor = at(editor("12345\n\n1234567890"), 2, 3)
    act(editor, "cursorUp", 2)
    act(editor, "cursorLineEnd")
    act(editor, "cursorDown", 2)
    assert_equal [2, 5], editor.cursor

    editor = editor("hello world\n\nhello world")
    act(editor, "cursorUp", 2)
    act(editor, "cursorWordLeft")
    act(editor, "cursorDown", 2)
    assert_equal [2, 6], editor.cursor
    at(editor, 0, 0)
    act(editor, "cursorDown", 2)
    act(editor, "cursorWordRight")
    act(editor, "cursorUp", 2)
    assert_equal [0, 5], editor.cursor
  end

  def test_undo_forgets_the_kept_column
    editor = at(editor("1234567890\n\n1234567890"), 0, 8)
    act(editor, "cursorDown", 2)
    editor.type("X")
    act(editor, "cursorUp", 2)
    assert_equal [0, 9], editor.cursor
    act(editor, "undo")
    assert_equal ["1234567890\n\n1234567890", [2, 8]], [editor.text, editor.cursor]
    act(editor, "cursorUp", 2)
    assert_equal [0, 8], editor.cursor
  end

  def test_right_at_the_very_end_keeps_that_column
    editor = at(editor("111111111x1111111111\n\n333333333_"), 0, 20)
    act(editor, "cursorDown", 2)
    assert_equal [2, 10], editor.cursor
    act(editor, "cursorRight")
    assert_equal [2, 10], editor.cursor
    act(editor, "cursorUp", 2)
    assert_equal [0, 10], editor.cursor
  end

  def test_keeps_the_column_when_the_width_changes
    editor = at(editor("12345678901234567890\n\n12345678901234567890"), 2, 15)
    act(editor, "cursorUp", 2)
    editor.resize(12)
    act(editor, "cursorDown", 2)
    assert_equal 4, editor.cursor.last

    editor = at(editor("short\n12345678901234567890"), 1, 15)
    act(editor, "cursorUp")
    editor.resize(10)
    assert_equal [1, 8], cursors(editor, "cursorDown", 1).last
    assert_equal [0, 5], cursors(editor, "cursorUp", 1).last
    editor.resize(80)
    assert_equal [1, 15], cursors(editor, "cursorDown", 1).last
  end

  def test_keeps_the_column_of_a_line_that_is_wrapped_again
    editor = at(editor("abcdefghijklmnopqr\n123456789012345678\nab"), 0, 18)
    editor.resize(10)
    assert_equal [1, 8], cursors(editor, "cursorDown", 1).last
    editor.resize(80)
    assert_equal [2, 2], cursors(editor, "cursorDown", 1).last
    assert_equal [1, 8], cursors(editor, "cursorUp", 1).last
  end

  def test_pages_by_a_third_of_the_screen_and_at_least_five_rows
    editor = editor((1..40).to_a.join("\n"))
    editor.resize(80, 40)
    act(editor, "pageUp")
    assert_equal 27, editor.cursor.first
    editor.resize(80, 10)
    act(editor, "pageUp")
    assert_equal 22, editor.cursor.first
    act(editor, "pageDown", 9)
    assert_equal 39, editor.cursor.first
    act(editor, "pageUp", 20)
    assert_equal 0, editor.cursor.first
  end

  def test_up_shows_earlier_input_newest_first
    editor = with_history("first", "second", "third")

    %w[third second first first].each do |text|
      act(editor, "cursorUp")
      assert_equal [text, [0, 0]], [editor.text, editor.cursor]
    end
    ["second", "third", ""].each do |text|
      act(editor, "cursorDown")
      assert_equal [text, [0, text.length]], [editor.text, editor.cursor]
    end
  end

  def test_up_from_a_draft_goes_to_its_start_first_and_down_brings_it_back
    editor = with_history("prompt")
    editor.replace("draft")
    act(editor, "cursorLeft", 2)
    act(editor, "cursorUp")
    assert_equal ["draft", [0, 0]], [editor.text, editor.cursor]
    act(editor, "cursorUp")
    assert_equal "prompt", editor.text
    act(editor, "cursorDown")
    assert_equal ["draft", [0, 0]], [editor.text, editor.cursor]
  end

  def test_up_moves_the_cursor_when_there_is_no_history_or_more_text_above
    editor = editor()
    act(editor, "cursorUp")
    assert_equal "", editor.text

    editor = with_history("history item")
    editor.replace("line1\nline2")
    act(editor, "cursorUp")
    editor.type("X")
    assert_equal "line1X\nline2", editor.text
  end

  def test_editing_leaves_the_history
    editor = with_history("old prompt")
    act(editor, "cursorUp")
    editor.type("x")
    assert_equal "xold prompt", editor.text

    editor = with_history("first", "second")
    act(editor, "cursorUp")
    editor.replace("")
    act(editor, "cursorUp")
    assert_equal "second", editor.text
  end

  def test_a_multi_line_entry_starts_at_the_top_going_up_and_at_the_end_going_down
    editor = with_history("older entry", "line1\nline2\nline3", "newer entry")
    act(editor, "cursorUp", 2)
    assert_equal ["line1\nline2\nline3", [0, 0]], [editor.text, editor.cursor]
    act(editor, "cursorDown")
    assert_equal [1, 0], editor.cursor
    act(editor, "cursorUp")
    act(editor, "cursorUp")
    assert_equal "older entry", editor.text
    act(editor, "cursorDown")
    assert_equal ["line1\nline2\nline3", [2, 5]], [editor.text, editor.cursor]
    act(editor, "cursorDown")
    assert_equal "newer entry", editor.text
  end

  def test_the_history_actions_browse_from_anywhere_in_the_text
    editor = with_history("older prompt", "newer\nmultiline prompt")
    editor.replace("draft")
    act(editor, "cursorLeft", 2)

    act(editor, "historyPrevious")
    assert_equal ["newer\nmultiline prompt", [0, 0]], [editor.text, editor.cursor]
    act(editor, "historyPrevious")
    assert_equal "older prompt", editor.text
    act(editor, "historyNext")
    assert_equal ["newer\nmultiline prompt", [1, 16]], [editor.text, editor.cursor]
    act(editor, "historyNext")
    assert_equal ["draft", [0, 3]], [editor.text, editor.cursor]
  end

  def test_undo_after_browsing_the_history_brings_the_draft_back
    editor = with_history("first", "second", "third")
    typed(editor, "current")
    act(editor, "deleteWordBackward")
    act(editor, "cursorUp", 3)
    assert_equal "first", editor.text
    act(editor, "undo")
    assert_equal "", editor.text
    act(editor, "undo")
    assert_equal "current", editor.text
  end

  def test_the_history_keeps_100_entries_and_no_entry_twice
    history = TLRuby::TUI::History.new
    105.times { |number| history.add("prompt #{number}") }
    assert_equal [100, "prompt 104", "prompt 5"], [history.size, history[0], history[99]]

    history = TLRuby::TUI::History.new
    ["", "   ", "  p1  ", "p2", "p3", "p1", "p1"].each { |text| history.add(text) }
    assert_equal %w[p1 p3 p2], Array.new(history.size) { |place| history[place] }
  end

  def test_a_session_gives_the_history_what_the_user_said_as_in_pi
    history = TLRuby::TUI::History.new
    picture = { "type" => "image", "data" => "AA==", "mimeType" => "image/png" }
    history.load([
                   entry("a", "user", "forgotten by the compaction"),
                   entry("b", "user", [{ "type" => "text", "text" => "kept " }, picture,
                                         { "type" => "text", "text" => "prompt" }]),
                   entry("c", "assistant", [{ "type" => "text", "text" => "answer" }]),
                   { "type" => "compaction", "id" => "d", "firstKeptEntryId" => "b", "summary" => "summary" },
                   { "type" => "branch_summary", "id" => "e", "summary" => "another branch" },
                   { "type" => "custom_message", "id" => "f", "content" => "from a plugin" },
                   entry("g", "bashExecution", "ls"),
                   { "type" => "message", "id" => "h", "message" => "not an object" },
                   entry("i", "user", 7),
                   entry("j", "user", [nil, { "type" => "text", "text" => 3 }]),
                   entry("k", "user", "after it")
                 ])

    assert_equal ["after it", "kept prompt"], Array.new(history.size) { |place| history[place] }
  end

  def test_searching_finds_earlier_input_newest_first
    history = TLRuby::TUI::History.new
    ["git commit", "한글 질문", "Git push"].each { |text| history.add(text) }
    search = TLRuby::TUI::History::Search.new(history)
    assert_equal "Git push", search.found

    search.type("git")
    assert_equal "Git push", search.found
    search.older
    assert_equal "git commit", search.found
    search.older
    assert_equal "git commit", search.found
    search.type(" p")
    assert_equal %w[git\ p Git\ push], [search.query, search.found]
    search.type("x")
    assert_nil search.found

    search = TLRuby::TUI::History::Search.new(history)
    search.type("한글")
    search.erase
    assert_equal ["한", "한글 질문"], [search.query, search.found]
  end

  private

  def editor(text = "") = TLRuby::TUI::Editor.new(text)

  def act(editor, action, times = 1)
    name = action.include?(".") ? action : "tui.editor.#{action}"
    times.times { editor.perform(name) }
  end

  def typed(editor, text)
    text.each_grapheme_cluster { |cluster| editor.type(cluster) }
    editor
  end

  # The column after each of +times+ moves.
  def columns(editor, action, times) = cursors(editor, action, times).map(&:last)

  def cursors(editor, action, times)
    Array.new(times) do
      act(editor, action)
      editor.cursor
    end
  end

  def at(editor, line, column)
    act(editor, "cursorUp") while editor.cursor.first > line
    act(editor, "cursorDown") while editor.cursor.first < line
    act(editor, "cursorLineStart")
    act(editor, "cursorRight", column)
    editor
  end

  def jumped(editor, action, character)
    act(editor, action)
    editor.type(character)
    editor.cursor
  end

  def replaced_and_killed(editor, word)
    editor.replace(word)
    act(editor, "deleteWordBackward")
  end

  def with_history(*texts)
    history = TLRuby::TUI::History.new
    texts.each { |text| history.add(text) }
    TLRuby::TUI::Editor.new(history: history)
  end

  def entry(id, role, content)
    { "type" => "message", "id" => id, "message" => { "role" => role, "content" => content } }
  end
end
