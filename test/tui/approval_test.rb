# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/app"
require_relative "../support/clocked_app"
require_relative "../support/images"
require "async"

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
    Thread.pass until @asked.status == "sleep"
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
    assert_includes screen, "Do not run it"
    assert_includes screen, "Run this call once"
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

    10.times { press(:page_down) }

    assert_includes screen, "THE-END"
    assert_predicate @asked, :alive?, "scrolling answered the question"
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
end
