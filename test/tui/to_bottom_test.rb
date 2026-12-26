# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"

# The mark that leads back to the newest line, and the scrolling it goes with,
# as App wires them: keys, mouse events and a clock on a test terminal.
class ToBottomTest < Minitest::Test
  BOTTOM = " ↓ Bottom · Ctrl+End "
  NEWS = " ↓ New messages · Ctrl+End "

  # A clipboard that keeps what it is given.
  class Clipboard
    attr_reader :texts, :threads

    def initialize
      @texts = []
      @threads = []
    end

    def write(text, signal: nil)
      @threads << Thread.current
      @texts << text
      TLRuby::Clipboard::Written.new(sequence: nil, note: nil, failure: nil) unless signal&.aborted?
    end
  end

  # ClockedApp that presses keys and moves the mouse.
  class Screen < ClockedApp
    attr_reader :clipboard, :cols

    def initialize(cols: 80, rows: 24, **app)
      clipboard = Clipboard.new
      super(TRUECOLOR, strength: "off", cols: cols, rows: rows, clipboard: clipboard, **app)
      @clipboard = clipboard
      @cols = cols
      draw
    end

    def key(name, *modifiers)
      app.handle({ type: :key, key: name, modifiers: modifiers, kind: :press })
      settle
    end

    def type(text) = text.each_grapheme_cluster { |cluster| key(cluster) }

    def mouse(action, column, row, button: :left)
      app.handle({ type: :mouse, action: action, button: button, column: column, row: row, modifiers: [] })
      advance(0.05)
    end

    def click(column, row)
      mouse(:down, column, row)
      mouse(:up, column, row)
    end

    def wheel(way, times = 1)
      times.times do
        mouse(way == :up ? :scroll_up : :scroll_down, 0, 0, button: :none)
        settle
      end
    end

    def shows?(words) = lines.any? { |line| line.include?(words) }

    def mark_row = lines.index { |line| line.include?("↓") }

    # The texts copied, once one reached the clipboard: the app copies in a
    # thread of its own.
    def copies
      200.times do
        break unless clipboard.texts.empty?

        sleep 0.01
      end
      clipboard.threads.each(&:join)
      clipboard.texts
    end

    # The entries of the conversation on the screen, by number.
    def entries = lines.filter_map { |line| line[/entry (\d+)/, 1]&.to_i }

    def said(count, tail = "")
      count.times { |number| app.notice(format("entry %03d%s", number, tail)) }
      settle
    end

    def news(text = "fresh words")
      app.notice(text)
      settle
    end
  end

  def talk(count = 100, tail: "", **options)
    screen = Screen.new(**options)
    screen.said(count, tail)
    screen
  end

  def test_scrolled_up_with_nothing_new_a_mark_leads_to_the_bottom
    screen = talk
    refute screen.shows?("↓"), "a mark at the newest line"

    screen.key(:page_up)

    row = screen.mark_row or flunk("no mark:\n#{screen.lines.join("\n")}")
    assert_equal 29, screen.lines.fetch(row).index(BOTTOM), screen.lines.fetch(row)
    assert_empty screen.lines.drop(row + 1).grep(/entry/), "the mark is not on the last row of the conversation"
    screen.key(:end, :ctrl)
    assert_nil screen.mark_row
    screen.news
    assert screen.shows?("fresh words"), "the view does not follow again"
  end

  def test_new_messages_change_what_the_mark_says
    screen = talk
    screen.key(:page_up)

    screen.news

    assert screen.shows?(NEWS)
    refute screen.shows?("Bottom")
    screen.key(:end, :ctrl)
    screen.key(:page_up)
    assert screen.shows?(BOTTOM), "what was seen is still called new"
  end

  def test_a_click_on_either_form_of_the_mark_goes_to_the_bottom_and_follows
    [BOTTOM, NEWS].each do |said|
      screen = talk
      screen.key(:page_up)
      screen.news("first news") if said == NEWS
      row = screen.mark_row

      screen.click(screen.lines.fetch(row).index(said) + 1, row)

      assert_nil screen.mark_row, said
      screen.news
      assert screen.shows?("fresh words"), "#{said} does not follow again"
    end
  end

  def test_the_wheel_shows_the_mark_and_scrolling_back_down_removes_it
    screen = talk

    screen.wheel(:up, 4)
    assert screen.shows?(BOTTOM)
    screen.wheel(:down, 8)

    assert_nil screen.mark_row
    screen.key(:page_up)
    screen.key(:page_down)
    assert_nil screen.mark_row
    assert_includes screen.entries, 99
  end

  def test_the_mark_of_the_first_row_of_the_whole_conversation_is_there
    screen = talk

    screen.key(:home, :ctrl)

    assert screen.shows?(BOTTOM)
  end

  def test_the_mark_names_the_key_that_is_bound
    { { "tui.altScreen.bottom" => "alt+j" } => " ↓ Bottom · Alt+J ",
      { "tui.altScreen.bottom" => [] } => " ↓ Bottom " }.each do |user, said|
      screen = talk(keys: TLRuby::TUI::Keybindings.new(user, env: {}))
      screen.key(:page_up)

      assert screen.shows?(said), screen.lines.join("\n")
      refute screen.shows?("Ctrl+End")
      refute screen.shows?("#{said.rstrip} ·")
    end
    windows = talk(keys: TLRuby::TUI::Keybindings.new(env: {}, platform: :windows))
    windows.key(:page_up)
    assert windows.shows?(BOTTOM)
  end

  def test_a_narrow_screen_gets_a_shorter_mark_and_a_tiny_one_none
    { 30 => [BOTTOM, NEWS], 20 => [" ↓ Bottom ", " ↓ New messages "], 8 => [" ↓ ", " ↓ "] }.each do |cols, said|
      screen = talk(cols: cols)
      screen.key(:page_up)
      assert screen.shows?(said.first), "#{cols}: #{screen.lines.join("\n")}"
      refute screen.shows?("Ctrl+End") if cols < 21

      screen.news

      assert screen.shows?(said.last), "#{cols}: #{screen.lines.join("\n")}"
      refute screen.shows?("Ctrl+End") if cols < 27
    end
    view = TLRuby::TUI::Conversation.new(TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}, strength: "off")),
                                         keys: TLRuby::TUI::Keybindings.new)
    40.times { |number| view.transcript.said(:notice, "n#{number}") }
    view.rows(2, 5)
    view.key(["tui.altScreen.pageUp"], nil)
    refute_includes view.rows(2, 5).flatten.join, "↓"
  end

  def test_without_the_mouse_the_mark_stays_as_a_hint_with_the_key
    screen = talk(mouse: false)
    screen.key(:page_up)
    assert screen.shows?(BOTTOM)

    narrow = talk(mouse: false, cols: 20)
    narrow.key(:page_up)
    assert narrow.shows?(" ↓ Ctrl+End "), narrow.lines.join("\n")
  end

  def test_the_copy_button_is_never_covered
    screen = Screen.new(cols: 30)
    30.times do |number|
      screen.app.receive(user_message("q#{number}"))
    end
    screen.settle
    screen.key(:page_up)
    together = 0

    20.times do
      last = screen.lines.fetch(screen.mark_row)
      together += 1 if last.include?("copy")
      assert_includes last, BOTTOM
      screen.wheel(:up)
      break unless screen.mark_row
    end

    assert_operator together, :>, 0, "the mark and a copy button never shared a row"
    screen.key(:end, :ctrl)
    assert_nil screen.mark_row
  end

  def user_message(text)
    message = TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new(text)])
    TLRuby::Agent::Event.new(type: "message_start", message: message)
  end

  def test_a_drag_across_the_mark_copies_the_text_under_it
    screen = talk(tail: " #{"abcdefghij" * 6}")
    screen.key(:page_up)
    row = screen.mark_row
    number = screen.lines.fetch(row)[/entry (\d+)/, 1].to_i

    screen.mouse(:down, 0, row)
    screen.mouse(:drag, 79, row)
    screen.mouse(:up, 79, row)

    assert_equal [format("entry %03d %s", number, "abcdefghij" * 6)], screen.copies.map(&:strip)
    refute_nil screen.mark_row, "a drag over the mark went to the bottom"
  end

  def test_a_view_held_at_the_newest_line_by_the_pointer_has_no_mark
    screen = talk

    screen.mouse(:down, 0, 5)

    assert_nil screen.mark_row
  end

  def test_a_conversation_shorter_than_the_screen_has_no_mark
    screen = talk(3)

    screen.key(:page_up)
    screen.wheel(:up)

    assert_nil screen.mark_row
  end

  def test_neither_the_bottom_nor_a_view_scrolled_up_costs_frames_while_idle
    screen = talk
    assert_nil screen.app.due

    screen.key(:page_up)

    assert_nil screen.app.due
  end

  def test_the_page_keys_and_the_wheel_scroll_while_the_model_answers_and_while_a_command_runs
    answering = ->(screen) { screen.start_answer && screen.answer("thinking about it") }
    running = ->(screen) { screen.start_tool }
    [answering, running].each do |work|
      screen = talk
      work.call(screen)
      screen.advance(0.5)

      screen.key(:page_up)
      first = screen.entries.first
      assert_includes screen.lines.join, "↓"
      screen.wheel(:up)
      assert_operator screen.entries.first, :<, first
      screen.wheel(:down, 2)
      screen.key(:page_down)
      screen.key(:page_down)
      assert_nil screen.mark_row
    end
  end

  def test_the_page_keys_scroll_the_conversation_with_text_in_the_box_and_with_ctrl_the_box
    screen = talk
    20.times do |number|
      screen.type("l#{number}")
      screen.key("j", :ctrl)
    end
    bottom = screen.entries
    box = screen.lines.grep(/\bl\d+/)

    screen.key(:page_up)
    assert_operator screen.entries.first, :<, bottom.first
    assert_equal box, screen.lines.grep(/\bl\d+/), "the box moved too"
    up = screen.entries

    screen.key(:page_up, :ctrl)
    assert_equal up, screen.entries, "Ctrl+PageUp moved the conversation"
    refute_equal box, screen.lines.grep(/\bl\d+/), "Ctrl+PageUp left the box"
  end

  def test_the_keys_to_both_ends_reach_the_conversation_behind_a_list_window
    ["/theme", "/todo"].each do |command|
      screen = talk
      screen.type(command)
      screen.key(:enter)
      refute screen.shows?("> #{command}")

      screen.wheel(:up, 4)
      assert screen.shows?(BOTTOM), "#{command}:\n#{screen.lines.join("\n")}"
      screen.key(:end, :ctrl)
      assert_nil screen.mark_row, "#{command}: Ctrl+End"
      screen.key(:home, :ctrl)
      assert_includes screen.entries, 1, "#{command}: Ctrl+Home"
    end
  end

  def test_the_key_to_the_start_shows_the_banner_from_the_newest_line
    screen = Screen.new
    screen.app.greet
    screen.said(100)

    screen.key(:home, :ctrl)

    assert screen.shows?("▀" * 12), screen.lines.join("\n")
    assert screen.shows?(BOTTOM)
    screen.key(:end, :ctrl)
    assert_includes screen.entries, 99
  end

  def test_the_search_box_leaves_the_page_keys_and_the_mark
    screen = talk
    screen.key("f", :ctrl, :shift)

    screen.key(:page_up)

    assert screen.shows?(BOTTOM)
    screen.key(:end, :ctrl)
    assert_nil screen.mark_row
  end

  def test_the_page_keys_and_the_wheel_work_right_after_ctrl_o
    [->(screen) { screen.key(:page_up) }, ->(screen) { screen.wheel(:up) }].each do |scroll|
      screen = Screen.new
      200.times do |number|
        screen.start_tool("t#{number}", "bash", { "command" => "echo #{number}" })
        screen.end_tool("t#{number}", said: (1..30).map { |line| "out #{number}-#{line}" }.join("\n"))
      end
      screen.settle
      screen.app.handle({ type: :key, key: "o", modifiers: [:ctrl], kind: :press })
      screen.draw
      before = screen.lines.first(10)

      scroll.call(screen)

      refute_equal before, screen.lines.first(10), "the view did not move"
      assert screen.shows?(BOTTOM)
      screen.key(:end, :ctrl)
      assert_nil screen.mark_row
    end
  end

  def test_a_window_over_the_conversation_has_no_mark_of_its_own
    screen = Screen.new(rows: 14)

    screen.type("?")

    assert screen.shows?("↓ more"), screen.lines.join("\n")
    screen.key(:page_down)
    refute screen.shows?("Bottom ·")
  end
end
