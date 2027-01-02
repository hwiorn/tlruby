# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/app"
require "tlruby/tui/model_question"
require_relative "../support/clocked_app"
require_relative "../support/images"
require "async"
require "json"
require "shellwords"
require "support/tui_session"
require "tmpdir"

# The question that approves a call. It comes while the user may be typing:
# nothing typed then answers it, and nothing typed is lost.
class ApprovalTest < Minitest::Test
  QUESTION = "Run this command?"
  SETTLED = 0.6

  def setup
    @clocked = ClockedApp.new(cols: 80, rows: 24)
    @cancel = TLRuby::Agent::Cancel.new
    @clocked.app.instance_variable_set(:@cancel, @cancel)
    @clocked.draw
  end

  def teardown
    @cancel.abort!
    @asked&.join
  end

  def ask(command = "touch allowed", draw: true)
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => command })
    @asked = Thread.new { @clocked.app.ask(QUESTION, call) }
    sleep 0.005 until @clocked.app.instance_variable_get(:@question) || !@asked.alive?
    @clocked.draw if draw
  end

  def press(name, *modifiers)
    @clocked.app.handle({ type: :key, key: name, modifiers: modifiers, kind: :press })
    @clocked.draw
  end

  def type(text) = text.each_char { |character| press(character) }

  def settle
    @clocked.advance(SETTLED)
    @clocked.draw
  end

  def screen = @clocked.lines.join("\n")

  # What stands between the two rules of the input box.
  def box
    lines = @clocked.lines.map(&:rstrip)
    rules = lines.each_index.select { |at| lines[at].start_with?("───") }.last(2)
    lines[(rules.first + 1)...rules.last]
  end

  def answer
    assert @asked.join(5), "the question was not answered"
    @asked.value
  end

  def assert_open
    assert_predicate @asked, :alive?, "the question was answered"
    assert_includes screen, QUESTION
  end

  def test_the_window_shows_the_tool_and_its_command_and_starts_at_no
    ask

    assert_includes screen, QUESTION
    assert_includes screen, "bash"
    assert_includes screen, "command: touch allowed"
    assert(@clocked.lines.any? { |line| line.include?("→ No") })
    assert_includes screen, "Decline and continue"
    assert_includes screen, "Allow this call once"
    assert_includes screen, "PgUp/PgDn scroll"
  end

  def test_keys_typed_when_it_appears_answer_nothing_and_stay_in_the_box
    type("may")
    ask
    type("be y")
    press(:enter)
    press("n")

    assert_open
    assert_equal ["maybe yn"], box
  end

  def test_enter_before_the_window_was_drawn_does_nothing
    ask(draw: false)
    @clocked.app.handle({ type: :key, key: :enter, modifiers: [], kind: :press })
    @clocked.draw

    assert_open
  end

  def test_enter_waits_a_short_time_and_then_refuses
    ask
    press(:enter)
    assert_open

    settle
    press(:enter)

    refute_equal true, answer
    refute_includes screen, QUESTION
  end

  def test_yes_is_chosen_with_an_arrow_and_given_with_enter
    ask
    settle
    press(:up)
    press(:enter)

    assert_equal true, answer
  end

  def test_no_letter_answers
    ask
    settle
    type("yn")
    settle

    assert_open
    assert_equal ["yn"], box
  end

  def test_typing_starts_the_short_time_anew
    ask
    settle
    type("x")
    press(:enter)
    press(:esc)

    assert_open
  end

  def test_esc_and_ctrl_c_refuse_the_call_and_the_run_goes_on
    [[:esc], ["c", :ctrl]].each do |key|
      ask
      press(*key)
      assert_open
      settle
      press(*key)

      refute_equal true, answer
      refute_predicate @cancel, :aborted?
    end
  end

  def test_pasted_text_goes_to_the_box_and_answers_nothing
    ask
    settle
    @clocked.app.handle({ type: :paste, text: "y\r" })
    @clocked.draw

    assert_open
    assert_includes box.join, "y"
  end

  def searching? = @clocked.app.send(:popup).instance_variable_get(:@conversation).searching?

  # Yes is chosen and the window is searched, long after it appeared. The block
  # puts text into the search, and the Esc that closes it comes later still.
  def assert_enter_waits_after_the_search_is_closed
    ask
    settle
    press(:up)
    press("f", :ctrl, :shift)
    assert_predicate self, :searching?, "the search of the window did not open"

    yield
    @clocked.draw
    settle
    press(:esc)
    refute_predicate self, :searching?, "Esc did not close the search"
    assert(@clocked.lines.any? { |line| line.include?("→ Yes") }, "Yes is not chosen")

    @clocked.advance(0.1)
    press(:enter)
    assert_nil @asked.join(0.2), "Enter right after Esc accepted the call"
    assert_open

    settle
    press(:enter)

    assert_equal true, answer
  end

  def test_enter_right_after_esc_closes_a_typed_search_does_not_accept
    assert_enter_waits_after_the_search_is_closed { type("bash") }
  end

  def test_enter_right_after_esc_closes_a_pasted_search_does_not_accept
    assert_enter_waits_after_the_search_is_closed do
      @clocked.app.handle({ type: :paste, text: "bash" })
    end
  end

  def open_main_search
    type("d")
    press("f", :ctrl, :shift)
    type("x")
    assert_includes screen, "Find: x▏"
  end

  def assert_search_after_refusal(query)
    settle
    press(:esc)
    result = answer
    @clocked.draw
    conversation = @clocked.app.instance_variable_get(:@conversation)
    assert_equal query, conversation.instance_variable_get(:@query)
    # The trailing cell of a wide symbol may still hold the old frame.
    x = @clocked.lines.first.index("Find: ") or flunk "the search is hidden"
    "Find: #{query}▏".each_grapheme_cluster do |symbol|
      assert_equal symbol, @clocked.cell(x, 0).first
      x += Ratatui::Span.raw(symbol).width
    end
    assert_equal ["d"], box
    result
  end

  def test_an_approval_keeps_typing_and_paste_in_the_open_conversation_search
    open_main_search
    ask
    settle
    press(:up)
    type("가")
    press(:enter)
    assert_open

    @clocked.app.handle({ type: :paste, text: "나e\u0301" })
    press(:backspace)
    refute_equal true, assert_search_after_refusal("x가나")
  end

  def test_popup_search_temporarily_owns_text_over_a_conversation_search
    open_main_search
    ask
    settle
    press(:up)
    press("f", :ctrl, :shift)
    type("ba")
    @clocked.app.handle({ type: :paste, text: "sh" })
    @clocked.draw
    assert_includes screen, "Find: bash▏"

    settle
    press(:esc)
    refute_predicate self, :searching?
    assert_includes screen, "→ Yes"
    press(:enter)
    assert_open
    type("z")
    refute_equal true, assert_search_after_refusal("xz")
  end

  def test_policy_questions_leave_the_search_and_draft_separate
    open_main_search
    [true, false].each do |once_only|
      call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "touch allowed" })
      @asked = Thread.new { @clocked.app.confirm_action(QUESTION, call, once_only) }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until @clocked.app.send(:popup) && @asked.status == "sleep"
        flunk "no question" unless @asked.alive? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

        Thread.pass
      end
      @clocked.draw
      settle
      press(:up)
      assert_includes screen, once_only ? "→ Once" : "→ Always"
      edits = [-> { type("가") }, -> { paste("나\n다") }]
      edits.reverse! unless once_only
      edits.each do |edit|
        settle
        edit.call
        press(:enter)
        assert_open
      end
      expected = once_only ? "x가나 다" : "x가나 다나 다가"
      assert_equal :deny, assert_search_after_refusal(expected)
    end
  end

  def test_backspace_edits_the_draft_under_the_window
    type("ab")
    ask
    press(:backspace)

    assert_equal ["a"], box
  end

  # A list in the place of the input box, as /model opens it.
  def open_list(picker)
    @chosen = []
    @clocked.app.send(:choose, picker) { |value| @chosen << value }
    @clocked.draw
  end

  def fruit(search: true)
    items = %w[apple banana berry].map do |name|
      TLRuby::TUI::Picker::Item.new(value: name, title: name, key: name[0])
    end
    TLRuby::TUI::Picker.new(items, heading: "Fruit", search: search)
  end

  def refuse
    settle
    press(:esc)
    answer
    @clocked.draw
  end

  def test_keys_typed_over_a_list_under_the_window_go_into_its_search
    open_list(fruit)
    ask
    type("bex")
    press(:backspace)

    assert_open
    refuse

    assert_includes screen, "> be"
    refute_includes screen, "> bex"
    refute_includes screen, "apple"
    assert_empty @chosen
    press(:esc)

    assert_equal [""], box
  end

  def test_pasted_text_over_a_list_under_the_window_goes_into_its_search
    open_list(fruit)
    ask
    @clocked.app.handle({ type: :paste, text: "bana" })
    refuse

    assert_includes screen, "> bana"
    assert_empty @chosen
  end

  # A list that only answers to keys has no search: what was typed for the box
  # chooses nothing in it and waits there.
  def test_text_over_a_list_without_a_search_goes_to_the_box_and_chooses_nothing
    open_list(fruit(search: false))
    ask
    type("ab")
    @clocked.app.handle({ type: :paste, text: "a" })
    refuse

    assert_empty @chosen
    press(:esc)

    assert_equal ["aba"], box
  end

  def test_text_over_the_todo_list_runs_none_of_its_commands_and_goes_to_the_box
    open_list(TLRuby::TUI::TodoEditor.new(TLRuby::Todo::Board.new))
    ask
    type("add")
    refuse
    press(:esc)

    assert_equal ["add"], box
  end

  def test_text_over_a_todo_item_being_written_goes_on_in_its_line
    open_list(TLRuby::TUI::TodoEditor.new(TLRuby::Todo::Board.new))
    type("a")
    ask
    type("milk")
    refuse

    assert_includes screen, "milk"
    press(:esc)
    press(:esc)

    assert_equal [""], box
  end

  # What a clipboard holds that has a picture in it.
  class PictureClipboard
    include TestImages

    def read(signal: nil) = TLRuby::Clipboard::Picture.new(png(2, 2), "image/png")
  end

  def test_ctrl_v_over_the_window_attaches_the_picture_to_the_box
    @clocked = ClockedApp.new(cols: 80, rows: 24, clipboard: PictureClipboard.new)
    @clocked.app.instance_variable_set(:@cancel, @cancel)
    @clocked.draw
    Async do |task|
      @clocked.app.instance_variable_set(:@task, task)
      ask
      press("v", :ctrl)
    end
    @clocked.draw

    assert_open
    assert_match(/\A\[image #1[^\]]*\]/, box.first)
  end

  def test_a_long_command_is_there_whole_and_scrolls
    ask("echo #{"x " * 900}THE-END")
    refute_includes screen, "THE-END"

    # The human-readable command still fits its original ten-page budget.
    pages = 10.times.map { press(:page_down); screen }
    assert_includes pages.join("\n"), "THE-END"
    assert_predicate @asked, :alive?, "scrolling answered the question"

    # The second representation escapes each space to six characters.
    20.times { press(:page_down) }
    assert_includes screen, "THE-END\""
    assert_includes screen, "→ No"
    assert_predicate @asked, :alive?, "scrolling answered the question"
    settle
    press(:enter)
    refute_equal true, answer
  end

  def test_what_would_not_be_seen_in_a_command_is_shown
    ask("echo a\e]0;; rm -rf x #\a b\u202Ec\rd")

    assert_includes screen, "<U+001B>]0;; rm -rf x #<U+0007>"
    assert_includes screen, "b<U+202E>c<U+000D>d"
  end

  def test_a_run_that_is_cancelled_refuses_and_takes_the_window_away
    ask
    @cancel.abort!

    refute_equal true, answer
    @clocked.draw
    refute_includes screen, QUESTION
  end

  def ask_model(multiple)
    @asked = Thread.new { @clocked.app.ask_model("Which fruit?", %w[apple banana], multiple) }
    wait_for_the_question
  end

  # A thread that died raises here, and is not waited for without end.
  def wait_for_the_question
    app = @clocked.app
    sleep 0.005 until app.instance_variable_get(:@question) || !@asked.alive?
    @asked.value unless @asked.alive?
    @clocked.draw
  end

  def paste(text)
    @clocked.app.handle({ type: :paste, text: text })
    @clocked.draw
  end

  # What the find box of +conversation+ holds; nil while it is closed.
  def query_of(conversation) = conversation.instance_variable_get(:@query)

  def window_query = query_of(@clocked.app.send(:popup).instance_variable_get(:@conversation))

  def main_query = query_of(@clocked.app.instance_variable_get(:@conversation))

  def assert_model_question_open
    assert_predicate @asked, :alive?, "the question was answered"
    assert_includes screen, "Which fruit?"
  end

  # A draft waits in the input box and the window of the question is searched.
  def search_the_model_question(multiple)
    type("d")
    ask_model(multiple)
    press("f", :ctrl, :shift)
    type("x")

    assert_equal [["d"], "x"], [box_text, window_query]
  end

  # The draft, read from the editor: the window covers the input box.
  def box_text = [@clocked.app.instance_variable_get(:@editor).text]

  def assert_paste_and_typing_go_to_the_search_of_the_question(multiple)
    search_the_model_question(multiple)

    paste("Y")

    assert_equal [["d"], "xY"], [box_text, window_query]
    type("z")
    assert_equal [["d"], "xYz"], [box_text, window_query]
    paste("\r\n")
    assert_equal ["d"], box_text
    assert_model_question_open

    press(:esc)

    assert_nil window_query, "Esc did not close the search"
    assert_equal ["d"], box_text
    assert_model_question_open
  end

  def test_pasted_text_goes_to_the_search_of_a_single_answer_question
    assert_paste_and_typing_go_to_the_search_of_the_question(false)
  end

  def test_pasted_text_goes_to_the_search_of_a_multiple_answer_question
    assert_paste_and_typing_go_to_the_search_of_the_question(true)
  end

  def test_pasted_text_still_goes_to_the_typed_answer_of_a_question
    type("d")
    ask_model(false)
    # Past the last option and the note.
    3.times { press(:down) }
    press(:enter)

    paste("ki")
    type("wi")

    assert_equal ["d"], box_text
    assert_model_question_open
    press(:enter)
    assert_equal "kiwi", answer
  end

  def test_the_typed_answer_after_a_search_keeps_the_marks_and_takes_the_paste
    search_the_model_question(true)
    press(:esc)
    press(" ")
    # Past the last option and the note.
    3.times { press(:down) }
    press(:enter)

    paste("kiwi")

    assert_equal ["d"], box_text
    assert_model_question_open
    press(:enter)
    assert_equal %w[apple kiwi], answer
  end

  def assert_paste_goes_to_the_search_under_the_approval
    type("d")
    press("f", :ctrl, :shift)
    type("x")
    yield
    wait_for_the_question

    paste("Y")

    assert_equal [["d"], "xY"], [box_text, main_query]
    assert_open
  end

  def test_pasted_text_over_a_question_goes_to_the_search_of_the_conversation
    assert_paste_goes_to_the_search_under_the_approval { ask(draw: false) }
  end

  def test_pasted_text_over_a_confirmation_goes_to_the_search_of_the_conversation
    assert_paste_goes_to_the_search_under_the_approval do
      call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "touch allowed" })
      @asked = Thread.new { @clocked.app.confirm_action(QUESTION, call, false) }
    end
  end
end

# The driver the end-to-end tests answer this question with: it reads the whole
# of it, also what does not fit the screen, and presses no key for another one.
class ApprovalDriverTest < Minitest::Test
  include TUISession

  # The terminal of the app as the driver sees it, with every key it was sent.
  class Terminal
    attr_reader :sent, :size

    def initialize(clocked, size)
      @clocked = clocked
      @size = size
      @sent = []
    end

    def lines = @clocked.lines
    def text = lines.join("\n")

    def resize(cols, rows)
      @size = [cols, rows]
      @clocked.resize(cols, rows)
    end

    def type(bytes) = press(bytes, :up)
    def key(name) = press(name, name)

    def wait_until(message)
      raise Minitest::Assertion, "#{message}:\n#{text}" unless yield(self)
    end

    def wait_gone(shown) = wait_until("#{shown.inspect} stayed") { !text.include?(shown) }

    private

    def press(sent, key)
      @sent << sent
      @clocked.advance(1.0)
      @clocked.app.handle({ type: :key, key: key, modifiers: [], kind: :press })
      @clocked.draw
    end
  end

  # More lines than the window has rows on an 80 by 24 screen.
  LONG = (1..30).map { |number| "echo step#{number}" }.join("\n")

  def setup
    @clocked = ClockedApp.new(cols: 80, rows: 24)
    @cancel = TLRuby::Agent::Cancel.new
    @clocked.app.instance_variable_set(:@cancel, @cancel)
    @clocked.draw
    @asked_folder = Dir.mktmpdir("tlruby-driver")
    @screen = Terminal.new(@clocked, [80, 24])
    @asked = []
  end

  def teardown
    @cancel.abort!
    @asked.each(&:join)
    FileUtils.remove_entry(@asked_folder)
  end

  def question(command, program: "/bin/bash", folder: @asked_folder)
    ["Reason: this call can change something that the rules do not clear.",
     "Program: #{JSON.generate(program)}", "Argument: \"-c\"", "Argument: #{JSON.generate(command)}",
     "Executable file: #{File.realpath("/bin/bash")}", "Working folder: #{File.realpath(folder)}",
     "Scope: exactly this call; a longer grant covers no other arguments."].join("\n")
  end

  def confirm(command, arguments: { "command" => command }, **shown)
    call = TLRuby::LLM::ToolCall.new(id: "c#{@asked.size}", name: "bash", arguments: arguments)
    asked = question(command, **shown)
    open = open_windows
    asking = Thread.new { @clocked.app.confirm_action(asked, call, false) }
    @asked << asking
    wait_for_question(asking, open)
    @clocked.draw
  end

  def open_windows = @clocked.app.instance_variable_get(:@popups).size

  # A thread may sleep before its window is up, so the window itself is waited
  # for: the next question is then asked over this one.
  def wait_for_question(asking, open)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until open_windows > open && asking.status == "sleep"
      flunk "the question was never asked" unless asking.alive? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

      Thread.pass
    end
  end

  def assert_nothing_pressed(command)
    assert_raises(Minitest::Assertion) { allow_once(@screen, command) }
    assert_empty @screen.sent, "a key was pressed for a call that was not expected"
    assert_equal [80, 24], @screen.size, "the screen did not get its size back"
    assert_predicate @asked.first, :alive?, "the question was answered"
  end

  def test_a_call_that_differs_only_below_the_window_is_never_approved
    confirm(LONG)

    assert_nothing_pressed(LONG.sub("echo step30", "echo other30"))
  end

  def test_an_argument_beyond_the_window_that_was_not_expected_is_never_approved
    confirm(LONG, arguments: { "command" => LONG, "timeout" => 5 })

    assert_nothing_pressed(LONG)
  end

  def test_a_question_that_names_another_working_folder_is_never_approved
    confirm("true", folder: Dir.tmpdir)

    assert_nothing_pressed("true")
  end

  def test_a_question_that_names_another_program_is_never_approved
    confirm("true", program: "/bin/sh")

    assert_nothing_pressed("true")
  end

  def test_a_window_that_does_not_show_all_of_the_call_does_not_pass_as_it_is
    confirm(LONG)

    assert_raises(Minitest::Assertion) { assert_asks_for(@screen, LONG) }
  end

  def test_a_call_that_does_not_fit_is_read_whole_and_approved_once
    confirm(LONG)

    allow_once(@screen, LONG)

    assert_equal 1, @screen.sent.count(:enter)
    assert_equal [80, 24], @screen.size
    assert @asked.first.join(5), "the question was not answered"
    assert_equal :once, @asked.first.value
  end

  def test_an_arrow_in_the_command_is_not_read_as_the_selected_choice
    ["render → Once", "render → No", "render → This session"].each do |command|
      confirm(command)

      allow_once(@screen, command)

      assert @asked.last.join(5), "#{command}: the question was not answered"
      assert_equal :once, @asked.last.value, command
    end
  end

  # A command whose second row of the call starts with the space it broke at.
  STEERED = ": steer-unjudged-1000-2583651; echo partial-unjudged; echo up > started-unjudged; " \
            "while [ ! -f go-unjudged ] && [ $SECONDS -lt 120 ]; do sleep 0.05; done; echo finished-unjudged"

  # "command: " and FIRST_WORD fill the 72 columns of a row, so the next row
  # starts with the space after them, and +length+ + 4 columns hold "… do".
  FIRST_WORD = "a" * 63
  def edged(length) = "#{FIRST_WORD} #{"b" * length} do echo end"

  def assert_allowed_once(command)
    confirm(command)

    allow_once(@screen, command)

    assert @asked.last.join(5), "the question was not answered"
    assert_equal :once, @asked.last.value
  end

  def test_a_word_that_ends_in_the_last_column_of_a_later_row_is_approved_once
    confirm(STEERED)

    reading_whole(@screen) do
      ["command: : steer-unjudged-1000-2583651; echo partial-unjudged; echo up > ",
       "started-unjudged; while [ ! -f go-unjudged ] && [ $SECONDS -lt 120 ]; do ",
       "sleep 0.05; done; echo finished-unjudged"].each do |row|
        assert_includes @screen.text, "  #{row}"
      end
    end
    allow_once(@screen, STEERED)

    assert @asked.first.join(5), "the question was not answered"
    assert_equal :once, @asked.first.value
  end

  def test_a_word_one_column_short_of_the_edge_of_a_later_row_is_approved_once
    assert_allowed_once(edged(68))
  end

  def test_a_word_at_the_edge_of_a_later_row_is_approved_once
    assert_allowed_once(edged(69))
  end

  def test_a_word_one_column_past_the_edge_of_a_later_row_is_approved_once
    assert_allowed_once(edged(70))
  end

  def test_a_word_too_long_to_follow_the_break_space_is_approved_once
    assert_allowed_once(edged(72))
  end

  def assert_never_allowed(expected, shown, arguments:)
    confirm(arguments, arguments: { "command" => shown })

    assert_raises(Minitest::Assertion, shown.inspect) { allow_once(@screen, expected) }
    assert_empty @screen.sent, "a key was pressed for #{shown.inspect}"
    assert_predicate @asked.last, :alive?, "the question was answered for #{shown.inspect}"
  end

  # Commands that differ from edged(69) where its rows break. A second space
  # before the b's is not here: both the reason and the call drop it at a break,
  # so the window draws the same cells as for the expected command.
  def altered(expected)
    [expected.sub(" do ", " de "), expected.sub(" do ", "do "), expected.sub(" do ", "  do "),
     expected.sub(" do ", " d o "), expected.sub("a b", "ab"),
     expected.sub("echo end", "echo  end"), "#{expected} ", expected.delete_suffix(" end")]
  end

  def test_a_call_that_differs_in_a_word_or_a_space_at_the_edge_is_never_approved
    expected = edged(69)
    altered(expected).each { |shown| assert_never_allowed(expected, shown, arguments: shown) }
  end

  def test_a_question_whose_listed_argument_alone_differs_is_never_approved
    expected = edged(69)
    [expected.sub(" do ", " de "), expected.sub(" do ", "do "), expected.sub(" do ", " d o "),
     expected.sub("a b", "ab"), expected.sub("echo end", "echo  end"), expected.delete_suffix(" end")]
      .each { |shown| assert_never_allowed(expected, shown, arguments: expected) }
  end

  def test_a_second_question_is_not_answered_along_with_the_first
    confirm("true")
    confirm("true")

    assert_raises(Minitest::Assertion) { allow_once(@screen, "true") }
    assert_equal 1, @screen.sent.count(:enter)
    assert @asked.last.join(5), "the question on top was not answered"
    assert_equal :once, @asked.last.value
    assert_predicate @asked.first, :alive?, "the question below was answered too"
  end

  # One quoted file name, long enough that the window breaks its rows at the
  # space inside it. The shell reads one space and two spaces as two files.
  ONE_SPACE = "render '#{"a" * 55} #{"b" * 69}.txt'"
  TWO_SPACES = ONE_SPACE.sub("a b", "a  b")
  # The same name with the second space written out as an escape.
  WRITTEN_ESCAPE = ONE_SPACE.sub("a b", "a \\u0020b")

  def tall_window(cols = 80, rows = 45)
    @clocked = ClockedApp.new(cols: cols, rows: rows)
    @clocked.app.instance_variable_set(:@cancel, @cancel)
    @clocked.draw
    @screen = Terminal.new(@clocked, [cols, rows])
  end

  # File names that differ only in the spaces a row break at 80 columns falls on.
  SPACED_NAMES = [0, 1, 2].map { |spaces| "preview '#{"a" * 71}#{" " * spaces}B.txt'" }.freeze

  # allium:final-action-permission
  def test_file_names_that_differ_in_spaces_at_a_row_break_are_drawn_differently
    assert_equal 3, SPACED_NAMES.map { |name| Shellwords.split(name) }.uniq.size
    [40, 80, 120].each do |cols|
      tall_window(cols, 90)
      drawn = SPACED_NAMES.map do |name|
        rows = rows_asked_about(name)
        refute clipped?(@screen), "the call is not all shown at #{cols} columns"
        rows
      end

      assert_equal 3, drawn.uniq.size, "two file names are drawn alike at #{cols} columns"
    end
  end

  # allium:final-action-permission
  def test_a_file_name_that_differs_in_spaces_at_a_row_break_is_never_approved_for_another
    tall_window

    SPACED_NAMES.permutation(2).each { |expected, shown| assert_never_allowed(expected, shown, arguments: shown) }
  end

  # allium:final-action-permission
  def test_a_file_name_with_spaces_at_a_row_break_is_allowed_once_on_a_small_screen
    confirm(SPACED_NAMES[1])

    allow_once(@screen, SPACED_NAMES[1])

    assert @asked.last.join(5), "the question was not answered"
    assert_equal :once, @asked.last.value
  end

  # The rows of the window that asks about +command+, over any asked before.
  def rows_asked_about(command)
    confirm(command)
    @clocked.lines.map(&:rstrip)
  end

  # allium:final-action-permission
  def test_a_quoted_file_name_with_one_more_space_is_drawn_differently
    refute_equal Shellwords.split(ONE_SPACE), Shellwords.split(TWO_SPACES)
    tall_window

    refute_equal rows_asked_about(ONE_SPACE), rows_asked_about(TWO_SPACES)
  end

  # allium:final-action-permission
  def test_a_quoted_file_name_with_one_more_space_is_never_approved_for_the_shorter_one
    tall_window

    assert_never_allowed(ONE_SPACE, TWO_SPACES, arguments: TWO_SPACES)
  end

  # allium:final-action-permission
  def test_a_listed_argument_with_one_more_space_is_never_approved_for_the_shorter_one
    tall_window

    assert_never_allowed(ONE_SPACE, TWO_SPACES, arguments: ONE_SPACE)
  end

  # allium:final-action-permission
  def test_a_written_space_escape_is_not_drawn_or_approved_as_a_space
    refute_equal Shellwords.split(TWO_SPACES), Shellwords.split(WRITTEN_ESCAPE)
    tall_window

    refute_equal rows_asked_about(TWO_SPACES), rows_asked_about(WRITTEN_ESCAPE)
    assert_never_allowed(TWO_SPACES, WRITTEN_ESCAPE, arguments: WRITTEN_ESCAPE)
  end
end
