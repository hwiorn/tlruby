# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"

# What stands around the even pace of an answer: the order of what comes after
# it, the screens that are not drawn for it and what is copied of it.
class PacedTest < Minitest::Test
  SENTENCE = "alpha bravo charlie delta echo foxtrot golf hotel india juliett"

  def streaming(clocked = ClockedApp.new, text = SENTENCE)
    clocked.start_answer
    clocked.draw
    clocked.answer(text)
    clocked.advance(0.03)
    assert_operator shown_of(clocked, text).size, :<, text.size, "nothing was still waiting"
    clocked
  end

  # A finished answer has its copy button at the right.
  def shown_of(clocked, whole)
    rows = clocked.lines.map { |line| line.sub(/\s+copy\s*\z/, "").strip }
    rows.find { |row| !row.empty? && whole.start_with?(row) }.to_s
  end

  def key(clocked, name, *modifiers)
    clocked.app.handle({ type: :key, key: name, modifiers: modifiers, kind: :press })
  end

  def test_a_tool_line_comes_after_all_the_text_said_before_it
    clocked = streaming
    clocked.start_tool
    clocked.draw

    assert_equal SENTENCE, shown_of(clocked, SENTENCE)
    assert_operator clocked.row_of("alpha"), :<, clocked.row_of("sleep 9")
  end

  def test_a_notice_comes_after_all_the_text_said_before_it
    clocked = streaming
    clocked.app.notice("something to know")
    clocked.draw

    assert_equal SENTENCE, shown_of(clocked, SENTENCE)
    assert_operator clocked.row_of("alpha"), :<, clocked.row_of("something to know")
  end

  def test_a_question_is_asked_with_all_the_text_said_before_it_on_the_screen
    clocked = streaming
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: {})
    asked = Thread.new { clocked.app.ask("Go on?", call) }
    Thread.pass until asked.stop?
    clocked.draw

    assert_equal SENTENCE, shown_of(clocked, SENTENCE)
    clocked.jump(TLRuby::TUI::Popup::Approval::QUIET)
    key(clocked, :up)
    key(clocked, :enter)
    assert_equal true, asked.value
  ensure
    asked&.kill
  end

  # As at the end of a run that ended without the end of its message.
  def test_text_that_still_waits_when_a_run_is_settled_is_not_lost
    clocked = streaming
    clocked.app.instance_variable_get(:@transcript).settle
    clocked.draw

    assert_equal SENTENCE, shown_of(clocked, SENTENCE)
  end

  def test_text_that_waits_when_another_block_begins_is_shown_whole
    clocked = ClockedApp.new
    clocked.start_answer
    think = TLRuby::LLM::Thinking.new(SENTENCE)
    partial(clocked, think)
    clocked.advance(0.03)
    partial(clocked, think, TLRuby::LLM::Text.new("done"))
    clocked.draw

    # A thought that ended is folded to one row.
    assert(clocked.lines.any? { |line| line.include?("Thought") && line.include?("alpha bravo") }, clocked.lines.join("\n"))
  end

  def partial(clocked, *content)
    message = TLRuby::LLM::AssistantMessage.new(model: ClockedApp::MODEL, content: content)
    clocked.app.receive(TLRuby::Agent::Event.new(type: "message_update", message: message))
  end

  def test_with_effects_off_text_is_shown_as_it_arrives
    clocked = ClockedApp.new(strength: "off")
    clocked.start_answer
    clocked.answer(SENTENCE)
    clocked.draw

    assert_equal SENTENCE, shown_of(clocked, SENTENCE)
  end

  # The row itself shows the words before it for a moment, as it does at any change.
  def test_the_status_row_says_writing_as_soon_as_text_arrives_although_none_is_shown_yet
    clocked = ClockedApp.new
    clocked.app.instance_variable_set(:@running, true)
    clocked.start_answer
    clocked.draw
    clocked.answer(SENTENCE)
    clocked.draw

    assert_equal "Composing", clocked.app.instance_variable_get(:@activity).phrase
    assert_empty shown_of(clocked, SENTENCE)
  end

  # What is still paced is told again at the end, after the whole was drawn.
  def test_an_answer_that_ends_with_a_table_has_its_last_border
    table = "| a | b |\n|---|---|\n| 1 | 2 |\n"
    clocked = ClockedApp.new
    clocked.start_answer
    clocked.answer(table)
    clocked.settle
    refute clocked.row_of("└─────┴─────┘"), "the table was closed while it could grow"
    clocked.finish_answer(table)
    clocked.settle

    assert clocked.row_of("└─────┴─────┘"), clocked.lines.join("\n")
  end

  def test_the_newest_letters_light_up_as_they_appear
    clocked = streaming
    last = shown_of(clocked, SENTENCE)[-1]
    row = clocked.row_of("alpha")
    column = clocked.lines.fetch(row).rstrip.length - 1

    assert_equal [last, true], [clocked.cell(column, row)[0], clocked.cell(column, row)[3]]
  end

  def test_a_list_window_is_not_drawn_anew_for_text_that_waits_behind_it
    clocked = streaming
    key(clocked, "r", :ctrl)
    clocked.draw
    assert_equal SENTENCE, shown_of(clocked, SENTENCE)

    clocked.answer("#{SENTENCE} kilo")
    clocked.draw
    assert_equal "#{SENTENCE} kilo", shown_of(clocked, "#{SENTENCE} kilo")
    clocked.settle
    draws = clocked.draws
    clocked.advance(0.5)

    assert_equal draws, clocked.draws
  end

  # The row of the wait moves by itself, so only the text is looked at.
  def test_text_that_waits_when_a_wait_for_a_limit_begins_is_shown_at_once
    clocked = streaming
    clocked.app.receive(TLRuby::Agent::Event.new(type: "limit_wait_start", resets_at: Time.now + 3600))
    clocked.draw

    assert_equal SENTENCE, shown_of(clocked, SENTENCE)
  end

  def test_a_view_scrolled_back_stays_where_it_is_while_text_appears_below
    clocked = ClockedApp.new
    60.times { |number| clocked.app.notice(format("entry %03d", number)) }
    clocked.settle
    key(clocked, :page_up)
    clocked.settle
    before = clocked.lines.first(15)
    assert_match(/entry 0[0-4]/, before.join, "the view never scrolled back")

    clocked.start_answer
    clocked.draw
    clocked.answer(SENTENCE)
    clocked.advance(0.06)
    assert_equal before, clocked.lines.first(15)
    clocked.finish_answer(SENTENCE)
    clocked.settle

    assert_equal before, clocked.lines.first(15)
  end

  # Takes what is copied in place of the clipboard of the system.
  Clipboard = Struct.new(:texts) do
    def write(text, signal: nil)
      texts << text
      TLRuby::Clipboard::Written.new(sequence: nil, note: nil, failure: nil)
    end
  end

  def copied(clipboard, clocked)
    key(clocked, "x", :ctrl)
    200.times do
      break unless clipboard.texts.empty?

      sleep 0.01
    end
    clocked.advance(0.05)
    clipboard.texts
  end

  def test_the_copy_of_an_answer_that_ended_while_it_was_appearing_takes_all_of_it
    clipboard = Clipboard.new([])
    clocked = streaming(ClockedApp.new(mouse: false, clipboard: clipboard))
    clocked.finish_answer(SENTENCE)

    assert_equal [SENTENCE], copied(clipboard, clocked)
  end
end
