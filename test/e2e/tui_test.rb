# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "support/tui_session"

# exe/tlruby from start to end: in a pseudo terminal, against the fake model
# server.
class TUIEndToEndTest < Minitest::Test
  include TUISession

  NOTICE = "without asking for approval"

  def with_home
    Dir.mktmpdir("tlruby-first") { |home| yield home }
  end

  def quit(screen)
    # What is left in the input box goes first: Ctrl+D quits an empty line only.
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # ledger: REQ-CLI-4 "두 번째 실행"
  def test_the_notice_that_tools_run_without_asking_is_shown_on_the_first_run_only
    with_home do |home|
      with_screen(home: home, first_run: true) do |screen, _server|
        screen.wait_for(NOTICE, "the notice never appeared on screen")
        quit(screen)
      end
      with_screen(home: home, first_run: true) do |screen, _server|
        ready(screen)
        ask(screen, "hi")
        answered(screen, "ok")

        refute_includes screen.output, NOTICE
        quit(screen)
      end
    end
  end

  # ledger: REQ-CLI-4 "표시 여부를 저장하지 못함"
  def test_the_screen_starts_and_says_so_when_the_notice_cannot_be_recorded
    with_home do |home|
      # A folder where the record belongs cannot be written as a file.
      FileUtils.mkdir_p(File.join(home, FakeLLM::NOTICE_MARKER))
      2.times do
        with_screen(home: home, first_run: true) do |screen, _server|
          screen.wait_for(NOTICE, "the notice never appeared on screen")
          screen.wait_for("could not record", "the failure to record it was not said")
          ask(screen, "hi")
          answered(screen, "ok")
          quit(screen)
        end
      end
    end
  end

  # ledger: REQ-CLI-4 "print 모드에서는 stderr에 한 줄"
  def test_print_mode_says_it_once_in_one_line_on_stderr
    with_home do |home|
      FakeLLM.run(text: "ok") do |url, _server|
        runs = Array.new(2) do
          Open3.capture3(FakeLLM.environment(url, home, first_run: true), FakeLLM::EXE, "-p", "hi")
        end

        assert_equal(["ok\n", "ok\n"], runs.map { |out, _, _| out })
        assert_equal 1, runs[0][1].lines.size
        assert_includes runs[0][1], NOTICE
        assert_equal "", runs[1][1]
      end
      with_screen(home: home, first_run: true) do |screen, _server|
        ready(screen)
        ask(screen, "hi")
        answered(screen, "ok")

        refute_includes screen.output, NOTICE
      end
    end
  end

  def test_a_conversation_with_a_tool_runs_in_the_real_command
    first = calls(["c1", "read", { path: "note.txt" }])
    with_screen(first, says("The note says ", "blue."), says("Again.")) do |screen, server, project|
      File.write(File.join(project, "note.txt"), "the colour is blue\n")
      ready(screen)
      ask(screen, "what does note.txt say")
      answered(screen, "The note says blue.")
      ask(screen, "once more")
      answered(screen, "Again.")

      assert_includes screen.text, "read note.txt"
      assert_includes screen.text, "the colour is blue"
      assert_equal 3, server.requests.size
      quit(screen)
    end
  end

  def test_sigterm_and_sighup_give_back_the_terminal_and_end_the_command
    { TERM: 143, HUP: 129 }.each do |signal, status|
      command = ["c1", "bash", { command: "echo $$ > pid; sleep 30" }]
      with_screen(calls(command)) do |screen, _server, project|
        ready(screen)
        ask(screen, "wait")
        group = command_started(File.join(project, "pid"))
        Process.kill(signal, screen.command_pid)

        assert_equal status, left(screen), signal.to_s
        refute group_alive?(group), signal.to_s
      end
    end
  end

  def test_closing_the_terminal_ends_tlruby_quietly_while_idle_streaming_or_asking
    asking = [calls(["c1", "bash", { command: "true" }]), File.expand_path("../support/tlruby_asking", __dir__)]
    scenes = { idle: [says("ok"), FakeLLM::EXE, nil, nil],
               streaming: [long_answer(500, pause: 0.02), FakeLLM::EXE, "go", "word1"],
               asking: [*asking, "go", "y = yes"] }
    scenes.each do |name, (reply, command, prompt, shown)|
      with_screen(reply, command: command, shell: nil) do |screen, _server|
        ready(screen)
        ask(screen, prompt) if prompt
        answered(screen, shown) if shown
        status = screen.hang_up

        assert_equal 129, status.exitstatus, "#{name}: #{status.inspect}"
      end
    end
  end

  def test_a_keystroke_shows_at_once_during_a_streamed_answer
    with_screen(long_answer(3000, pause: 0.001)) do |screen, _server|
      ready(screen)
      ask(screen, "count")
      answered(screen, "word100")

      assert_operator timing("keystroke during an answer", keystrokes(screen, "typed-while-it-came")).p95, :<=, 50.0
      answered(screen, "the-end", within: 30.0)
      quit(screen)
    end
  end

  # A command that writes to the terminal and reads from it, and says how both
  # went. Its own output never spells the word it writes.
  ON_THE_TERMINAL = "printf 'INTR%s\\n' UDER >/dev/tty; " \
                    "if read -r -t 2 line </dev/tty; then echo got=$line; else echo no-terminal; fi; " \
                    "yes | head -n 1 >/dev/null; echo pipe=${PIPESTATUS[0]}"

  def assert_kept_from_the_terminal(screen, server)
    refute_includes screen.output, "INTRUDER"
    result = server.requests.last.json.fetch("messages").last.fetch("content")[0]
    text = result.fetch("content").then { |content| content.is_a?(String) ? content : content[0].fetch("text") }
    assert_includes text, "no-terminal"
    refute_includes text, "got="
    # A closed pipe still ends a command the way it does in a shell.
    assert_includes text, "pipe=141"
  end

  def test_a_command_of_the_screen_can_neither_write_to_nor_read_from_the_terminal
    with_screen(calls(["c1", "bash", { command: ON_THE_TERMINAL }]), says("kept out")) do |screen, server|
      ready(screen)
      ask(screen, "try the terminal")
      answered(screen, "kept out")

      assert_kept_from_the_terminal(screen, server)
      quit(screen)
    end
  end

  def test_a_command_of_print_mode_can_neither_write_to_nor_read_from_the_terminal
    replies = [calls(["c1", "bash", { command: ON_THE_TERMINAL }]), says("kept out")]
    with_screen(*replies, args: ["-p", "try the terminal"]) do |screen, server|
      screen.wait_for("DONE", "print mode never ended")

      assert_includes screen.text, "kept out"
      assert_kept_from_the_terminal(screen, server)
    end
  end

  # Runs +call+ five times, presses Esc each time while the large image it brings
  # is being resized, and checks that the screen is back at once and that the
  # model is given no image.
  def assert_esc_returns_the_screen_during_a_resize(call, **options)
    rounds = 5
    replies = Array.new(rounds) { |round| calls(["c#{round}", *call]) }
    with_screen(*replies, says("back again"), **options) do |screen, server, project|
      File.binwrite(File.join(project, "big.png"), png(2500, 2500, noise: true))
      ready(screen)
      times = Array.new(rounds) do |round|
        ask(screen, "look #{round}")
        screen.wait_until("the tool never showed") { screen.lines.last.include?(call.first) }
        # Long enough for the file to be read, and much less than a resize takes.
        sleep 0.1
        assert_includes screen.lines.last, call.first, "the image was resized before esc could be pressed"
        timed do
          screen.key(:esc)
          screen.wait_until("esc did not return the screen") { !screen.lines.last.include?("esc") }
        end
      end
      ask(screen, "go on")
      answered(screen, "back again")

      assert_operator timing("esc while #{call.first} brings a large image", times).worst, :<=, 100.0
      results = server.requests.last.json.fetch("messages").flat_map { |message| message.fetch("content") }
                      .select { |block| block["type"] == "tool_result" }
      assert_equal rounds, results.size
      results.each { |result| assert_includes JSON.generate(result), "Operation aborted" }
      refute_includes JSON.generate(results), "\"type\":\"image\""
      quit(screen)
    end
  end

  def test_esc_while_a_large_image_is_read_returns_the_screen_within_the_cancel_limit
    assert_esc_returns_the_screen_during_a_resize(["read", { path: "big.png" }])
  end

  # An image a hook or a plugin's tool gives back is resized by the pipeline.
  def test_esc_while_the_pipeline_resizes_an_image_returns_the_screen_within_the_cancel_limit
    command = File.expand_path("../support/tlruby_with_picture_hook", __dir__)
    assert_esc_returns_the_screen_during_a_resize(["bash", { command: "true" }], command: command)
  end

  def test_a_cancelled_command_that_ignores_sigterm_does_not_outlive_tlruby
    with_screen(calls(["c1", "bash", { command: "trap '' TERM; echo $$ > pid; sleep 30" }])) do |screen, _server, project|
      ready(screen)
      ask(screen, "wait")
      group = command_started(File.join(project, "pid"))
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      quit(screen)

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.3
      sleep 0.01 while group_alive?(group) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      refute group_alive?(group), "a command outlived tlruby"
    end
  end

  def test_esc_stops_the_command_and_the_conversation_goes_on
    rounds = 5
    replies = Array.new(rounds) do |round|
      calls(["c#{round}", "bash", { command: "echo $$ > pid#{round}; sleep 30" }])
    end
    with_screen(*replies, says("back again")) do |screen, server, project|
      ready(screen)
      times = Array.new(rounds) do |round|
        ask(screen, "wait #{round}")
        group = command_started(File.join(project, "pid#{round}"))
        screen.wait_until("the run never showed") { screen.lines.last.include?("esc") }
        timed do
          screen.key(:esc)
          screen.wait_until("esc did not stop the run") do
            !group_alive?(group) && !screen.lines.last.include?("esc") && screen.text.include?("Operation aborted")
          end
        end
      end
      ask(screen, "go on")
      answered(screen, "back again")

      assert_operator timing("esc to stopped", times).median, :<=, 100.0
      results = server.requests.last.json.fetch("messages").flat_map { |message| message.fetch("content") }
                      .select { |block| block["type"] == "tool_result" }
      assert_equal rounds, results.size
      quit(screen)
    end
  end
end
