# frozen_string_literal: true

require "test_helper"
require "json"
require "support/acp_app"
require "support/tui_session"

# Messages of the user's while the real program is at work (REQ-STEER-1): typed
# into the full screen, given to print mode and sent by an editor.
class SteeringEndToEndTest < Minitest::Test
  include TUISession

  WAIT = "while [ ! -f go ]; do sleep 0.05; done"
  NOTE = "<tlruby-note>\nWork is open"
  ITEMS = %w[one two three].freeze

  def writes(items, paused: nil)
    calls(["t#{@calls = @calls.to_i + 1}", "todo", { items: items, paused: paused }.compact])
  end

  def open_list = writes(ITEMS.map.with_index { |text, at| { text: text, status: at.zero? ? "in_progress" : "pending" } })

  def finished(*more)
    writes(ITEMS.map.with_index(1) { |text, id| { id: id, text: text, status: "completed" } } + more)
  end

  # A command that runs until the test lets it end.
  def waits = calls(["b#{@calls = @calls.to_i + 1}", "bash", { command: WAIT }])

  def text_of(content) = content.is_a?(String) ? content : content.filter_map { _1["text"] }.join

  # What the user's side said, a message each, tool results left out.
  def heard(request)
    request.spoken.fetch("messages").select { _1["role"] == "user" }.map { text_of(_1["content"]) }.reject(&:empty?)
  end

  def queue(screen, text)
    ask(screen, text)
    screen.wait_for("Steering: #{text}", "#{text.inspect} is not shown as waiting")
  end

  def running(screen)
    ask(screen, "do one, two and three")
    # Not "Running" alone: the to-do call before the command runs says that too,
    # and a message typed then goes with its result.
    screen.wait_for("Running bash", "the command never started")
  end

  def go(project) = File.write(File.join(project, "go"), "")

  def ended(screen) = screen.wait_until("the run never ended") { screen.lines[-2].include?("Done") }

  # ledger: REQ-STEER-1 reach; Q57
  def test_messages_typed_while_a_command_runs_go_together_with_one_note
    replies = [open_list, waits, finished({ text: "four", status: "completed" }), says("all-four-done")]
    with_screen(*replies) do |screen, server, project|
      ready(screen)
      running(screen)
      queue(screen, "also add four")
      queue(screen, "which is first?")
      go(project)
      answered(screen, "all-four-done")
      ended(screen)

      said = heard(server.requests[2]).last(3)
      assert_equal ["also add four", "which is first?"], said.first(2)
      assert said.last.start_with?(NOTE), said.last
      assert_includes said.last, "- #1 [in_progress] one"
      assert_equal 1, heard(server.requests[2]).count { _1.start_with?(NOTE) }
      assert_equal 4, server.requests.size
      refute_includes screen.text, "tlruby-note"
      refute_includes screen.output, "IO::Buffer"
    end
  end

  # ledger: REQ-STEER-1 "멈추라는 메시지", "할 일을 멈춰 둔 것을 화면에 표시한다"
  def test_stop_pauses_the_list_on_the_screen_and_go_on_takes_it_up
    paused = writes(ITEMS.map.with_index(1) { |text, id| { id: id, text: text, status: "pending" } },
                    paused: "you said stop")
    with_screen(open_list, waits, paused, says("stopped-here"), finished, says("all-done")) do |screen, server, project|
      ready(screen)
      running(screen)
      queue(screen, "stop")
      go(project)
      answered(screen, "stopped-here")
      ended(screen)

      screen.wait_for("0/3 done · paused", "the panel does not show the pause")
      sleep patient(0.3)
      assert_equal 4, server.requests.size
      ask(screen, "go on")
      answered(screen, "all-done")

      assert_includes heard(server.requests[4]).last, "the list is paused (you said stop)"
      screen.wait_gone("· paused")
    end
  end

  # ledger: REQ-PROMPT-1 "더해진 글자 수를 /status에 표시한다"
  def test_status_says_how_long_the_system_prompt_is_and_what_was_added_to_it
    with_screen(says("unused")) do |screen, server, _|
      ready(screen)
      ask(screen, "/status")
      screen.wait_for(/System prompt: \d+ characters, 0 of them added by your files and skills/,
                      "/status does not say how long the prompt is")

      assert_empty server.requests
    end
  end

  def in_folders
    ScreenFolder.make do |base|
      yield(*%w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } })
    end
  end

  # ledger: REQ-STEER-1 "답변이 끝난 직후에 보냄", "다시 연 세션에서 보냄"
  def test_print_mode_sends_the_note_with_a_later_prompt_and_in_a_reopened_session
    in_folders do |home, project|
      FakeLLM.run(open_list, says("Which colour?"), says("Blue?"), says("Still blue?")) do |url, server|
        _, err, status = FakeLLM.tlruby(url, "-p", "do one, two and three", "blue", home: home, chdir: project)
        assert_equal 0, status.exitstatus, err
        FakeLLM.tlruby(url, "-p", "-c", "yes, blue", home: home, chdir: project)

        said, note = heard(server.requests[2]).last(2)
        assert_equal "blue", said
        assert_includes note, "- #1 [in_progress] one"
        assert_equal "yes, blue", heard(server.requests[3]).last, "an unchanged note was sent again"
        assert_equal 1, heard(server.requests[3]).count { _1.start_with?(NOTE) }
      end
    end
  end

  # ledger: REQ-STEER-1 reach, for an editor
  def test_an_editor_s_next_prompt_gets_the_note
    in_folders do |home, project|
      FakeLLM.run(open_list, says("Which colour?"), says("Blue it is?")) do |url, server|
        app = ACPApp.new(url, home)
        begin
          app.call("initialize", { protocolVersion: 1 })
          session = app.new_session(project)
          app.response_to(app.prompt(session, "do one, two and three"))
          app.response_to(app.prompt(session, "blue"))

          assert heard(server.requests.last).last.start_with?(NOTE), "no note: #{app.errors}"
          assert_empty app.violations
        ensure
          app.close
        end
      end
    end
  end
end
