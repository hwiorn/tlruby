# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "support/held_screen"
require "support/session_files"
require "support/tui_session"

# /rewind in the first instant of a run: the message was sent and the session
# holds no record of it yet. A hook of the run's start keeps it there.
class RewindUnsavedTest < Minitest::Test
  include HeldScreen

  LIST = "Rewind to before a message"

  # Sends +text+ and opens the list while the run has not kept it.
  def sent_and_rewinding(screen, folder, text)
    hold(folder, "start")
    send_line(screen, text)
    held(screen, folder, "start")
    send_line(screen, "/rewind")
    screen.wait_for(LIST, "the list never opened")
  end

  def back_in_the_box(screen, text)
    screen.wait_until("#{text.inspect} did not come to the input box") do
      screen.input_lines == [text] && !screen.text.include?(LIST)
    end
  end

  # ledger: REQ-CMD-4 "실행 중에 /rewind"
  def test_the_message_just_sent_is_offered_and_taken_back_before_it_is_saved
    with_held(says("the reply")) do |screen, server, folder, home|
      sent_and_rewinding(screen, folder, "just sent")

      refute_includes screen.text, "No message to rewind to"
      screen.type(ENTER)
      back_in_the_box(screen, "just sent")
      free(folder, "start")

      assert_empty server.requests, "a message taken back was sent"
      screen.type(ENTER)
      screen.wait_for("the reply")

      assert_equal ["just sent"], said(server.requests.last)
      quit(screen)
      # The message that was taken back is not on the way the session goes.
      records = saved(home).values.fetch(0)
      reply = records.reverse.find { |record| record.dig("message", "role") == "assistant" }
      way = [reply]
      way.unshift(records.find { |record| record["id"] == way.first["parentId"] }) while way.first["parentId"]
      assert_equal 1, way.count { |record| record.dig("message", "role") == "user" }
    end
  end

  def test_the_message_just_sent_stands_before_the_earlier_ones
    with_held(says("first reply"), says("second reply")) do |screen, server, folder|
      send_line(screen, "first question")
      run_over(screen)
      sent_and_rewinding(screen, folder, "second question")
      offered = screen.lines.grep(/(first|second) question/).map { |line| line[/(first|second) question/] }

      assert_operator offered.index("second question"), :<, offered.rindex("first question")
      screen.type(ENTER)
      back_in_the_box(screen, "second question")
      free(folder, "start")

      assert_includes screen.text, "first reply"
      screen.type(ENTER)
      screen.wait_for("second reply")

      assert_equal ["first question", "second question"], said(server.requests.last)
    end
  end

  # ledger: REQ-CMD-4 "목록에서 Esc"
  def test_esc_on_that_list_leaves_the_message_to_be_sent_once
    with_held(says("the reply")) do |screen, server, folder|
      sent_and_rewinding(screen, folder, "just sent")
      screen.key(:esc)
      screen.wait_gone(LIST)
      free(folder, "start")
      screen.wait_for("the reply")
      run_over(screen)

      assert_equal 1, server.requests.size
      assert_equal ["just sent"], said(server.requests.last)
      assert_equal [""], screen.input_lines
    end
  end

  def test_a_message_saved_while_the_list_was_open_is_still_taken_back
    with_held(says("the reply")) do |screen, _server, folder|
      sent_and_rewinding(screen, folder, "just sent")
      free(folder, "start")
      run_over(screen)
      screen.type(ENTER)
      back_in_the_box(screen, "just sent")

      refute_includes screen.text, "the reply"
    end
  end
end

# /rewind in the program: the list of the user's messages, and what choosing one
# leaves on the screen, in the input box, in the session file and in what the
# model is sent next.
class RewindTest < Minitest::Test
  include TUISession
  include SessionFiles

  LIST = "Rewind to before a message"
  UP = "\e[A"

  def rewind(screen)
    ask(screen, "/rewind")
    screen.wait_for(LIST, "the list never opened")
  end

  def choose(screen, box)
    screen.key(:enter)
    screen.wait_until("#{box.inspect} did not come to the input box") do
      screen.input_lines == box && !screen.text.include?(LIST)
    end
  end

  # A session file in a project of its own, with +records+ after its header.
  def with_session(*records)
    ScreenFolder.make do |made|
      project = File.realpath(made)
      path = write_session(File.join(project, "talk.jsonl"), header(project, id: "talk"), *records)
      yield project, path
    end
  end

  def messages(request)
    request.spoken.fetch("messages").map do |message|
      content = message.fetch("content")
      content.is_a?(String) ? content : content.filter_map { |block| block["text"] }.join
    end
  end

  # ledger: REQ-CMD-4 "보낸 메시지가 없음"
  def test_with_nothing_sent_the_list_says_there_is_nothing_to_rewind_to
    with_screen do |screen, server|
      ready(screen)
      rewind(screen)

      assert_includes screen.text, "No message to rewind to"
      screen.key(:esc)
      screen.wait_gone(LIST)
      assert_empty server.requests
    end
  end

  # ledger: REQ-CMD-4 "첫 메시지를 고름"
  def test_the_first_message_goes_back_to_an_empty_conversation
    with_screen(says("the reply"), says("another")) do |screen, server|
      ready(screen)
      ask(screen, "first question")
      answered(screen, "the reply")
      rewind(screen)
      choose(screen, ["first question"])

      refute_includes screen.text, "the reply"
      screen.key(:enter)
      answered(screen, "another")
      assert_equal ["first question"], messages(server.requests.last)
    end
  end

  # ledger: REQ-CMD-4 "여러 줄 메시지를 고름"
  def test_a_message_of_several_lines_comes_back_whole
    with_session(said("u1", nil, "user", "line one\nline two"), said("a1", "u1", "assistant", "ok")) do |project, path|
      with_screen(args: ["--session", path], project: project) do |screen|
        ready(screen)
        rewind(screen)
        assert_includes screen.text, "line one line two"
        choose(screen, ["line one", "line two"])
      end
    end
  end

  # ledger: REQ-CMD-4 "요약된 부분의 메시지는 목록에 없음"
  def test_messages_that_were_summarised_away_are_not_offered
    with_session(said("u1", nil, "user", "summarised question"), said("a1", "u1", "assistant", "one"),
                 said("u2", "a1", "user", "kept question"), said("a2", "u2", "assistant", "two"),
                 entry("compaction", "c1", "a2", summary: "what went before", firstKeptEntryId: "u2",
                                                 tokensBefore: 10),
                 said("u3", "c1", "user", "later question"), said("a3", "u3", "assistant", "three")) do |project, path|
      with_screen(args: ["--session", path], project: project) do |screen|
        ready(screen)
        answered(screen, "three")
        rewind(screen)
        rows = []
        screen.wait_until("the list was never whole") do
          rows = screen.lines.drop_while { |line| !line.include?(LIST) }
          ["later question", "kept question"].all? { |asked| rows.any? { |line| line.include?(asked) } }
        end

        refute_includes rows.join("\n"), "summarised question"
        newest = rows.index { |line| line.include?("later question") }
        older = rows.index { |line| line.include?("kept question") }
        assert_operator newest, :<, older, "the newest message is not first"
      end
    end
  end

  # ledger: REQ-CMD-4 "실행 중에 /rewind"
  def test_during_a_run_choosing_a_message_stops_the_run_first
    with_screen(long_answer(400, pause: 0.05), says("fresh")) do |screen, server|
      ready(screen)
      ask(screen, "go on")
      # The row of work shows before the run has kept the message, which the
      # list is made of; the first word of the answer comes after that.
      screen.wait_for(/word\d/, "the answer never started")
      rewind(screen)
      choose(screen, ["go on"])

      screen.wait_gone("esc to interrupt")
      refute_includes screen.text, "the-end"
      assert_equal 1, server.requests.size
    end
  end

  # ledger: REQ-CMD-4 "되돌린 뒤 다시 열기"
  def test_a_session_opened_again_is_where_the_rewind_led_and_keeps_what_was_left
    with_session(said("u1", nil, "user", "first try"), said("a1", "u1", "assistant", "old reply")) do |project, path|
      with_screen(says("new reply"), args: ["--session", path], project: project) do |screen|
        ready(screen)
        answered(screen, "old reply")
        rewind(screen)
        choose(screen, ["first try"])
        screen.type(" again")
        screen.key(:enter)
        answered(screen, "new reply")
      end

      kept = records(path).filter_map { |record| record.dig("message", "content", 0, "text") }
      assert_equal ["first try", "old reply", "first try again", "new reply"], kept
      with_screen(args: ["--session", path], project: project) do |screen|
        ready(screen)
        answered(screen, "new reply")

        assert_includes screen.text, "first try again"
        refute_includes screen.text, "old reply"
      end
    end
  end

  # ledger: REQ-CMD-4 "입력창에 쓰던 글이 있을 때"
  def test_what_was_in_the_input_box_is_kept_in_the_input_history
    with_screen(long_answer(400, pause: 0.05)) do |screen|
      ready(screen)
      ask(screen, "go on")
      # The row of work shows before the request is out, and a message typed
      # then goes with it: the answer's first word comes after that.
      screen.wait_for(/word\d/, "the answer never started")
      # Sent during the run, it waits, and goes back to the box when the run stops.
      ask(screen, "half written")
      screen.wait_for("Steering: half written")
      rewind(screen)
      choose(screen, ["go on"])

      assert_includes screen.text, "What was in the input box is in the input history"
      screen.type(UP)
      screen.type(UP)
      screen.wait_until("the draft was not in the history") { screen.input_lines == ["half written"] }
    end
  end

  # ledger: REQ-CMD-4 "목록에서 Esc"
  def test_esc_in_the_list_changes_nothing
    with_screen(says("the reply"), says("next")) do |screen, server|
      ready(screen)
      ask(screen, "first question")
      answered(screen, "the reply")
      rewind(screen)
      screen.key(:esc)
      screen.wait_gone(LIST)

      screen.wait_until("the input box is not empty after Esc") { screen.input_lines == [""] }
      assert_includes screen.text, "the reply"
      ask(screen, "and then")
      answered(screen, "next")
      assert_equal ["first question", "the reply", "and then"], messages(server.requests.last)
    end
  end

  # ledger: REQ-CMD-4 "원본 Pi가 되돌린 세션을 연다"
  def test_a_session_pi_rewound_offers_only_the_branch_in_use
    with_session(said("u1", nil, "user", "kept"), said("a1", "u1", "assistant", "one"),
                 said("u2", "a1", "user", "abandoned"), said("a2", "u2", "assistant", "two"),
                 said("u3", "a1", "user", "taken instead"),
                 said("a3", "u3", "assistant", "three")) do |project, path|
      with_screen(args: ["--session", path], project: project) do |screen|
        ready(screen)
        answered(screen, "three")
        rewind(screen)
        screen.wait_for("taken instead")

        assert_includes screen.text, "kept"
        refute_includes screen.text, "abandoned"
        choose(screen, ["taken instead"])
      end
    end
  end

  # ledger: REQ-CMD-4 "제어 문자가 든 메시지"
  def test_control_characters_of_a_message_reach_neither_the_list_nor_the_box
    with_session(said("u1", nil, "user", "red \e[31mtext\e]0;title\a done\u0008"),
                 said("a1", "u1", "assistant", "ok")) do |project, path|
      with_screen(args: ["--session", path], project: project) do |screen|
        ready(screen)
        rewind(screen)
        screen.wait_for("red text done")
        choose(screen, ["red text done"])

        refute_includes screen.output, "\e]0;title"
      end
    end
  end

  # ledger: REQ-CMD-4 "파일은 되돌리지 않는다고 표시한다"
  def test_the_list_says_that_files_are_not_changed
    with_screen do |screen|
      ready(screen)
      rewind(screen)

      assert_includes screen.text, "Files on disk are not changed."
    end
  end
end
