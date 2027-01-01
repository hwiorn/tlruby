# frozen_string_literal: true

# The wheel cases marked "from Pi" follow packages/tui/test/wheel-scroll.test.ts,
# and the selection and copy cases marked "from Pi" packages/tui/test/tui-alt-screen.test.ts
# at 9d2e941, MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "minitest/autorun"
require "test_helper"
require "open3"
require "rbconfig"
require "tlruby/clipboard"
require "tlruby/tui/mouse"
require "support/scrollback_layout"
require "support/tui_session"

# ScrollbackLayout, with the rows of what the user wrote filled to the width as
# the screen fills them.
module PaddedLayout
  def self.call(line, width)
    rows = ScrollbackLayout.call(line, width)
    return rows unless %i[user user_more].include?(line.kind)

    rows.map do |runs|
      used = runs.sum { |text, _| text.grapheme_clusters.sum { |one| ScrollbackLayout.width(one) } }
      runs + [[" " * [width - used, 0].max, :user]]
    end
  end
end

# A conversation with a mouse, drawn as the screen would draw it.
class Desk
  Scrollback = TLRuby::TUI::Scrollback

  attr_reader :view, :mouse, :frame, :rows

  def initialize(width: 40, height: 8, enabled: true, wheel: TLRuby::TUI::Wheel.new(3))
    @view = Scrollback.new(PaddedLayout)
    @view.resize(width, height)
    @mouse = TLRuby::TUI::Mouse.new(@view, width: ScrollbackLayout::WIDTH, enabled: enabled, wheel: wheel)
    @width = width
    @height = height
    @indicator = @input = @list = nil
    @now = 100.0
  end

  attr_accessor :now, :indicator, :input, :list

  # A message as Transcript keeps it: a blank line, then its lines, and a button.
  def say(*lines, kind: :assistant, source: lines.join("\n"), open: false)
    id = view.append([Scrollback::Line.new(kind: :blank), *lines.map { |line| of(line, kind) }], open: open)
    mouse.buttons.attach(id, kind) { source }
    id
  end

  def notes(*lines) = view.append(lines.map { |line| Scrollback::Line.of(line) })

  def of(line, kind)
    return line unless line.is_a?(String)

    Scrollback::Line.new(runs: [[line, kind == :user ? :user : :text]], kind: kind == :user ? :user : :text)
  end

  def draw
    @rows = view.shown
    @frame = mouse.draw(rows, TLRuby::TUI::Mouse::Areas.new(conversation: @height, columns: @width,
                                                           indicator: @indicator, input: @input, list: @list))
    self
  end

  def screen = rows.map { |row| ScrollbackLayout.text(row.runs).rstrip }

  def send_mouse(action, column, row, button: :left, modifiers: [])
    mouse.handle({ type: :mouse, action: action, button: button, column: column, row: row, modifiers: modifiers }, now)
  end

  def click(column, row)
    send_mouse(:down, column, row)
    send_mouse(:up, column, row).tap { draw }
  end

  def drag(from, to)
    send_mouse(:down, *from)
    send_mouse(:drag, *to)
    send_mouse(:up, *to).tap { draw }
  end

  # The column and row on the screen of the first +text+ drawn.
  def where(text)
    screen.each_with_index do |drawn, row|
      at = drawn.index(text) or next
      return [drawn[0, at].grapheme_clusters.sum { |one| ScrollbackLayout.width(one) }, row]
    end
    raise "#{text.inspect} is not on the screen:\n#{screen.join("\n")}"
  end

  def button(number = 0) = frame.buttons.fetch(number)
  def press_button(number = 0) = click(button(number).column, button(number).row)
  def selected = frame.marks.map { |mark| [mark.row, mark.from, mark.upto] }
end

module DeskHelpers
  def desk(...) = Desk.new(...).draw

  def copied(result)
    refute_nil result, "nothing came of it"
    assert_equal :copy, result.kind
    result.value
  end
end

class MouseButtonTest < Minitest::Test
  include DeskHelpers

  def test_a_markdown_answer_is_copied_as_its_source
    desk = self.desk
    source = "## Title\n\nSome **bold** `code`\n- one"
    answer = desk.say("Title", "", "Some bold code", "• one", source: source)
    result = desk.draw.press_button

    assert_equal :press, result.kind
    assert_equal [answer, :copy], [result.value.block, result.value.action]
    assert_equal source, desk.mouse.buttons.source(result.value.block)
  end

  def test_the_button_is_at_the_right_end_of_the_first_row_of_a_message
    desk = self.desk
    desk.say("first answer")
    desk.say("what I asked", kind: :user)
    desk.draw

    assert_equal ["copy", "copy"], desk.frame.buttons.map(&:text)
    assert_equal [1, 3], desk.frame.buttons.map(&:row)
    assert_equal [36, 36], desk.frame.buttons.map(&:column), "flush right"
  end

  def test_korean_and_emoji_are_copied_whole_and_the_button_does_not_cover_them
    desk = self.desk(width: 20)
    desk.say("한글 답변입니다 🎉🎉", source: "한글 답변입니다 🎉🎉")
    desk.draw

    assert_equal 0, desk.button.row, "the first row is full, so the button takes the blank row above"
    assert_equal "한글 답변입니다 🎉🎉", desk.mouse.buttons.source(desk.press_button.value.block)
  end

  def test_a_message_longer_than_the_screen_is_copied_whole
    desk = self.desk
    source = Array.new(50) { |number| "line #{number}" }.join("\n")
    desk.say(*source.split("\n"), source: source)
    desk.draw

    assert_equal [0], desk.frame.buttons.map(&:row), "on the first row of it that is on the screen"
    result = desk.press_button
    assert_equal source, desk.mouse.buttons.source(result.value.block)
    desk.view.top
    assert_equal [1], desk.draw.frame.buttons.map(&:row), "back on the first row of the message"
  end

  def test_the_button_never_covers_text_on_a_narrow_screen
    (6..30).each do |width|
      desk = self.desk(width: width, height: 4)
      desk.say("a first row of some words", "둘째 줄", "and a rather longer third line of it")
      desk.say("short", kind: :user)
      desk.view.top
      12.times do
        desk.draw
        assert_clear_of_text(desk, width)
        desk.view.page_down(1)
      end
    end
  end

  def assert_clear_of_text(desk, width)
    blocks = desk.frame.buttons.map { |button| button.press.block }
    assert_equal blocks.uniq, blocks, "width #{width}: one button a message"
    desk.frame.buttons.each do |button|
      under = desk.rows.fetch(button.row).runs.map(&:first).join.rstrip
      used = under.grapheme_clusters.sum { |one| ScrollbackLayout.width(one) }

      free = used.zero? ? 0 : used + 1
      assert_operator button.column, :>=, free, "width #{width}: #{button.text} covers #{under.inspect}"
      assert_operator button.column + button.width, :<=, width, "width #{width}: #{button.text} runs off"
    end
  end

  # Eighteen letters fill a row of a screen 20 wide.
  FULL = "abcdefghijklmnopqr"

  def test_a_full_first_visible_row_leaves_the_button_to_the_next_with_room
    desk = self.desk(width: 20, height: 5)
    answer = desk.say(FULL, FULL, FULL, "room", FULL, FULL, FULL)
    desk.draw

    assert_equal "room", desk.screen[1].strip
    assert_equal [[answer, 1]], desk.frame.buttons.map { |button| [button.press.block, button.row] }
  end

  def test_a_tall_message_with_no_room_on_the_screen_has_no_button
    desk = self.desk(width: 20, height: 5)
    tall = desk.say(*Array.new(12, FULL))
    desk.draw
    assert_empty desk.frame.buttons

    short = desk.say("short")
    assert_equal [short], desk.draw.frame.buttons.map { |button| button.press.block }

    desk.view.top
    assert_equal [[tall, 0]], desk.draw.frame.buttons.map { |button| [button.press.block, button.row] },
                 "the blank row above its first row"
  end

  def test_the_button_follows_the_scrolling_and_is_pressed_through_it
    desk = self.desk(height: 6)
    answer = desk.say(*Array.new(30) { |number| "line #{number}" })
    button = desk.draw.button
    assert_equal 0, button.row
    desk.send_mouse(:down, button.column, button.row)
    desk.send_mouse(:scroll_up, 1, 1, button: nil)
    assert desk.mouse.settle(desk.now)
    desk.draw

    result = desk.send_mouse(:up, button.column, button.row)
    assert_equal [:press, answer], [result.kind, result.value.block]
    desk.mouse.buttons.done(result.value, desk.now)
    desk.view.page_up(5)
    assert_equal [["copied", 0]], desk.draw.frame.buttons.map { |spot| [spot.text, spot.row] }
  end

  def test_a_streaming_answer_has_no_button
    desk = self.desk
    answer = desk.say("being written", open: true)
    desk.draw

    assert_empty desk.frame.buttons
    desk.view.close(answer)
    assert_equal ["copy"], desk.draw.frame.buttons.map(&:text)
  end

  def test_releasing_off_the_button_presses_nothing
    desk = self.desk
    desk.say("an answer")
    button = desk.draw.button
    desk.send_mouse(:down, button.column, button.row)
    desk.send_mouse(:drag, 2, 3)

    refute_equal :press, desk.send_mouse(:up, 2, 3)&.kind
    assert_empty desk.draw.frame.marks, "a press on a button selects nothing"

    desk.send_mouse(:down, 2, 3)
    refute_equal :press, desk.send_mouse(:up, button.column, button.row)&.kind, "pressed elsewhere"
  end

  def test_a_button_is_pressed_after_scrolling
    desk = self.desk
    first = desk.say("the first answer")
    20.times { |number| desk.notes("filler #{number}") }
    last = desk.say("the last answer")
    assert_equal [last], desk.draw.frame.buttons.map { |button| button.press.block }
    desk.view.top
    result = desk.draw.press_button

    assert_equal first, result.value.block
  end

  def test_the_button_says_how_the_copy_went_for_a_while
    desk = self.desk
    desk.say("an answer")
    press = desk.draw.press_button.value
    desk.mouse.buttons.done(press, desk.now)

    assert_equal ["copied"], desk.draw.frame.buttons.map(&:text)
    assert_equal :done, desk.button.state
    assert_in_delta desk.now + 1.5, desk.mouse.due, 0.001
    refute desk.mouse.settle(desk.now + 1.4), "not over yet"
    assert desk.mouse.settle(desk.now + 1.5)
    assert_equal ["copy"], desk.draw.frame.buttons.map(&:text)
    assert_nil desk.mouse.due

    desk.mouse.buttons.done(press, desk.now, reason: "copy failed")
    assert_equal ["copy failed"], desk.draw.frame.buttons.map(&:text)
    assert_equal :failed, desk.button.state
  end

  def test_without_a_clipboard_program_the_terminal_is_asked_or_the_reason_told
    desk = self.desk
    desk.say("an answer")
    clipboard = TLRuby::Clipboard.new(env: {}, platform: "x86_64-linux", which: ->(_name) {})
    press = desk.draw.press_button.value
    written = clipboard.write(desk.mouse.buttons.source(press.block))

    assert_equal "\e]52;c;#{["an answer"].pack("m0")}\a", written.sequence
    assert_includes written.note, "OSC 52"
    desk.mouse.buttons.done(press, desk.now, reason: written.failure && "copy failed")
    assert_equal ["copied"], desk.draw.frame.buttons.map(&:text)
    assert_equal :done, desk.button.state

    too_long = clipboard.write("x" * 200_000)
    assert_includes too_long.failure, "too large"
    desk.mouse.buttons.done(press, desk.now, reason: too_long.failure && "copy failed")
    assert_equal ["copy failed"], desk.draw.frame.buttons.map(&:text)
    assert_equal :failed, desk.button.state
  end

  def test_copied_text_has_no_control_characters
    desk = self.desk
    desk.say("colored", source: "a\e[31mred\e[0m\r\nb\u0000c\t\e]0;title\ad\u0007\u007f\u009b")
    press = desk.draw.press_button.value

    assert_equal "ared\nbc\td", desk.mouse.buttons.source(press.block)
  end

  def test_a_mod_can_add_a_button_of_its_own
    desk = self.desk
    desk.mouse.buttons.define(:rerun, label: "rerun", on: %i[tool])
    desk.say("$ ls", kind: :tool)
    desk.say("an answer")
    desk.draw

    assert_equal ["copy", "rerun", "copy"], desk.frame.buttons.map(&:text)
    assert_equal [:copy, :rerun], desk.frame.buttons.first(2).map { |button| button.press.action }
    assert_equal :rerun, desk.press_button(1).value.action
    first, second = desk.frame.buttons.first(2)
    assert_operator first.column + first.width, :<, second.column
  end

  def test_moving_the_pointer_redraws_only_on_button_hover_change
    desk = self.desk
    desk.say("an answer")
    button = desk.draw.button

    assert_equal TLRuby::TUI::Mouse::REDRAW, desk.send_mouse(:moved, button.column, button.row, button: nil)
    assert_nil desk.send_mouse(:moved, button.column, button.row, button: nil)
    assert_equal TLRuby::TUI::Mouse::REDRAW, desk.send_mouse(:moved, 3, 3, button: nil)
    assert_nil desk.send_mouse(:moved, 3, 3, button: nil)
    assert_nil desk.send_mouse(:down, 3, 3, button: :right)
    assert_nil desk.send_mouse(:drag, 4, 3), "no drag without a press"
    assert_nil desk.mouse.due
    refute desk.mouse.settle(desk.now + 10)
  end
end

class MouseSelectionTest < Minitest::Test
  include DeskHelpers

  def test_a_selection_within_a_line
    desk = self.desk
    desk.say("alpha beta gamma")
    desk.draw
    column, row = desk.where("beta")

    assert_equal "beta", copied(desk.drag([column, row], [column + 3, row]))
    assert_equal [[row, column, column + 4]], desk.selected
    assert_equal "beta", copied(desk.drag([column + 3, row], [column, row])), "backwards too"
  end

  def test_a_click_selects_nothing
    desk = self.desk
    desk.say("alpha beta")
    desk.draw

    refute_equal :copy, desk.click(*desk.where("beta"))&.kind
    assert_empty desk.frame.marks
  end

  def test_a_selection_across_wrapped_rows_has_no_breaks_of_its_own
    desk = self.desk(width: 14, height: 12)
    desk.say("one two three four five", "a line of its own")
    desk.draw

    assert_operator desk.rows.size, :>, 4, "the lines are wrapped"
    result = desk.drag(desk.where("two"), desk.where("own").then { |column, row| [column + 2, row] })
    assert_equal "two three four five\na line of its own", copied(result)
  end

  # What the user wrote is drawn filled to the width.
  def test_padding_and_margin_are_left_out
    desk = self.desk(width: 30)
    desk.say("short", "lines", kind: :user)
    desk.draw
    _, first = desk.where("short")

    assert_equal "short\nlines", copied(desk.drag([0, first], [29, first + 1]))
    assert_equal [[first, 1, 6], [first + 1, 1, 6]], desk.selected
  end

  def test_pieces_of_a_line_cut_for_length_are_joined
    desk = self.desk
    desk.say(TLRuby::TUI::Scrollback::Line.of("a very long "),
             TLRuby::TUI::Scrollback::Line.new(runs: [["line cut in two", :text]], kind: :more),
             source: "a very long line cut in two")
    desk.draw

    assert_equal "a very long line cut in two",
                 copied(desk.drag(desk.where("a very"), desk.where("two").then { |column, row| [column + 2, row] }))
  end

  def test_a_selection_starting_in_the_middle_of_korean
    desk = self.desk
    desk.say("한글을 골라서 복사합니다")
    desk.draw
    column, row = desk.where("골라서")

    assert_equal "라서 복", copied(desk.drag([column + 3, row], [column + 8, row])), "from the second cell of 라"
    assert_equal [[row, column + 2, column + 9]], desk.selected
  end

  def test_a_double_click_takes_a_word
    desk = self.desk
    desk.say("open lib/tlruby/tui.rb, 다시 확인하세요")
    desk.draw
    column, row = desk.where("tlruby")

    desk.click(column, row)
    desk.now += 0.2
    assert_equal "lib/tlruby/tui.rb", copied(desk.click(column, row)), "from Pi: slashes and dots join a word"
    desk.now += 1
    korean = desk.where("확인하세요").then { |x, y| [x + 4, y] }
    desk.click(*korean)
    desk.now += 0.2
    assert_equal "확인하세요", copied(desk.click(*korean))
  end

  def test_a_third_click_takes_the_line
    desk = self.desk(width: 14, height: 10)
    desk.say("one two three four five", "six")
    desk.draw
    where = desk.where("two")
    2.times do
      desk.click(*where)
      desk.now += 0.1
    end

    assert_equal "one two three four five", copied(desk.click(*where))
    desk.now += 0.1
    refute_equal :copy, desk.click(*where)&.kind, "a fourth starts over"
  end

  def test_slow_clicks_and_clicks_on_a_space_select_nothing
    desk = self.desk
    desk.say("one two")
    desk.draw
    where = desk.where("two")
    desk.click(*where)
    desk.now += 0.6
    refute_equal :copy, desk.click(*where)&.kind

    space = [where.first - 1, where.last]
    desk.now += 1
    desk.click(*space)
    desk.now += 0.1
    refute_equal :copy, desk.click(*space)&.kind
  end

  def test_dragging_after_a_double_click_takes_whole_words
    desk = self.desk
    desk.say("one two three")
    desk.draw
    column, row = desk.where("two")
    desk.click(column, row)
    desk.now += 0.1
    desk.send_mouse(:down, column, row)
    desk.send_mouse(:drag, column + 5, row)

    assert_equal "two three", copied(desk.send_mouse(:up, column + 5, row))
  end

  def test_dragging_to_the_edge_scrolls_while_selecting
    desk = self.desk(height: 6)
    30.times { |number| desk.notes("line #{number}") }
    desk.draw
    start = desk.where("line 28")
    desk.send_mouse(:down, start.first, start.last)
    desk.send_mouse(:drag, 1, 0)

    assert_in_delta desk.now + 0.05, desk.mouse.due, 0.001
    4.times do
      desk.now += 0.05
      assert desk.mouse.settle(desk.now)
      desk.draw
    end
    result = desk.send_mouse(:up, 1, 0)
    assert_equal (20..27).map { |number| "line #{number}" }.join("\n") + "\nl", copied(result)
    assert_nil desk.mouse.due
    refute_predicate desk.view, :following?, "the view stays where it was dragged to"
  end

  def test_scrolling_by_dragging_stops_at_the_end_and_goes_on_downwards
    desk = self.desk(height: 6)
    30.times { |number| desk.notes("line #{number}") }
    desk.view.top
    desk.draw
    desk.send_mouse(:down, 1, 0)
    desk.send_mouse(:drag, 1, 9)

    steps = 0
    while desk.mouse.due && steps < 100
      desk.now = desk.mouse.due
      desk.mouse.settle(desk.now)
      desk.draw
      steps += 1
    end
    assert_operator steps, :<=, 26
    assert_equal "line 29", desk.screen.last.strip
    assert copied(desk.send_mouse(:up, 1, 9)).end_with?("line 28\nline 29")
    assert_predicate desk.view, :following?, "at the end again, so new answers are followed"
  end

  def test_a_new_answer_while_selecting_leaves_the_selection
    desk = self.desk(height: 6)
    10.times { |number| desk.notes("line #{number}") }
    desk.draw
    column, row = desk.where("line 8")
    desk.send_mouse(:down, column, row)
    desk.send_mouse(:drag, column + 3, row)
    before = desk.draw.screen
    marks = desk.selected
    desk.say("a new answer", "of two lines")

    assert_equal before, desk.draw.screen, "the view holds while the button is down"
    assert_equal marks, desk.selected
    assert_equal "line", copied(desk.send_mouse(:up, column + 3, row))
    assert_predicate desk.view, :unseen?
    refute_predicate desk.view, :following?
  end

  def test_a_click_at_the_end_keeps_following_new_answers
    desk = self.desk(height: 6)
    10.times { |number| desk.notes("line #{number}") }
    desk.draw
    desk.click(*desk.where("line 8"))

    assert_predicate desk.view, :following?
  end

  # A running tool above grows, so every line under it moves down.
  def test_a_selection_stays_on_its_text_when_an_earlier_block_grows_and_the_width_changes
    desk = self.desk(height: 10)
    tool = desk.say("$ make", kind: :tool, open: true)
    desk.say("alpha beta gamma delta")
    desk.draw
    column, row = desk.where("beta")
    assert_equal "beta gamma", copied(desk.drag([column, row], [column + 9, row]))

    desk.view.update(tool, ["", "$ make", "out 1", "out 2"])
    desk.draw
    assert_equal "beta gamma", desk.mouse.selection.text
    assert_equal desk.where("beta").last, desk.selected.first.first

    desk.view.resize(9, 10)
    desk.draw
    assert_equal "beta gamma", desk.mouse.selection.text
    assert_operator desk.selected.size, :>, 1, "now across two rows"
  end

  # The pointer works on the rows last drawn, and a running tool may have
  # fewer lines by then.
  def test_output_that_got_shorter_since_the_last_frame_is_no_trouble
    [2, 3].each do |clicks|
      desk = self.desk(height: 6)
      tool = desk.say(*Array.new(12) { |number| "out #{number}" }, kind: :tool, open: true)
      desk.draw
      column, row = desk.where("out 11")
      desk.view.update(tool, ["", "out 0"])

      (clicks - 1).times { desk.send_mouse(:down, column, row) && desk.send_mouse(:up, column, row) }
      desk.send_mouse(:down, column, row)
      desk.send_mouse(:drag, column + 2, 5)
      desk.now += 1
      desk.mouse.settle(desk.now)
      desk.send_mouse(:up, column + 2, 5)
      desk.draw
      assert_equal "out 0", desk.screen.last.strip
    end
  end

  def test_clearing_the_selection
    desk = self.desk
    desk.say("alpha beta")
    desk.draw
    desk.drag(desk.where("alpha"), desk.where("beta"))

    refute_empty desk.frame.marks
    assert desk.mouse.selection.clear, "there was one to clear"
    assert_empty desk.draw.frame.marks
    assert_nil desk.mouse.selection.text
    refute desk.mouse.selection.clear, "Esc is for something else now"
  end

  def test_switched_off_there_are_no_buttons_and_no_selection
    desk = Desk.new(enabled: false)
    desk.say("alpha beta")
    desk.draw

    assert_empty desk.frame.buttons
    assert_nil desk.drag(desk.where("alpha"), desk.where("beta"))
    assert_empty desk.frame.marks
    desk.view.top
    assert_nil desk.send_mouse(:scroll_up, 1, 1, button: nil)
    refute desk.mouse.settle(desk.now)
  end

  # Terminals keep Shift+drag for their own selection; one that passes it on
  # gets nothing selected twice.
  def test_a_shifted_drag_is_left_to_the_terminal
    desk = self.desk
    desk.say("alpha beta")
    desk.draw
    assert_nil desk.send_mouse(:down, 1, 1, modifiers: [:shift])
    assert_nil desk.send_mouse(:drag, 8, 1, modifiers: [:shift])
    assert_empty desk.draw.frame.marks
  end

  def test_a_frame_while_selecting_takes_at_most_8_ms
    script = File.join(__dir__, "..", "support", "mouse_cost.rb")
    output, status = Open3.capture2(RbConfig.ruby, *$LOAD_PATH.flat_map { |folder| ["-I", folder] }, script)

    assert_predicate status, :success?
    puts output
    best = output.scan(/frame while selecting, round .*?p95 ([\d.]+) ms/).map { |found| found.first.to_f }.min
    assert_operator best, :<=, 8.0, output
  end
end

class MouseWheelTest < Minitest::Test
  include DeskHelpers

  def turns(wheel, times, way = 1) = times.map { |ms| wheel.turn(way, ms / 1000.0) }

  # From Pi: uses fixed line counts regardless of timing.
  def test_a_set_number_of_lines_does_not_speed_up
    assert_equal [3, 3, 3, 3], turns(TLRuby::TUI::Wheel.new(3), [0, 10, 20, 1000])
    assert_equal [1], turns(TLRuby::TUI::Wheel.new(0), [0])
  end

  # From Pi.
  def test_a_terminal_that_speeds_up_itself_gets_one_line_an_event
    assert_equal [1, 1, 1, 1], turns(TLRuby::TUI::Wheel.new(:auto, accelerate: false), [0, 10, 20, 30])
    refute TLRuby::TUI::Wheel.accelerated_by_terminal?(env: {}, platform: "x86_64-linux")
    assert TLRuby::TUI::Wheel.accelerated_by_terminal?(env: {}, platform: "arm64-darwin25")
    refute TLRuby::TUI::Wheel.accelerated_by_terminal?(env: { "SSH_TTY" => "/dev/pts/1" }, platform: "arm64-darwin25")
  end

  # From Pi.
  def test_a_faster_wheel_moves_more_lines
    wheel = TLRuby::TUI::Wheel.new(accelerate: true)
    assert_equal [1, 1, 1, 1], turns(wheel, [0, 150, 300, 450])
    assert_equal [1, 2, 2, 2], turns(wheel, [1000, 1050, 1100, 1150])
    assert_equal [1, 5, 5, 5], turns(wheel, [2000, 2020, 2040, 2060])
    assert_equal [1, 6, 6, 6], turns(wheel, [3000, 3010, 3020, 3030])
  end

  # From Pi: bursts, direction changes, pauses and carried fractions.
  def test_bursts_turns_back_and_pauses_start_over
    assert_equal [1, 1, 1, 1], turns(TLRuby::TUI::Wheel.new(accelerate: true), [0, 3, 6, 9])
    wheel = TLRuby::TUI::Wheel.new(accelerate: true)
    assert_equal [1, 5, 5], turns(wheel, [0, 20, 40])
    assert_equal [1], turns(wheel, [60], -1)
    assert_equal [1, 5], turns(wheel, [500, 520])
    assert_equal [1, 2, 3, 2, 3], turns(TLRuby::TUI::Wheel.new(accelerate: true), [0, 40, 80, 120, 160])
  end

  def test_many_events_move_the_view_once
    desk = self.desk(height: 6)
    100.times { |number| desk.notes("line #{number}") }
    desk.draw
    before = desk.view.revision
    results = 10.times.map { desk.send_mouse(:scroll_up, 1, 1, button: nil) }

    assert_equal [:redraw], results.map(&:kind).uniq
    assert_equal "line 94", desk.draw.screen.first.strip, "nothing moves before the frame"
    assert desk.mouse.settle(desk.now)
    assert_equal "line 64", desk.draw.screen.first.strip
    assert_equal before, desk.view.revision
    desk.send_mouse(:scroll_down, 1, 1, button: nil, modifiers: [:alt])
    desk.mouse.settle(desk.now)
    assert_equal "line 79", desk.draw.screen.first.strip, "from Pi: Alt moves five times as far"
  end

  def test_the_wheel_over_a_list_is_for_the_list
    desk = self.desk
    desk.list = (10..14)
    desk.draw
    result = desk.send_mouse(:scroll_down, 2, 11, button: nil)

    assert_equal [:list_scroll, 1], [result.kind, result.value]
    refute desk.mouse.settle(desk.now)
  end
end

class MouseElsewhereTest < Minitest::Test
  include DeskHelpers

  def test_clicks_in_the_input_box_and_a_list_say_where
    desk = self.desk
    desk.input = (10..12)
    desk.list = (14..18)
    desk.draw

    result = desk.click(7, 11)
    assert_nil result, "the release says nothing more"
    result = desk.send_mouse(:down, 7, 11)
    assert_equal [:input_click, [7, 1]], [result.kind, result.value]
    result = desk.send_mouse(:down, 3, 16)
    assert_equal [:list_click, 2], [result.kind, result.value]
  end

  def test_a_click_on_the_new_content_line_goes_to_the_end
    desk = self.desk(height: 6)
    desk.indicator = [5, (10..29)]
    20.times { |number| desk.notes("line #{number}") }
    desk.view.top
    desk.notes("new")
    desk.draw

    desk.send_mouse(:down, 12, 5)
    assert_equal :redraw, desk.send_mouse(:up, 12, 5).kind
    assert_predicate desk.view, :following?
  end
end

# The pointer in a real terminal.
class MouseTerminalTest < Minitest::Test
  include TUISession

  # Button and drag reports on and off, as ratatui-rb writes them.
  ASKED = "\e[?1002h"
  GIVEN_BACK = "\e[?1002l"

  def given_back?(output) = output.rindex(GIVEN_BACK).to_i > output.rindex(ASKED).to_i

  # ledger: REQ-MOUSE-2 "종료와 일시 정지 뒤 터미널의 마우스가 원래대로 돌아옴"
  def test_leaving_and_suspending_give_the_pointer_back
    with_screen(shell: PTYScreen::JOB_SHELL) do |screen, _server|
      ready(screen)
      screen.wait_until("the pointer was never asked for") { screen.output.include?(ASKED) }
      screen.key(:ctrl_z)
      screen.wait_for("STOPPED", "tlruby never stopped")

      assert given_back?(screen.output), "suspending kept the pointer"
      screen.type("\r")
      screen.wait_until("fg did not ask for the pointer again") do
        screen.output.split("STOPPED").last.include?(ASKED)
      end
      screen.key(:ctrl_d)

      assert_equal 0, left(screen)
      assert given_back?(screen.output), "leaving kept the pointer"
    end
  end

  # ledger: REQ-MOUSE-2 "마우스를 지원하지 않는 터미널에서도 그대로 동작"
  def test_a_terminal_without_mouse_reports_works_as_before
    with_screen(says("the reply"), env: NO_CLIPBOARD, terminal: :plain) do |screen, server|
      ready(screen)
      ask(screen, "hello")
      answered(screen, "the reply")
      screen.type("\x18")
      screen.wait_for("No clipboard program was found", "the last answer was not copied by its key")
      screen.type("still typing")
      input_shows(screen, "still typing")

      assert_equal 1, server.requests.size
    end
  end
end
