# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"

# The conversation as App wires it: scrolling, search, the mouse and copying,
# driven by keys, mouse events and a clock on a test terminal.
class ConversationWiringTest < Minitest::Test
  # A clipboard that keeps what it is given.
  class Clipboard
    Written = Data.define(:sequence, :note, :failure)

    attr_reader :texts, :threads
    attr_accessor :failure

    def initialize
      @texts = []
      @threads = []
    end

    def write(text, signal: nil)
      @threads << Thread.current
      @texts << text
      Written.new(sequence: nil, note: nil, failure: (@failure unless signal&.aborted?))
    end
  end

  # ClockedApp with a clipboard of its own, and with or without the mouse.
  class Screened < ClockedApp
    attr_reader :clipboard

    def initialize(mouse: true, rows: 24)
      super(TRUECOLOR, strength: "off", rows: rows)
      @clipboard = Clipboard.new
      @app = TLRuby::TUI::App.new(cwd: "/tmp/project", model: MODEL, thinking: "high", motion: @motion,
                                  clock: -> { @time }, mouse: mouse, clipboard: @clipboard)
      draw
    end

    # The texts copied, once +count+ of them reached the clipboard and the app
    # has heard how each went: it copies in a thread of its own.
    def copies(count)
      200.times do
        break if @clipboard.texts.size >= count

        sleep 0.01
      end
      @clipboard.threads.each(&:join)
      advance(0.05)
      @clipboard.texts
    end

    def key(name, *modifiers)
      @app.handle({ type: :key, key: name, modifiers: modifiers, kind: :press })
      settle
    end

    def type(text) = text.each_grapheme_cluster { |cluster| key(cluster) }

    def mouse(action, column, row, button: :left)
      @app.handle({ type: :mouse, action: action, button: button, column: column, row: row, modifiers: [] })
      advance(0.05)
    end

    def click(column, row)
      mouse(:down, column, row)
      mouse(:up, column, row)
    end

    def reversed?(column, row) = @terminal.cell(column, row).style.has_modifier?(:reversed)

    # The screen without the second cells of wide characters.
    def text = lines.join("\n").delete(" ")

    def shows?(words) = text.include?(words.delete(" "))

    # Where the button that says +label+ is, on the first row with +words+.
    def button_beside(words, label = "copy")
      row = row_of(words) or raise Minitest::Assertion, "#{words.inspect} is not shown:\n#{lines.join("\n")}"
      column = lines.fetch(row).rindex(label) or raise Minitest::Assertion, "no #{label} on row #{row}"
      [column, row]
    end

    def said(text)
      message = TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new(text)])
      @app.receive(TLRuby::Agent::Event.new(type: "message_start", message: message))
      settle
    end

    def answered(text)
      start_answer
      answer(text)
      finish_answer(text)
      settle
    end
  end

  def long_conversation(screen = Screened.new, count = 100)
    count.times { |number| screen.app.notice(format("entry %03d", number)) }
    screen.settle
    screen
  end

  def below = " New · Ctrl+End"

  def conversation(screen) = screen.app.instance_variable_get(:@conversation)

  # What the screen takes out of any text is what printed text takes out, with
  # a tab as three spaces: nothing of a terminal's own language is drawn.
  def test_text_on_the_screen_loses_what_printed_text_loses
    assert_equal "ared   bc\nd[e", TLRuby::TUI.clean("a\e[31mred\e[0m\tb\u0007\u0085c\r\nd\e]0;title\a[e")
    given = (0..0xFFFF).reject { |code| code.between?(0xD800, 0xDFFF) }.map { |code| "a#{code.chr(Encoding::UTF_8)}b" }
    given.push("a\e]8;;x\e\\b", "bad \xff byte", "plain".b, "한글\t🙂")
    differing = given.reject do |text|
      TLRuby::TUI.safe(text) == TLRuby::Modes::Print.clean(TLRuby::CLI.text(text)).gsub("\t", "   ")
    end

    assert_empty differing
  end

  # A sequence goes as a whole from the row, which stays short, and leaves a
  # mark. What it held may be all that a command does: the opened call shows
  # every character, and none of it is obeyed.
  def test_a_tool_title_marks_what_it_leaves_out_and_the_opened_call_shows_all
    screen = Screened.new
    screen.start_tool("c1", "bash", { "command" => "true \e]0;x; rm x\a \e[1mz\u009b\r" })
    screen.end_tool
    screen.settle

    assert screen.shows?("$ true <U+001B…> <U+001B…>z<U+009B><U+000D>"), screen.text
    refute screen.shows?("rm x"), screen.text
    screen.key("o", :ctrl)
    screen.settle

    assert screen.shows?("$ true <U+001B>]0;x; rm x<U+0007> <U+001B>[1mz<U+009B><U+000D>"), screen.text
  end

  def test_the_opened_call_of_several_lines_numbers_them_too
    screen = Screened.new
    screen.start_tool("c1", "bash", { "command" => "printf '\e[2J'\r\necho done" })
    screen.end_tool
    screen.settle
    screen.key("o", :ctrl)
    screen.settle

    assert screen.shows?("$ printf '<U+001B…>' …"), screen.text
    assert screen.shows?("$ printf '<U+001B>[2J'"), screen.text
    assert screen.shows?("echo done"), screen.text
    refute screen.shows?("<U+000D>"), screen.text
  end

  def test_page_up_and_down_and_both_ends_show_their_place
    screen = long_conversation
    assert screen.shows?("entry 099")

    screen.key(:page_up)
    refute screen.shows?("entry 099")
    screen.key(:page_down)
    assert screen.shows?("entry 099")
    screen.key(:home, :ctrl)
    assert screen.shows?("entry 000")
    screen.key(:end, :ctrl)
    assert screen.shows?("entry 099")
  end

  def ground(role) = TLRuby::TUI::Theme.current.fetch(role).bg.to_s

  def test_an_answer_arriving_while_looking_up_leaves_the_view_and_says_so
    screen = long_conversation
    screen.key(:page_up)
    before = screen.lines.first(15)

    screen.answered("fresh words")

    assert_equal before, screen.lines.first(15), "view moved when new lines arrived"
    assert screen.shows?(below)
    refute screen.shows?("fresh words")
    screen.key(:end, :ctrl)
    assert screen.shows?("fresh words")
    refute screen.shows?(below)
  end

  def test_a_click_on_the_note_of_new_messages_goes_to_the_end
    screen = long_conversation
    screen.key(:page_up)
    screen.answered("fresh words")
    row = screen.row_of(" New ·")

    screen.click(screen.lines.fetch(row).index("New"), row)

    assert screen.shows?("fresh words")
  end

  def test_a_change_of_width_keeps_the_place_being_read
    screen = long_conversation
    screen.key(:page_up)
    top = screen.lines.map(&:strip).find { |line| line.start_with?("entry") }
    narrow = Ratatui::Terminal.test(40, 24)
    screen.app.draw(narrow)

    assert_includes narrow.lines.map(&:strip).first(3), top
  end

  def test_searches_korean_words_from_the_top_row_and_counts_them
    screen = Screened.new
    screen.app.notice("첫 번째 검색어 줄")
    long_conversation(screen)
    screen.app.notice("두 번째 검색어 줄")
    screen.settle

    screen.key("f", :ctrl, :shift)
    screen.type("검색어")

    assert screen.shows?("Find: 검색어")
    assert screen.shows?("2/2"), screen.lines.join("\n")
    screen.key(:enter)
    assert screen.shows?("1/2")
    assert screen.shows?("첫 번째 검색어 줄")
    screen.key(:enter, :shift)
    assert screen.shows?("2/2")
    screen.key(:esc)
    refute screen.shows?("Find:")
  end

  def test_a_search_goes_to_a_match_that_is_out_of_view
    screen = long_conversation
    refute screen.shows?("entry 003")

    screen.key("f", :ctrl, :shift)
    screen.type("entry 003")

    rows = screen.lines.count { |line| line.include?("entry 003") }
    assert_equal 2, rows, "the query and the match it went to:\n#{screen.lines.join("\n")}"
  end

  def test_an_empty_search_shows_no_count_and_one_without_a_match_says_so
    screen = long_conversation
    screen.key("f", :ctrl, :shift)
    assert screen.shows?("Find: ▏")
    refute screen.shows?("/")

    screen.type("nowhere")

    assert screen.shows?("No matches")
    screen.key(:backspace)
    assert screen.shows?("Find: nowher")
  end

  def test_the_match_is_marked_and_what_is_typed_stays_out_of_the_input_box
    screen = long_conversation
    screen.key("f", :ctrl, :shift)
    screen.type("099")

    row = screen.row_of("entry 099")
    column = screen.lines.fetch(row).index("099")
    assert_equal [ground(:current)], 3.times.map { |offset| screen.cell(column + offset, row)[2] }.uniq, "the match is not marked"
    refute_equal ground(:current), screen.cell(column - 2, row)[2]
    assert_equal 2, screen.lines.count { |line| line.include?("099") }, "the query went somewhere else too"
    screen.key(:esc)
    refute_equal ground(:current), screen.cell(column, row)[2]
  end

  def test_the_button_of_an_answer_copies_it_as_written_and_says_copied
    screen = Screened.new
    screen.answered("# Title\n\n- one `two` 한글 🙂\n")

    screen.click(*screen.button_beside("Title"))

    assert_equal ["# Title\n\n- one `two` 한글 🙂"], screen.copies(1)
    assert screen.shows?("copied")
    screen.advance(2.0)
    refute screen.shows?("copied")
  end

  def test_an_answer_still_arriving_has_no_button
    screen = Screened.new
    screen.start_answer
    screen.answer("half of it")
    screen.settle

    refute screen.shows?("copy")
    screen.finish_answer("half of it")
    screen.settle
    assert screen.shows?("copy")
  end

  def test_the_buttons_of_a_message_and_a_tool_copy_their_text_also_once_compressed
    screen = Screened.new
    screen.said("my question")
    screen.start_tool("c1", "bash", { "command" => "ls" })
    screen.end_tool("c1", said: "a.rb\nb.rb")
    long_conversation(screen, 300)
    screen.key(:home, :ctrl)

    screen.click(*screen.button_beside("my question"))
    screen.copies(1)
    screen.click(*screen.button_beside("$ ls"))

    assert_equal ["my question", "a.rb\nb.rb"], screen.copies(2)
  end

  def test_a_copy_that_fails_says_why
    screen = Screened.new
    screen.clipboard.failure = "Clipboard unavailable: no program"
    screen.answered("words")

    screen.click(*screen.button_beside("words"))
    screen.copies(1)

    assert screen.shows?("Clipboard unavailable: no program")
    assert screen.shows?("copy failed")
  end

  def test_dragging_over_two_lines_copies_them_and_escape_clears_the_selection
    screen = Screened.new
    screen.answered("alpha beta\ngamma delta")
    first = screen.row_of("alpha beta")

    screen.mouse(:down, screen.lines.fetch(first).index("beta"), first)
    screen.mouse(:drag, screen.lines.fetch(first + 1).index("gamma") + 4, first + 1)
    screen.mouse(:up, screen.lines.fetch(first + 1).index("gamma") + 4, first + 1)

    assert_equal ["beta\ngamma"], screen.copies(1)
    column = screen.lines.fetch(first).index("beta")
    assert_equal ground(:marked), screen.cell(column, first)[2], "the selection is not shown"
    refute screen.reversed?(column - 2, first)
    screen.key(:esc)
    refute_equal ground(:marked), screen.cell(column, first)[2]
  end

  def test_the_wheel_scrolls_the_conversation
    screen = long_conversation

    3.times { screen.mouse(:scroll_up, 1, 1, button: nil) }

    refute screen.shows?("entry 099")
  end

  def test_without_the_mouse_there_are_no_buttons_and_ctrl_x_copies_the_last_answer
    screen = Screened.new(mouse: false)
    screen.answered("**kept** as written")

    refute screen.shows?("copy")
    screen.mouse(:scroll_up, 1, 1, button: nil)
    screen.key("x", :ctrl)

    assert_equal ["**kept** as written"], screen.copies(1)
  end

  def test_ctrl_x_with_no_answer_says_so
    screen = Screened.new

    screen.key("x", :ctrl)

    assert_empty screen.clipboard.texts
    assert screen.shows?("Nothing to copy yet.")
  end

  def test_a_pasted_search_goes_into_the_search_box
    screen = long_conversation
    screen.key("f", :ctrl, :shift)

    screen.app.handle({ type: :paste, text: "entry 001" })
    screen.settle

    assert screen.shows?("Find: entry 001")
    assert screen.shows?("1/1")
  end

  def test_an_idle_screen_scrolled_up_or_searched_draws_nothing_more
    screen = long_conversation
    screen.key(:page_up)
    screen.key("f", :ctrl, :shift)
    screen.type("entry")
    screen.settle

    assert_nil screen.app.due
  end

  def test_escape_closes_the_search_before_it_touches_the_draft
    screen = long_conversation
    screen.type("draft")
    screen.key("f", :ctrl, :shift)
    screen.type("entry")

    screen.key(:esc)

    refute screen.shows?("Find:")
    refute screen.shows?("again to clear"), "the press that closed the search counted as the first of two"
    assert screen.shows?("draft")
    screen.key(:esc)
    assert screen.shows?("again to clear")
  end

  def test_ctrl_c_closes_the_search_and_is_not_the_first_of_two_that_quit
    screen = long_conversation
    screen.type("draft")
    screen.key("f", :ctrl, :shift)

    screen.key("c", :ctrl)

    refute screen.shows?("Find:")
    assert screen.shows?("draft")
    refute screen.shows?("again to exit")
  end

  def test_escape_clears_a_selection_before_the_run_is_stopped
    screen = Screened.new
    screen.answered("alpha beta")
    row = screen.row_of("alpha beta")
    column = screen.lines.fetch(row).index("alpha")
    screen.mouse(:down, column, row)
    screen.mouse(:drag, column + 4, row)
    screen.mouse(:up, column + 4, row)
    screen.type("draft")

    screen.key(:esc)

    refute_equal ground(:current), screen.cell(column, row)[2]
    refute screen.shows?("again to clear")
  end

  def test_what_a_replacing_part_is_given
    screen = Screened.new
    screen.said("my question")
    screen.answered("first line\nsecond line")
    long_conversation(screen, 300)
    screen.app.receive(TLRuby::Agent::Event.new(type: "tool_execution_start", tool_call_id: "c9",
                                                tool_name: "read", args: { "path" => "a.rb" }))
    screen.settle

    given = conversation(screen).given(80, 10)

    assert_equal %i[width height entries rows top_line unseen], given.keys
    assert_equal [:user, "my question"], given[:entries][1]
    assert_equal [:assistant, "first line\nsecond line"], given[:entries][2]
    assert_equal :tool, given[:entries].last.first
    assert given[:entries].last.last.include?("read a.rb")
    assert_equal 10, given[:rows].size
    assert_operator given[:top_line], :>, 300
    refute given[:unseen]
    assert_equal given[:entries], conversation(screen).given(80, 10)[:entries]
  end

  def test_what_a_replacing_part_is_given_while_looking_up
    screen = long_conversation
    at_the_end = conversation(screen).given(80, 10)[:top_line]
    # Back to the size of the screen, by which a page is counted.
    screen.draw
    screen.key(:page_up)
    screen.answered("fresh words")

    given = conversation(screen).given(80, 10)

    assert given[:unseen]
    assert_equal [:assistant, "fresh words"], given[:entries].last
    assert_operator given[:top_line], :<, at_the_end
  end

  def test_a_line_cut_for_being_long_is_given_and_copied_as_one
    screen = Screened.new
    source = ("word " * 500).strip
    screen.answered(source)

    assert_equal [:assistant, source], conversation(screen).given(80, 24)[:entries].last
  end

  def test_a_tool_that_runs_keeps_its_mark_moving_and_the_answer_after_it_is_shown
    screen = ClockedApp.new
    screen.start_tool
    screen.draw
    seen = Array.new(8) do
      screen.advance(0.15)
      screen.cells_of("◆")
    end

    assert_operator seen.uniq.size, :>, 1, "the mark stands still"
    screen.end_tool
    screen.finish_answer("after")
    screen.settle
    assert screen.row_of("◆ ran")
    assert screen.row_of("after")
  end
end
