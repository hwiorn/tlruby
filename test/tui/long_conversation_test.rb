# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/tui/app"

# What a long conversation with many tool calls asks of the transcript: opening
# it again, and the runs of calls that are one row.
class LongConversationTest < Minitest::Test
  T = TLRuby::TUI

  def motion = T::Motion.new({ "COLORTERM" => "truecolor" }, strength: "off")

  def transcript = @transcript ||= T::Transcript.new(T::Effects.new(motion))

  def call(number, name: "read", output: "out #{number}")
    tool = transcript.tool(name, { "path" => "file#{number}" })
    tool.finish(TLRuby::Tools::Result.text(output), false)
    tool
  end

  def screen(height = 60)
    transcript.shown(80, height).map { |row| row.runs.map(&:first).join.rstrip }.join("\n")
  end

  def record(role, content, **more)
    { "type" => "message", "message" => { "role" => role, "content" => content, "timestamp" => 1, **more.transform_keys(&:to_s) } }
  end

  def turn(number)
    block = { "type" => "toolCall", "id" => "c#{number}", "name" => "bash", "arguments" => { "command" => "ls #{number}" } }
    [record("user", "question #{number}"),
     record("assistant", [block], model: "m", provider: "x", stopReason: "toolUse"),
     record("toolResult", [{ "type" => "text", "text" => "out #{number}" }], toolCallId: "c#{number}", toolName: "bash", isError: false),
     record("assistant", [{ "type" => "text", "text" => "answer #{number}" }], model: "m", provider: "x", stopReason: "stop")]
  end

  def replayed(turns)
    app = T::App.new(cwd: Dir.pwd, model: "m", thinking: "off", motion: motion)
    app.send(:replay, turns)
    app.instance_variable_get(:@transcript)
  end

  def test_a_conversation_with_hundreds_of_calls_opens
    said = replayed((1..300).flat_map { |number| turn(number) })
    rows = said.shown(80, 30).map { |row| row.runs.map(&:first).join }.join("\n")

    assert_includes rows, "answer 300"
    said.view.catch_up
    assert_includes said.entries.map(&:last).join("\n"), "answer 1\n"
  end

  def test_a_question_of_a_saved_conversation_is_not_shown_as_being_answered
    said = replayed([record("user", "left without an answer")])

    refute_includes said.shown(80, 30).map { |row| row.line && said.view.line(row.line).kind }, :user_active
  end

  def test_calls_in_one_row_stay_there_when_the_answer_ends
    transcript.said(:user, "go\n")
    6.times { |number| call(number) }
    assert_includes screen, "6 tools called (read ×6)"
    transcript.said(:assistant).update("done")
    transcript.finish_reply { "done" }

    assert_includes screen, "6 tools called (read ×6)"
    refute_includes screen, "file3"
  end

  def test_a_call_whose_run_is_taken_apart_is_shown_again
    first = call(1)
    call(2)
    assert_includes screen, "2 tools called"

    assert transcript.toggle_block(first.block)
    assert_includes screen, "file1"
    assert_includes screen, "file2"
  end

  # Every call that ended had all earlier ones made anew, in a long conversation all the time.
  def test_a_call_that_ends_leaves_the_earlier_ones_as_they_are
    200.times do |number|
      call(number, name: "bash")
      transcript.said(:note, "between\n")
    end
    transcript.view.catch_up
    asked = []
    view = transcript.view
    view.define_singleton_method(:replace) { |ids, &make| asked.concat(ids.keys) && super(ids, &make) }
    call(200, name: "bash")
    screen

    assert_operator asked.size, :<=, 2
  end

  def test_what_was_asked_before_a_new_conversation_is_not_put_into_it
    transcript.said(:user, "the old question\n", processing: true)
    transcript.clear
    transcript.said(:note, "the new hint\n")
    transcript.said(:user, "the new question\n")

    refute_includes screen, "the old question"
    assert_includes screen, "the new hint"
  end
end
