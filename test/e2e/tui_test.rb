# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/session/store"
require "support/saved_sessions"
require "support/system_motion"
require "support/tui_session"

# exe/tlruby from start to end: in a pseudo terminal, against the fake model
# server.
class TUIEndToEndTest < Minitest::Test
  include SystemMotion
  include TUISession
  include SavedSessions

  SAVED = "0199cccc-3333-7000-8000-000000000003"
  OTHER = "0188bbbb-2222-7000-8000-000000000002"
  UP = "\e[A"
  DOWN = "\e[B"
  CTRL_L = "\x0C"
  CTRL_P = "\x10"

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

  # ledger: REQ-TUI-4 reach
  def test_the_input_box_edits_korean_text_and_finds_earlier_input
    with_screen(says("첫 답")) do |screen, server|
      ready(screen)
      screen.type("안녕 세상")
      input_shows(screen, "안녕 세상")
      # Ctrl+- from the enhanced keyboard, then the byte older terminals send.
      ["\e[45;5u", "\x1f"].each do |undo|
        screen.type("\x17")
        screen.wait_until("ctrl+w did not delete the word") { screen.input_lines == ["안녕"] }
        screen.type(undo)
        screen.wait_until("#{undo.inspect} did not bring the word back") { screen.input_lines == ["안녕 세상"] }
      end
      screen.key(:shift_enter)
      ask(screen, "둘째 줄")
      answered(screen, "첫 답")
      assert_equal "안녕 세상\n둘째 줄", said(server.requests.last)

      screen.type("\e[A")
      screen.wait_until("up did not show the earlier input") { screen.input_lines == ["안녕 세상", "둘째 줄"] }
      screen.key(:ctrl_c)
      screen.type("draft\x12")
      screen.wait_for("search:", "ctrl+r did not start a search")
      screen.type("둘")
      screen.wait_until("the search found nothing") { screen.input_lines == ["search: 둘", "안녕 세상", "둘째 줄"] }
      screen.key(:enter)
      screen.wait_until("enter did not take what was found") { screen.input_lines == ["안녕 세상", "둘째 줄"] }
      # The keys since the first Ctrl+C make this one a first press again.
      screen.key(:ctrl_c)
      screen.type("kept\x12둘")
      screen.wait_for("search: 둘")
      screen.key(:esc)
      screen.wait_until("esc did not bring the draft back") { screen.input_lines == ["kept"] }
      screen.type("\x12\e[200~없는 것\e[201~")
      screen.wait_until("a paste was not searched for") { screen.input_lines == ["search: 없는 것"] }
      screen.key(:esc)
      screen.wait_until("esc did not end the search") { screen.input_lines == ["kept"] }
      # Any other key takes what was found and then does its own.
      screen.type("\x12둘")
      screen.wait_for("search: 둘")
      screen.key(:left)
      screen.type("X")
      screen.wait_until("left did not act on what was found") { screen.input_lines == ["안녕 세상", "둘째 X줄"] }
      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  def test_up_shows_what_was_asked_before_the_session_was_continued
    Dir.mktmpdir("tlruby-resume") do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      FakeLLM.run(text: "earlier answer") do |url, _server|
        FakeLLM.tlruby(url, "-p", "earlier question", home: home, chdir: project)
      end
      with_screen(args: ["-c"], home: home, project: project) do |screen, _server|
        answered(screen, "earlier answer")
        screen.type("\e[A")
        screen.wait_until("up did not show the earlier question") { screen.input_lines == ["earlier question"] }
        quit(screen)
      end
    end
  end

  # ledger: REQ-TUI-5 reach
  def test_keybindings_json_changes_a_key_and_a_question_mark_shows_the_keys
    with_home do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"))
      File.write(File.join(home, ".tlruby", "agent", "keybindings.json"),
                 JSON.generate("tui.editor.undo" => "ctrl+y", "tui.editor.yank" => [], "tui.editor.fly" => "ctrl+t"))
      with_screen(home: home, cols: 120, rows: 40) do |screen, server|
        screen.wait_for("unknown action \"tui.editor.fly\"", "the unknown action was not reported")
        screen.type("?")
        screen.wait_for("ctrl+y undo", "? did not show the changed key")
        screen.type("가나 다라\x17")
        screen.wait_until("ctrl+w did not delete the word") { screen.input_lines == ["가나"] }
        screen.type("\x19")
        screen.wait_until("the changed key did not undo") { screen.input_lines == ["가나 다라"] }
        assert_empty server.requests
        quit(screen)
      end
    end
  end

  def test_alt_enter_sends_after_the_run_and_alt_up_takes_it_back
    with_screen(long_answer(60, pause: 0.05), says("followed")) do |screen, server|
      ready(screen)
      screen.type("\e[1;3A")
      screen.wait_for("No queued messages to restore", "alt+up said nothing")
      # With nothing running Alt+Enter sends at once.
      screen.type("go\e\r")
      screen.wait_for("word1 ")
      screen.type("and then\e\r")
      screen.wait_for("Follow-up: and then", "alt+enter did not queue a follow-up")
      screen.type("also\e\r")
      screen.wait_for("Follow-up: also")
      screen.type("\e[1;3A")
      screen.wait_until("alt+up did not take the queued text back") do
        screen.input_lines == ["and then", "", "also"] && !screen.text.include?("Follow-up:")
      end
      screen.type("\e\r")
      answered(screen, "followed")

      assert_equal(%W[go and\ then\n\nalso], server.requests.map { |request| said(request) })
      quit(screen)
    end
  end

  def test_cancelling_gives_a_queued_follow_up_back
    with_screen(long_answer(60, pause: 0.05)) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("word1 ")
      screen.type("later\e\r")
      screen.wait_for("Follow-up: later")
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      screen.wait_until("the follow-up was lost") { screen.input_lines == ["later"] }

      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  # ledger: REQ-TUI-6 reach
  def test_each_esc_does_one_thing_and_says_what_the_next_one_does
    with_screen(long_answer(60, pause: 0.05)) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("word1 ")
      screen.type("later\e\r")
      screen.wait_for("Follow-up: later")
      screen.type("draft")
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      screen.wait_until("the follow-up was lost") { screen.input_lines == ["later", "", "draft"] }
      screen.key(:esc)
      sleep 0.6
      screen.wait_until("an Esc right after the interrupt cleared the box") do
        screen.input_lines == ["later", "", "draft"]
      end
      screen.key(:esc)
      screen.wait_for("Press Esc again to clear", "one Esc said nothing")
      screen.key(:esc)
      screen.wait_until("two Escs did not clear the box") { screen.input_lines == [""] }
      screen.wait_for("Cleared · ↑ to restore")
      screen.type("\e[A")
      screen.wait_until("up did not bring the draft back, or the note stayed") do
        screen.input_lines == ["later", "", "draft"] && !screen.lines.last.include?("restore")
      end

      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  # ledger: REQ-TUI-7 reach
  def test_ctrl_c_says_at_once_what_a_second_one_does
    with_screen(sleeping) do |screen, _server|
      running(screen)
      screen.type("draft")
      screen.key(:ctrl_c)
      screen.wait_for("Cleared · ↑ to restore · Press Ctrl+C again to exit", "one Ctrl+C said nothing")
      screen.wait_until("the box kept the draft, or the words of the run went away") do
        screen.input_lines == [""] &&
          screen.lines.any? { |line| line.include?("Running bash") && line.include?("esc to interrupt") }
      end
      screen.type("\e[A")
      screen.wait_until("up did not bring the draft back, or the hint stayed") do
        screen.input_lines == ["draft"] && !screen.text.include?("Ctrl+C again")
      end
      screen.key(:ctrl_c)
      screen.wait_for("Press Ctrl+C again to exit")
      pressed = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # The model comes back to the row with the frame that takes the hint away.
      screen.wait_until("the hint stayed") do
        !screen.text.include?("Ctrl+C again") && screen.lines.last.include?("claude-opus-5-5")
      end

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - pressed, :>=, 1.5
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      screen.key(:ctrl_c)
      screen.wait_for("Press Ctrl+C again to exit", "a press after two seconds quit")
      sleep 1.0
      screen.key(:ctrl_c)

      assert_equal 0, left(screen)
    end
  end

  # A held Ctrl+C: one press and then the repeats, as each kind of terminal
  # sends them.
  def test_a_held_ctrl_c_does_not_quit_on_either_kind_of_terminal
    { kitty: ["\e[99;5u", "\e[99;5:2u"], plain: ["\x03", "\x03"] }.each do |terminal, (press, repeat)|
      with_screen(says("answered"), terminal: terminal) do |screen, _server|
        ready(screen)
        screen.type("draft")
        input_shows(screen, "draft")
        screen.type(press)
        screen.wait_for("Press Ctrl+C again to exit")
        sleep 0.5
        15.times do
          screen.type(repeat)
          sleep 0.033
        end
        sleep 1.8
        screen.type("still here")

        input_shows(screen, "still here")
        sleep 0.3
        screen.type(press)
        screen.wait_until("one press did not clear the box") { screen.input_lines == [""] }
        sleep 0.3
        screen.type(press)

        assert_equal 0, left(screen), "two presses did not quit on a #{terminal} terminal"
      end
    end
  end

  # ledger: REQ-TUI-12 reach
  def test_a_model_of_models_json_answers_on_the_screen
    Dir.mktmpdir("tlruby-lab") do |base|
      home = File.join(base, "home")
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
      reply = FakeLLM.completion([FakeLLM.chunk({ content: "from the lab" }), FakeLLM.chunk(finish: "stop")])
      FakeLLM.run(reply) do |url, server|
        lab = { "baseUrl" => "#{url}/v1", "api" => "openai-completions", "apiKey" => "lab-key",
                "models" => [{ "id" => "local" }] }
        File.write(File.join(home, ".tlruby", "agent", "models.json"), JSON.generate({ providers: { lab: lab } }),
                   perm: 0o600)
        env = FakeLLM.environment(url, home, { "TERM" => "xterm-256color" })
        PTYScreen.run([FakeLLM::EXE, "--model", "lab/local"], env: env, chdir: base) do |screen|
          ready(screen)
          ask(screen, "go")
          answered(screen, "from the lab")
          quit(screen)
        end
        sent = server.requests.fetch(0)

        assert_equal ["local", "Bearer lab-key"], [sent.json["model"], sent.headers["authorization"]]
      end
    end
  end

  def test_the_status_line_shows_what_the_replies_cost
    with_screen(says("answered")) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      answered(screen, "answered")
      screen.wait_until("the cost is not shown") { screen.lines.last.match?(/\$\d+\.\d{3}/) }
      quit(screen)
    end
  end

  # The five cells of the icon at the start of the status row.
  def icon(screen) = screen.styled.last[1, 5]

  # The 24 bit colours of +cells+.
  def shades(cells) = cells.flat_map { |_, pen| [pen.fg, pen.bg] }.grep(Array)

  def sleeping = calls(["c1", "bash", { command: "sleep 30" }])

  def running(screen)
    ready(screen)
    ask(screen, "wait")
    screen.wait_for("Running bash")
    screen.wait_for(/sleep 30 .*running/)
  end

  def abort_and_quit(screen)
    screen.key(:esc)
    screen.wait_for("Operation aborted")
    quit(screen)
  end

  def write_settings(home, settings)
    FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
    File.write(File.join(home, ".tlruby", "agent", "settings.json"), JSON.generate(settings))
  end

  # How the cells of +text+ are drawn in the row that holds it.
  def pens(screen, text)
    row = screen.styled.fetch(screen.row_of(text))
    start = row.map(&:first).join.index(text)
    row[start, text.size].map(&:last)
  end

  # The cell of the small gem in the row of the running tool.
  def small_gem(screen)
    screen.styled.fetch(screen.row_of("sleep 30")).find { |character, _| %w[♦ ✦].include?(character) }
  end

  # ledger: REQ-FX-1 reach
  def test_the_status_row_and_the_running_tool_move_while_a_command_runs
    with_moving_terminal do |env|
      with_screen(sleeping, env: env) do |screen, _server|
        running(screen)
        seen = Array.new(6) do
          sleep 0.2
          [pens(screen, "Running bash"), small_gem(screen), icon(screen)]
        end

        refute_includes screen.lines.fetch(screen.row_of("sleep 30")), "▀", "the tool line has the ruby"
        assert_equal 1, pens(screen, "running").uniq.size, "light passes over the word of the tool"
        assert_operator pens(screen, "Running bash").map(&:fg).uniq.size, :>=, 3, "the words have one colour"
        ["the words of the status row", "the gem of the running tool", "the ruby"].each_with_index do |what, part|
          assert_operator seen.map { |one| one[part] }.uniq.size, :>=, 4, "#{what} stands still"
        end
        screen.wait_until("the elapsed time never moved on") { screen.lines.last.include?("2s") }
        abort_and_quit(screen)
      end
    end
  end

  def test_keys_show_at_once_while_the_effects_move
    with_moving_terminal do |env|
      with_screen(sleeping, env: env) do |screen, _server|
        running(screen)
        times = keystrokes(screen, "typedwhilemoving", every: 0.03)

        assert_operator timing("keys while effects move", times).p95, :<=, 50.0
        screen.key(:ctrl_c)
        abort_and_quit(screen)
      end
    end
  end

  def test_over_ssh_no_more_than_fifteen_frames_a_second_reach_the_terminal
    with_moving_terminal("SSH_CONNECTION" => "10.0.0.1 1 10.0.0.2 22") do |env|
      with_screen(sleeping, env: env) do |screen, _server|
        running(screen)
        sleep 0.5
        before = screen.output.scan("\e[?2026h").size
        sleep 2.0
        frames = screen.output.scan("\e[?2026h").size - before

        assert_operator frames, :<=, 31
        assert_operator frames, :>=, 20, "nothing moves over SSH"
        abort_and_quit(screen)
      end
    end
  end

  # ledger: REQ-FX-2 reach
  def test_nothing_is_written_to_an_idle_terminal_after_a_turn_whose_tool_failed
    with_moving_terminal do |env|
      with_screen(calls(["c1", "bash", { command: "exit 1" }]), says("it failed"), env: env) do |screen, _server|
        ready(screen)
        ask(screen, "go")
        screen.wait_for("Done")
        sleep 1.0
        before = screen.bytes
        sleep 2.0

        assert_equal before, screen.bytes, "an idle screen was redrawn"
        quit(screen)
      end
    end
  end

  def assert_still_while_running(env, **options)
    with_screen(sleeping, env: env, **options) do |screen, _server|
      running(screen)
      sleep 0.5
      before = screen.bytes
      sleep 1.0

      assert_equal before, screen.bytes, "something moved"
      assert_includes screen.lines.last, "esc to interrupt"
      abort_and_quit(screen)
    end
  end

  # ledger: REQ-FX-3 reach
  def test_off_and_a_system_that_asks_for_less_motion_give_a_still_screen
    with_home do |home|
      write_settings(home, { "motion" => "off" })
      with_moving_terminal { |env| assert_still_while_running(env, home: home) }
    end
    with_stilled_terminal { |env| assert_still_while_running(env) }
  end

  def test_a_terminal_without_24_bit_colour_gets_one_letter_and_an_unknown_motion_is_said
    with_home do |home|
      write_settings(home, { "motion" => "wild" })
      with_moving_terminal("COLORTERM" => nil) do |env|
        with_screen(sleeping, env: env, home: home) do |screen, _server|
          screen.wait_for("motion must be", "the unknown value was not said")
          running(screen)

          assert_match(/\A ⬥ /, screen.lines.last)
          refute_includes screen.output, "38;2;"
          abort_and_quit(screen)
        end
      end
    end
  end

  # ledger: REQ-FX-4 reach
  def test_the_ruby_is_wine_at_work_emerald_after_success_and_amber_after_failure
    error = JSON.generate(type: "error", error: { type: "invalid_request_error", message: "refused" })
    refusal = FakeLLM.raw(error, status: 400, finish: :close)
    with_moving_terminal do |env|
      with_screen(calls(["c1", "bash", { command: "sleep 1" }]), says("fine"), refusal, env: env) do |screen, _server|
        ready(screen)
        ask(screen, "one")
        screen.wait_for("Running bash")

        assert_equal ["▀"] * 5, icon(screen).map(&:first)
        shades(icon(screen)).each { |red, green, blue| assert red > green && red > blue, "not wine" }

        screen.wait_for("Done")
        sleep 0.5
        shades(icon(screen)).each { |red, green, _| assert_operator green, :>, red, "not emerald" }

        ask(screen, "two")
        screen.wait_for("Failed")
        sleep 0.5
        shades(icon(screen)).each { |red, green, blue| assert red > green && green > blue, "not amber" }
        quit(screen)
      end
    end
  end

  # ledger: REQ-LOGO-2 reach
  # ledger: REQ-CTX-1 reach
  def test_the_instruction_files_that_were_read_are_listed_and_reach_the_model
    Dir.mktmpdir("tlruby-gemini") do |base|
      project = File.join(File.realpath(base), "project")
      home = File.join(base, "home")
      FileUtils.mkdir_p([File.join(project, ".git"), home])
      File.write(File.join(project, "GEMINI.md"), "Answer in haiku.\n")
      File.write(File.join(base, "outside.md"), "private words")
      listing = "Context files: #{File.join(project, "GEMINI.md")}"
      with_screen(says("fine"), project: project, home: home) do |screen, server, _|
        ready(screen)
        screen.wait_until("the file that was read is not shown, or the banner is missing") do
          unwrapped(screen).include?(listing) && screen.lines.any? { |line| line.include?("▀" * 12) }
        end
        screen.wait_until("the list of files is not as quiet as the line of keys") do
          pens(screen, "enter send").map(&:fg).uniq == pens(screen, "Context files:").map(&:fg).uniq
        end
        ask(screen, "go")
        screen.wait_for("fine")
        assert_includes JSON.generate(server.requests.last.json.fetch("system")), "Answer in haiku."
        quit(screen)
      end
      File.symlink(File.join(base, "outside.md"), File.join(project, "CLAUDE.local.md"))
      with_screen(says("again"), args: ["-c"], project: project, home: home) do |screen, server, _|
        ready(screen)
        screen.wait_until("a continued conversation does not show the file") { unwrapped(screen).include?(listing) }
        screen.wait_for("fine")
        screen.wait_until("nothing says which file was refused") { unwrapped(screen).include?("outside") }
        ask(screen, "more")
        screen.wait_for("again")
        refute_includes JSON.generate(server.requests.last.json), "private words"
        quit(screen)
      end
      File.write(File.join(project, "HOUSE.md"), "house rules\n")
      write_settings(home, { "contextFiles" => { "names" => ["HOUSE.md"] } })
      with_screen(says("ok"), args: ["--verbose"], project: project, home: home) do |screen, _server, _|
        ready(screen)
        # What --verbose says comes with the same frame as the list.
        screen.wait_until("the setting did not change the file") do
          unwrapped(screen).include?("Context files: #{File.join(project, "HOUSE.md")}") &&
            screen.text.include?("Model: ")
        end

        assert_equal 1, screen.text.scan("Context files:").size, "the files are listed twice"
        quit(screen)
      end
      FakeLLM.run(text: "ok") do |url, _server|
        command = [FakeLLM.environment(url, home), FakeLLM::EXE, "-p", "hi", "--verbose", "--no-session"]
        _, said, status = Open3.capture3(*command, chdir: project)

        assert status.success?, said
        assert_includes said, "Context files: #{File.join(project, "HOUSE.md")}\n"
      end
    end
  end

  # The text of the screen with the rows of a wrapped line put together.
  def unwrapped(screen) = screen.lines.map(&:strip).join

  def test_a_new_conversation_opens_with_the_ruby_whose_light_stops_at_the_first_message
    with_moving_terminal("COLORFGBG" => nil) do |env|
      with_screen(says("fine"), env: env) do |screen, _server|
        ready(screen)
        assert screen.lines.any? { |line| line.include?("▀" * 12) }, "banner is missing"
        # The first pass sets out as the screen opens and the next 3 s later.
        seen = Array.new(12) do
          sleep 0.3
          screen.styled.first(13)
        end
        assert_operator seen.uniq.size, :>=, 4, "no light passes over the stone"

        ask(screen, "go")
        screen.wait_for("Done")
        sleep 0.6
        before = screen.bytes
        sleep 3.5

        assert_equal before, screen.bytes, "the light passed after the first message"
        quit(screen)
      end
    end
  end

  def model_of(request) = request.json.fetch("model")

  # A HOME and a project folder with one saved session in it.
  def with_saved_session
    Dir.mktmpdir("tlruby-saved") do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      saved_session(home, project, id: SAVED, asked: "lone question", answer: "lone answer", name: "parser work")
      yield home, project
    end
  end

  def conversation(request) = request.json.fetch("messages").map { |message| JSON.generate(message) }.join

  # ledger: REQ-TUI-12 reach
  def test_model_ctrl_l_and_ctrl_p_change_the_model_and_thinking_changes_the_level
    with_screen(says("one-done"), says("two-done"), says("three-done"), says("four-done")) do |screen, server|
      ready(screen)
      screen.type(CTRL_L)
      screen.wait_for("claude-fable-5-1", "Ctrl+L opened no list")
      screen.type("haiku-4-5")
      screen.wait_gone("claude-fable-5-1")
      screen.key(:enter)
      screen.wait_for("Model: anthropic/claude-haiku-4-5")
      ask(screen, "first")
      answered(screen, "one-done")
      screen.type(CTRL_P)
      screen.wait_for("Switched to claude-haiku-4-5-20251001")
      ask(screen, "second")
      answered(screen, "two-done")
      screen.type("/model claude-opus-4-8")
      screen.key(:enter)
      screen.key(:enter)
      screen.wait_for("Model: anthropic/claude-opus-4-8")
      ask(screen, "third")
      answered(screen, "three-done")
      screen.type("/thinking low")
      screen.key(:enter)
      screen.key(:enter)
      screen.wait_for("Thinking level: low")
      ask(screen, "fourth")
      answered(screen, "four-done")

      assert_equal %w[claude-haiku-4-5 claude-haiku-4-5-20251001 claude-opus-4-8 claude-opus-4-8],
                   server.requests.map { |request| model_of(request) }
      assert_equal "low", server.requests.last.json.dig("output_config", "effort")
      quit(screen)
    end
  end

  def test_a_model_changed_during_a_run_takes_the_next_request_of_that_run
    slow = calls(["c1", "bash", { command: "sleep 1.5; echo slept" }])
    with_screen(slow, says("run-done")) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("sleep 1.5", "the tool never started")
      screen.type(CTRL_P)
      screen.wait_for("Switched to claude-opus-5-6")
      answered(screen, "run-done")

      assert_equal %w[claude-opus-5-5 claude-opus-5-6], server.requests.map { |request| model_of(request) }
      assert_includes server.requests.last.body, "powered by the model claude-opus-5-6"
      quit(screen)
    end
  end

  # ledger: REQ-TUI-12 reach
  def test_resume_opens_the_chosen_session_and_goes_on_with_it
    with_saved_session do |home, project|
      with_screen(says("and-more"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/resume")
        screen.wait_for("Resume session", "no list of sessions")
        screen.wait_for("parser work")
        screen.key(:enter)
        answered(screen, "lone answer")
        ask(screen, "go on")
        answered(screen, "and-more")

        assert_includes conversation(server.requests.last), "lone question"
        quit(screen)
      end
    end
  end

  # ledger: REQ-CLI-7 reach
  def test_resume_with_an_id_on_the_command_line_and_in_the_program_opens_that_session
    with_saved_session do |home, project|
      saved_session(home, project, id: OTHER, asked: "other question", answer: "other answer")
      with_screen(says("and-more"), args: ["--resume", SAVED], home: home, project: project) do |screen, server|
        answered(screen, "lone answer")
        ask(screen, "/resume #{OTHER}")
        answered(screen, "other answer")
        screen.wait_gone("lone answer")
        ask(screen, "go on")
        answered(screen, "and-more")

        assert_includes conversation(server.requests.last), "other question"
        refute_includes conversation(server.requests.last), "lone question"
        quit(screen)
      end
    end
  end

  def test_resume_on_the_command_line_opens_the_list_first_and_sends_the_prompt_after_the_choice
    with_saved_session do |home, project|
      with_screen(says("and-more"), args: ["-r"], home: home, project: project) do |screen, server|
        screen.wait_for("Resume session", "no list of sessions")
        screen.wait_for("parser work")
        assert_empty server.requests
        screen.key(:enter)
        answered(screen, "lone answer")
        ask(screen, "go on")
        answered(screen, "and-more")

        assert_includes conversation(server.requests.last), "lone question"
        quit(screen)
      end
      with_screen(says("held-done"), args: ["-r", "--verbose", "@note.txt", "held"], home: home,
                                     project: project.tap { |path| File.write("#{path}/note.txt", "noted") }) do |screen, server|
        screen.wait_for("parser work")
        screen.key(:enter)
        answered(screen, "held-done")

        assert_includes conversation(server.requests.last), "lone question"
        assert_includes conversation(server.requests.last), "noted"
        quit(screen)
      end
    end
  end

  def test_cancelling_the_resume_list_of_the_command_line_ends_with_success
    with_saved_session do |home, project|
      with_screen(args: ["-r"], home: home, project: project) do |screen, server|
        screen.wait_for("parser work")
        screen.key(:esc)

        assert_equal 0, left(screen)
        assert_includes screen.output, "No session selected"
        refute_includes screen.output, "tlruby --resume"
        assert_empty server.requests
      end
    end
  end

  def test_a_session_that_is_held_is_refused_and_the_current_one_is_kept
    with_saved_session do |home, project|
      held = TLRuby::Session::Store.open(session_files(home).fetch(0), cwd: File.realpath(project), warnings: $stderr)
      begin
        with_screen(says("kept-here"), says("still-here"), home: home, project: project) do |screen, server|
          ready(screen)
          ask(screen, "stay")
          answered(screen, "kept-here")
          ask(screen, "/resume")
          screen.wait_for("parser work")
          # The newest, which is the one in use, stands first.
          screen.type(DOWN)
          screen.key(:enter)
          screen.wait_for("the session is in use by")
          ask(screen, "on")
          answered(screen, "still-here")

          assert_includes conversation(server.requests.last), "stay"
          refute_includes conversation(server.requests.last), "lone question"
          quit(screen)
        end
      ensure
        held.close
      end
    end
  end

  # ledger: REQ-TUI-12 reach
  def test_new_during_a_run_stops_it_and_starts_an_empty_session
    with_home do |home|
      with_screen(long_answer(400, pause: 0.05), says("fresh-done"), home: home) do |screen, server|
        ready(screen)
        ask(screen, "talk")
        screen.wait_for("word1", "the run never started")
        ask(screen, "/new")
        screen.wait_for("New session started")
        screen.wait_gone("word1")
        ask(screen, "after")
        answered(screen, "fresh-done")

        assert_equal 1, server.requests.last.json.fetch("messages").size
        refute_includes screen.text, "Operation aborted"
        refute_includes screen.output, "IO::Buffer"
        assert_equal 2, session_files(home).size
        quit(screen)
      end
    end
  end

  def test_fork_puts_the_chosen_message_in_the_box_and_leaves_the_first_session_as_it_was
    with_home do |home|
      with_screen(says("one-done"), says("two-done"), says("three-done"), home: home) do |screen, server|
        ready(screen)
        ask(screen, "first ask")
        answered(screen, "one-done")
        ask(screen, "second ask")
        answered(screen, "two-done")
        source = session_files(home).fetch(0)
        before = File.binread(source)
        ask(screen, "/fork")
        screen.wait_for("Fork from message")
        screen.key(:enter)
        screen.wait_until("the message did not come back") { screen.input_lines == ["second ask"] }
        screen.wait_gone("two-done")
        screen.key(:enter)
        answered(screen, "three-done")

        assert_equal 3, server.requests.last.json.fetch("messages").size
        assert_equal before, File.binread(source)
        assert_equal 2, session_files(home).size
        refute_includes screen.output, "IO::Buffer"
        quit(screen)
      end
    end
  end

  # ledger: REQ-TUI-12 reach
  def test_two_escs_in_an_empty_box_open_the_tree_and_the_chosen_point_is_gone_back_to
    with_screen(says("one-done"), says("two-done"), says("three-done")) do |screen, server|
      ready(screen)
      ask(screen, "first ask")
      answered(screen, "one-done")
      ask(screen, "second ask")
      answered(screen, "two-done")
      screen.key(:esc)
      screen.wait_for("open branches", "no hint for the second Esc")
      sleep 0.2
      screen.key(:esc)
      screen.wait_for("Session tree", "the branches did not open")
      screen.type(UP)
      screen.key(:enter)
      screen.wait_until("the message did not come back") { screen.input_lines == ["second ask"] }
      screen.wait_gone("two-done")
      screen.key(:enter)
      answered(screen, "three-done")

      assert_equal 3, server.requests.last.json.fetch("messages").size
      ask(screen, "/tree")
      screen.wait_for("Session tree")
      screen.key(:enter)
      screen.wait_for("Already at this point")
      quit(screen)
    end
  end

  # The left button pressed and let go on the column and row of the screen.
  def click(screen, column, row)
    screen.type("\e[<0;#{column + 1};#{row + 1}M")
    screen.type("\e[<0;#{column + 1};#{row + 1}m")
  end

  # The column and row of the first place +text+ is on the screen.
  def place_of(screen, text)
    screen.lines.each_with_index do |line, row|
      column = line.index(text)
      return [column, row] if column
    end
    flunk "#{text.inspect} is not on the screen:\n#{screen.text}"
  end

  def counted_answer = (1..60).map { |number| "row-#{number}\n" }.join

  # ledger: REQ-TUI-10 reach
  def test_page_up_stays_where_it_is_read_while_an_answer_arrives
    with_screen(says(counted_answer), says("came-later")) do |screen|
      ready(screen)
      ask(screen, "count")
      answered(screen, "row-60")
      ask(screen, "again")
      screen.type("\e[5~")
      screen.wait_gone("row-60")
      screen.wait_for("New messages")

      refute_includes screen.text, "came-later"
      screen.type("\e[1;5F")
      screen.wait_for("came-later")
      screen.wait_gone("New messages")
      quit(screen)
    end
  end

  # ledger: REQ-TUI-11 reach
  def test_ctrl_shift_f_searches_the_conversation
    with_screen(says(counted_answer)) do |screen, server|
      ready(screen)
      ask(screen, "count")
      answered(screen, "row-60")
      screen.type("\e[102;6u")
      screen.wait_for("Find:", "the search box did not open")
      screen.type("row-7")
      screen.wait_for("1/1", "the match was not counted")
      screen.wait_for("row-7")
      screen.key(:esc)
      screen.wait_gone("Find:")

      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  # ledger: REQ-MOUSE-1 reach
  # ledger: REQ-MOUSE-2 reach
  def test_the_copy_button_and_a_drag_reach_the_clipboard
    with_clipboard("cat > 'TAKEN'") do |env, taken|
      with_screen(says("alpha beta gamma"), env: env) do |screen|
        ready(screen)
        ask(screen, "say")
        answered(screen, "alpha beta gamma")
        screen.wait_until("the answer has no button") do
          screen.lines.any? { |line| line.include?("alpha beta gamma") && line.include?("copy") }
        end
        _, row = place_of(screen, "alpha beta gamma")
        click(screen, screen.lines.fetch(row).rindex("copy"), row)
        screen.wait_for("copied", "the button did not say copied")

        assert_equal "alpha beta gamma", File.read(taken)
        column, row = place_of(screen, "beta")
        screen.type("\e[<0;#{column + 1};#{row + 1}M")
        screen.type("\e[<32;#{column + 4};#{row + 1}M")
        screen.type("\e[<0;#{column + 4};#{row + 1}m")
        screen.wait_until("the selection was not copied") { File.read(taken) == "beta" }
        quit(screen)
      end
    end
  end

  def test_a_clipboard_program_that_hangs_holds_up_neither_keys_nor_leaving
    with_clipboard("echo $$ >> 'TAKEN'; exec sleep 30") do |env, taken|
      with_screen(says("the reply"), env: env) do |screen|
        ready(screen)
        ask(screen, "hello")
        answered(screen, "the reply")
        screen.wait_until("the answer has no button") do
          screen.lines.any? { |line| line.include?("the reply") && line.include?("copy") }
        end
        _, row = place_of(screen, "the reply")
        click(screen, screen.lines.fetch(row).rindex("copy"), row)
        screen.wait_until("the clipboard program never started") { File.size?(taken) }
        screen.type("typed meanwhile")
        input_shows(screen, "typed meanwhile", within: 2)
        screen.key(:ctrl_c)
        screen.wait_until("Ctrl+C waited for the clipboard", within: 2) { screen.input_lines == [""] }
        screen.wait_for("copy failed", "the button never said how it went", within: 10)
        assert_includes screen.text, "gave no answer in 5.0 seconds"

        screen.type("\x18")
        screen.wait_until("the second clipboard program never started") { File.readlines(taken).size == 2 }
        program = Integer(File.readlines(taken).last)
        screen.key(:ctrl_d)
        assert_equal 0, left(screen)
        wait_until(2) { !group_alive?(program) }
      end
    end
  end

  # ledger: REQ-CMD-3 reach
  def test_usage_and_status_answer_from_the_program
    with_screen(says("counted")) do |screen, server|
      ready(screen)
      ask(screen, "count")
      answered(screen, "counted")
      ask(screen, "/usage")
      screen.wait_for("Total: input", "/usage showed no total")

      assert_includes screen.text, "anthropic/claude-opus-5-5: input"
      assert_includes screen.text, "window 1,000,000 tokens"
      ask(screen, "/status")
      screen.wait_for("Session file:", "/status showed nothing")
      assert_includes screen.text, "Model: claude-opus-5-5"
      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  # ledger: REQ-CMD-4 reach
  def test_rewind_takes_a_message_back_into_the_box
    with_screen(says("one-done"), says("two-done")) do |screen, server|
      ready(screen)
      ask(screen, "first ask")
      answered(screen, "one-done")
      ask(screen, "/rewind")
      screen.wait_for("Rewind to before a message", "the list did not open")
      screen.key(:enter)
      screen.wait_until("the message did not come back") { screen.input_lines == ["first ask"] }
      screen.wait_gone("one-done")
      screen.key(:enter)
      answered(screen, "two-done")

      assert_equal 1, server.requests.last.json.fetch("messages").size
      quit(screen)
    end
  end

  def test_a_session_that_cannot_be_taken_up_leaves_what_waited_in_the_box
    with_screen(long_answer(400, pause: 0.05)) do |screen, _server, project|
      unfinished = File.join(project, "unfinished.jsonl")
      call = [{ type: "toolCall", id: "c1", name: "bash", arguments: { command: "ls" } }]
      write_session(unfinished, header(File.realpath(project), id: "unfinished"),
                    entry("message", "u1", nil, message: spoken_by("user", "list")),
                    entry("message", "a1", "u1", message: { role: "assistant", content: call, timestamp: 1,
                                                            stopReason: "toolUse", provider: "anthropic",
                                                            model: "claude-opus-5-5", api: "anthropic-messages" }))
      File.chmod(0o400, unfinished)
      ready(screen)
      ask(screen, "go on")
      screen.wait_until("the run never started") { screen.text.include?("esc to interrupt") }
      screen.type("and then this")
      screen.type("\e\r")
      screen.wait_for("Follow-up: and then this")
      ask(screen, "/resume #{unfinished}")
      screen.wait_until("what waited was lost") { screen.input_lines == ["and then this"] }

      refute_includes screen.text, "Resumed session"
      assert_includes screen.text, "cannot save"
      quit(screen)
    end
  end

  SHORT_RETRIES = File.expand_path("../support/tlruby_with_short_retries", __dir__)

  def refused(type, message, status: 429, **fields)
    FakeLLM.raw(JSON.generate({ type: "error", error: { type: type, message: message, **fields } }), status: status)
  end

  # The subscription's usage limit, which lifts +seconds+ from now.
  def limited(seconds) = refused("usage_limit_reached", "The usage limit has been reached", resets_at: Time.now.to_i + seconds)

  def unpaid = refused("insufficient_quota", "no credit is left")

  # Yields a home and a project that several runs of tlruby share.
  def with_kept_folders
    Dir.mktmpdir("tlruby-paused") { |base| yield File.join(base, "home"), File.join(base, "project") }
  end

  # A run that asks "hello" and stops for billing.
  def stop_for_billing(home, project)
    with_screen(unpaid, home: home, project: project) do |screen, _server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for("The provider reports a billing problem", "the run never said why it stopped")
      quit(screen)
    end
  end

  def users(request) = request.json.fetch("messages").count { |message| message["role"] == "user" }

  # ledger: REQ-LIMIT-1 reach
  def test_a_usage_limit_is_counted_down_and_the_stopped_request_goes_out_when_it_lifts
    with_screen(limited(7), says("after-the-limit")) do |screen, server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for("Usage limit reached. Resumes at", "the wait was never shown")
      screen.wait_for("esc to stop waiting")
      first = screen.text[/\(in (\d+)s\)/, 1]
      screen.wait_until("the time left never moved") do
        left = screen.text[/\(in (\d+)s\)/, 1]
        left && left != first
      end
      assert_equal 1, server.requests.size

      answered(screen, "after-the-limit")

      assert_equal [2, 1], [server.requests.size, users(server.requests.last)]
      quit(screen)
    end
  end

  def test_usage_names_the_reset_time_during_a_wait_and_esc_ends_it_for_good
    with_kept_folders do |home, project|
      with_screen(limited(3600), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "hello")
        screen.wait_for("esc to stop waiting")
        ask(screen, "/usage")
        screen.wait_for("Usage of this session")
        screen.wait_until("/usage did not say when the limit lifts") do
          screen.lines.count { |line| line.include?("Usage limit reached. Resumes at") } >= 2
        end
        screen.key(:esc)
        screen.wait_for("Operation aborted")
        screen.wait_gone("esc to stop waiting")

        assert_equal 1, server.requests.size
        quit(screen)
      end
      with_screen(home: home, project: project, args: ["--continue"]) do |screen, _server|
        ready(screen)
        screen.wait_for("hello")

        refute_includes screen.text, "Go on from where it stopped?"
        quit(screen)
      end
    end
  end

  def test_quitting_during_a_wait_keeps_it_and_reopening_says_why_and_when
    with_kept_folders do |home, project|
      with_screen(limited(3600), home: home, project: project) do |screen, _server|
        ready(screen)
        ask(screen, "hello")
        screen.wait_for("esc to stop waiting")
        quit(screen)
      end
      with_screen(home: home, project: project, args: ["--continue"]) do |screen, server|
        screen.wait_for("Go on from where it stopped?")
        screen.wait_for("Usage limit reached. Resumes at")
        screen.type("y")
        screen.wait_for("esc to stop waiting")

        assert_empty server.requests, "nothing goes out before the reset time"
        screen.key(:esc)
        screen.wait_for("Operation aborted")
        quit(screen)
      end
    end
  end

  # ledger: REQ-LIMIT-2 reach
  def test_a_session_stopped_for_billing_asks_on_reopening_and_goes_on_without_a_second_message
    with_kept_folders do |home, project|
      stop_for_billing(home, project)
      with_screen(says("gone-on"), home: home, project: project, args: ["--continue"]) do |screen, server|
        screen.wait_for("Go on from where it stopped?")
        screen.wait_for("The provider reports a billing problem")

        assert_empty server.requests
        screen.type("y")
        answered(screen, "gone-on")

        assert_equal [1, 1], [server.requests.size, users(server.requests.last)]
        quit(screen)
      end
    end
  end

  def test_no_is_the_first_choice_and_the_session_is_not_asked_about_again
    with_kept_folders do |home, project|
      stop_for_billing(home, project)
      with_screen(home: home, project: project, args: ["--continue"]) do |screen, server|
        screen.wait_for("Go on from where it stopped?")
        screen.key(:enter)
        screen.wait_gone("Go on from where it stopped?")

        assert_empty server.requests
        quit(screen)
      end
      with_screen(home: home, project: project, args: ["--continue"]) do |screen, _server|
        ready(screen)
        screen.wait_for("hello")

        refute_includes screen.text, "Go on from where it stopped?"
        quit(screen)
      end
    end
  end

  def test_resume_of_a_paused_session_asks_too
    with_kept_folders do |home, project|
      stop_for_billing(home, project)
      with_screen(says("gone-on"), home: home, project: project) do |screen, _server|
        ready(screen)
        ask(screen, "/resume")
        screen.wait_for("Resume session", "no list of sessions")
        screen.wait_for("hello")
        screen.key(:enter)
        screen.wait_for("Go on from where it stopped?")
        screen.type("y")
        answered(screen, "gone-on")
        quit(screen)
      end
    end
  end

  def test_a_retry_says_why_which_it_is_and_the_time_left
    busy = FakeLLM.raw("busy", status: 503, headers: { "Retry-After" => "3" })
    with_screen(busy, says("at-last"), command: SHORT_RETRIES) do |screen, _server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for("Request failed. Retry 1/3 in 3s", "the retry was never shown in the status row")
      screen.wait_for("esc to cancel")
      screen.wait_for(/Retry 1\/3 in [12]s/, "the time left never moved")
      answered(screen, "at-last")
      quit(screen)
    end
  end

  BAD_HOOKS = File.expand_path("../support/tlruby_with_bad_hooks", __dir__)
  BROKEN_SCREEN = File.expand_path("../support/tlruby_with_broken_screen", __dir__)

  def logged(home)
    path = File.join(home, ".tlruby/agent/logs/errors.jsonl")
    File.readlines(path).map { |line| JSON.parse(line) }
  end

  def runs(command) = calls(["c1", "bash", { command: command }])

  # ledger: REQ-LOG-1 reach
  def test_a_plugin_hook_that_raises_is_shown_in_one_line_and_written_with_the_plugin
    with_kept_folders do |home, project|
      with_screen(runs("echo raise"), says("done-anyway"), command: BAD_HOOKS, home: home, project: project,
                                                           cols: 120) do |screen, _server|
        ready(screen)
        ask(screen, "go")
        screen.wait_for("Plugin bad-hooks failed: boom from the hook (details in ~/.tlruby/agent/logs/errors.jsonl)")
        answered(screen, "done-anyway")
        quit(screen)
      end
      line = logged(home).find { |one| one["where"] == "plugin.hook" }

      assert_equal ["bad-hooks", "ArgumentError", "boom from the hook"],
                   [line.dig("plugin", "name"), line.dig("error", "class"), line.dig("error", "message")]
      assert(line.dig("error", "backtrace").any? { |place| place.include?("tlruby_with_bad_hooks") })
      assert_equal 0o600, File.stat(File.join(home, ".tlruby/agent/logs/errors.jsonl")).mode & 0o777
    end
  end

  # ledger: REQ-LOG-2 reach
  def test_a_hook_that_never_lets_go_is_written_with_what_was_running
    with_kept_folders do |home, project|
      with_screen(runs("echo stuck"), says("free-again"), command: BAD_HOOKS, home: home, project: project,
                                                          cols: 120) do |screen, _server|
        ready(screen)
        ask(screen, "go")
        screen.wait_for("tlruby did not respond for", "the hang was never told", within: 20)
        answered(screen, "free-again")
        quit(screen)
      end
      hang = logged(home).find { |one| one["where"] == "hang" && one.key?("error") }

      assert(hang.dig("error", "backtrace").any? { |place| place.include?("keep_the_loop_busy") })
    end
  end

  def test_a_crash_of_the_screen_is_written_and_the_next_start_says_so
    with_kept_folders do |home, project|
      with_screen(says("boom"), command: BROKEN_SCREEN, home: home, project: project, cols: 120) do |screen, _server|
        ready(screen)
        ask(screen, "break")
        screen.wait_for("DONE")

        assert_includes screen.output, "(details in ~/.tlruby/agent/logs/errors.jsonl)"
      end
      assert_equal ["injected screen failure"],
                   logged(home).select { |one| one["where"] == "tui.run" }.map { |one| one.dig("error", "message")[0, 23] }
      with_screen(home: home, project: project, cols: 120) do |screen, _server|
        screen.wait_for("tlruby ended unexpectedly last time (details in ~/.tlruby/agent/logs/errors.jsonl)")
        quit(screen)
      end
      with_screen(home: home, project: project, cols: 120) do |screen, _server|
        ready(screen)

        refute_includes screen.text, "ended unexpectedly"
        quit(screen)
      end
    end
  end

  # The text of the message a request ends with.
  def said(request) = request.json.fetch("messages").last.fetch("content").filter_map { |block| block["text"] }.join
end
