# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/app"
require_relative "../support/clocked_app"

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

  def test_backspace_edits_the_draft_under_the_window
    type("ab")
    ask
    press(:backspace)

    assert_equal ["a"], box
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
