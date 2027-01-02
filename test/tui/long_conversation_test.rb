# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/tui/app"
require "support/clocked_app"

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

  def output_of(tool) = transcript.view.then { |view| (0...view.lines_of(tool.block)).map { view.line(view.line_of(tool.block, _1)) } }

  # The lines that are kept of the output may not be others than all of it gives.
  def test_output_that_grows_shows_what_it_would_show_at_once
    transcript.toggle_expanded
    growing = transcript.tool("bash", { "command" => "make" }, began: 0.0)
    texts = [+"", "one", "one\ntwo", "one\ntwo and more\nthree", "one\n#{"long " * 1000}\nthree", "one\n#{"long " * 1000}\nthree\nfour",
             "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a", "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b",
             (1..10_000).to_a.join("\n"), (1..10_003).to_a.join("\n"), "one", ""]
    texts.each do |text|
      growing.show(TLRuby::Tools::Result.text(text))
      fresh = transcript.tool("bash", { "command" => "make" }, began: 0.0)
      fresh.show(TLRuby::Tools::Result.text(text))

      assert_equal output_of(fresh), output_of(growing), text[0, 30]
    end
  end

  # Building a block anew asked for a frame, in which the run took a step that
  # made the blocks anew: hundreds of frames a second, for as long as it moved.
  def test_a_long_run_folds_in_few_frames
    screen = ClockedApp.new(cols: 80, rows: 24)
    200.times do |number|
      given = { tool_call_id: "t#{number}", tool_name: "read" }
      screen.app.receive(TLRuby::Agent::Event.new(type: "tool_execution_start", args: { "path" => "file#{number}" }, **given))
      result = TLRuby::Tools::Result.text("out #{number}")
      screen.app.receive(TLRuby::Agent::Event.new(type: "tool_execution_end", result: result, is_error: false, **given))
    end
    screen.draw
    drawn = screen.draws
    screen.advance(1.0)

    assert_includes screen.lines.join("\n"), "200 tools called (read ×200)"
    assert_operator screen.draws - drawn, :<=, 120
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
