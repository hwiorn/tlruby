# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/session/store"
require "tlruby/tui/escape"
require "support/approved_operations"
require "support/saved_sessions"
require "support/system_motion"
require "support/terminal_env"
require "support/tui_session"

# exe/tlruby from start to end: in a pseudo terminal, against the fake model
# server.
class TUIEndToEndTest < Minitest::Test
  include SystemMotion
  include TUISession
  include SavedSessions
  include TerminalEnv
  include ApprovedOperations

  SAVED = "0199cccc-3333-7000-8000-000000000003"
  OTHER = "0188bbbb-2222-7000-8000-000000000002"
  UP = "\e[A"
  DOWN = "\e[B"
  CTRL_L = "\x0C"
  CTRL_P = "\x10"

  NOTICE = "without asking for approval"

  def with_home
    ScreenFolder.make { |home| yield home }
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
        allow_once(screen, command.last.fetch(:command))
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
               asking: [*asking, "go", "Approve this call?"] }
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

      assert_time(timing("keystroke during an answer", keystrokes(screen, "typed-while-it-came")).p95, :<=, 50.0)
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
    # Tall enough for the permission question to show the whole command.
    with_screen(calls(["c1", "bash", { command: ON_THE_TERMINAL }]), says("kept out"), rows: 40) do |screen, server|
      ready(screen)
      ask(screen, "try the terminal")
      allow_once(screen, ON_THE_TERMINAL)
      answered(screen, "kept out")

      assert_kept_from_the_terminal(screen, server)
      quit(screen)
    end
  end

  def test_a_command_of_print_mode_can_neither_write_to_nor_read_from_the_terminal
    replies = [calls(["c1", "bash", { command: ON_THE_TERMINAL }]), says("kept out")]
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, project])
      # Print mode cannot ask, so this one command is allowed beforehand.
      approve_operation(home, project, "bash", { command: ON_THE_TERMINAL })
      with_screen(*replies, args: ["-p", "try the terminal"], home: home, project: project) do |screen, server|
        screen.wait_for("DONE", "print mode never ended")

        assert_includes screen.text, "kept out"
        assert_kept_from_the_terminal(screen, server)
      end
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
        screen.wait_until("the tool never showed") { status_row(screen).include?(call.first) }
        # Long enough for the file to be read, and much less than a resize takes.
        sleep 0.1
        assert_includes status_row(screen), call.first, "the image was resized before esc could be pressed"
        timed do
          screen.key(:esc)
          screen.wait_until("esc did not return the screen") { !status_row(screen).include?("esc") }
        end.tap do
          # What was asked comes back into the box.
          input_shows(screen, "look #{round}")
          screen.key(:ctrl_c)
        end
      end
      ask(screen, "go on")
      answered(screen, "back again")

      assert_time(timing("esc while #{call.first} brings a large image", times).worst, :<=, 100.0)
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
    command = "trap '' TERM; echo $$ > pid; sleep 30"
    with_screen(calls(["c1", "bash", { command: command }])) do |screen, _server, project|
      ready(screen)
      ask(screen, "wait")
      allow_once(screen, command)
      group = command_started(File.join(project, "pid"))
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      quit(screen)

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + patient(0.3)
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
        allow_once(screen, "echo $$ > pid#{round}; sleep 30")
        group =command_started(File.join(project, "pid#{round}"))
        screen.wait_until("the run never showed") { status_row(screen).include?("esc") }
        timed do
          screen.key(:esc)
          screen.wait_until("esc did not stop the run") do
            !group_alive?(group) && !status_row(screen).include?("esc") && screen.text.include?("Operation aborted")
          end
        end
      end
      ask(screen, "go on")
      answered(screen, "back again")

      assert_time(timing("esc to stopped", times).median, :<=, 100.0)
      results = server.requests.last.json.fetch("messages").flat_map { |message| message.fetch("content") }
                      .select { |block| block["type"] == "tool_result" }
      assert_equal rounds, results.size
      quit(screen)
    end
  end

  # ledger: REQ-TUI-4 reach
  # ledger: REQ-FUZZY-1 reach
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
      screen.wait_for("Search history", "ctrl+r did not open the list")
      # Letters that are apart in what was asked before, on one row of the list.
      screen.type("녕둘")
      screen.wait_for("→ 안녕 세상 ⏎ 둘째 줄", "the search found nothing")
      screen.key(:enter)
      screen.wait_until("enter did not take what was found") { screen.input_lines == ["안녕 세상", "둘째 줄"] }
      # The keys since the first Ctrl+C make this one a first press again.
      screen.key(:ctrl_c)
      screen.type("kept\x12둘")
      screen.wait_for("> 둘")
      screen.key(:esc)
      screen.wait_until("esc did not bring the draft back") { screen.input_lines == ["kept"] }
      screen.type("\x12\e[200~없는 것\e[201~")
      screen.wait_for("> 없는 것", "a paste was not searched for")
      screen.wait_for("No matches")
      screen.key(:esc)
      screen.wait_until("esc did not close the list") { screen.input_lines == ["kept"] }
      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  def test_up_shows_what_was_asked_before_the_session_was_continued
    ScreenFolder.make do |base|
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
        close_window(screen)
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
      screen.wait_for(/^ and then(?: · esc to edit|\s*$)/, "alt+enter did not queue a follow-up")
      screen.type("also\e\r")
      screen.wait_for(/^ also(?: · esc to edit|\s*$)/)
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

  def test_cancelling_sends_a_queued_follow_up_at_once
    with_screen(long_answer(60, pause: 0.05), says("the follow-up answered")) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("word1 ")
      screen.type("later\e\r")
      screen.wait_for(/^ later(?: · esc to edit|\s*$)/)
      screen.key(:esc)
      answered(screen, "the follow-up answered")

      assert_equal 2, server.requests.size
      assert_includes JSON.generate(server.requests.last.json.fetch("messages")), "later"
      screen.wait_until("the message came back as well") { screen.input_lines == [""] }
      quit(screen)
    end
  end

  # ledger: REQ-TUI-6 reach
  def test_each_esc_does_one_thing_and_says_what_the_next_one_does
    with_screen(long_answer(60, pause: 0.05), says("the follow-up answered")) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("word1 ")
      screen.type("later\e\r")
      screen.wait_for(/^ later(?: · esc to edit|\s*$)/)
      screen.type("draft")
      screen.key(:esc)
      # The first ends the answer for what waits, and leaves the draft alone.
      answered(screen, "the follow-up answered")
      screen.wait_until("the draft was lost") { screen.input_lines == ["draft"] }
      sleep patient(0.6)
      screen.key(:esc)
      screen.wait_for("Press Esc again to clear", "one Esc said nothing")
      screen.key(:esc)
      screen.wait_until("two Escs did not clear the box") { screen.input_lines == [""] }
      screen.wait_for("Cleared · ↑ to restore")
      screen.type("\e[A")
      screen.wait_until("up did not bring the draft back, or the note stayed") do
        screen.input_lines == ["draft"] && !status_row(screen).include?("restore")
      end

      assert_equal 2, server.requests.size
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
      # The first leaves the history, as Esc does there.
      screen.key(:ctrl_c)
      screen.wait_until("the history stayed open") { screen.input_lines == [""] }
      pressed = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      screen.key(:ctrl_c)
      screen.wait_for("Press Ctrl+C again to exit")
      # The model comes back to the row with the frame that takes the hint away.
      screen.wait_until("the hint stayed") do
        !screen.text.include?("Ctrl+C again") && status_row(screen).include?("Opus 5.5")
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

  # A process that is stopped reads nothing, as one that is busy: both presses
  # wait in the terminal and are read together.
  def test_two_ctrl_cs_of_a_plain_terminal_that_waited_to_be_read_quit
    with_screen(says("answered"), terminal: :plain) do |screen, _server|
      ready(screen)
      screen.type("draft")
      input_shows(screen, "draft")
      pid = screen.command_pid
      Process.kill(:STOP, pid)
      begin
        screen.type("\x03\x03")
        sleep 0.3
      ensure
        Process.kill(:CONT, pid)
      end

      assert_equal 0, left(screen), "two presses that waited did not quit"
    end
  end

  # A held Ctrl+C: one press and then the repeats, as each kind of terminal
  # sends them.
  def test_a_held_ctrl_c_does_not_quit_on_either_kind_of_terminal
    { kitty: ["\e[99;5u", "\e[99;5:2u"], plain: ["\x03", "\x03"] }.each do |terminal, (press, repeat)|
      # A plain terminal tells a held key by how soon it repeats: within a tenth
      # of a second, which a busy machine does not keep.
      next if terminal == :plain && !speed_judged?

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
    ScreenFolder.make do |base|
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
    with_home do |home|
      # The plain line, which says thousandths of a dollar.
      settings = File.join(home, ".tlruby", "agent", "settings.json")
      FileUtils.mkdir_p(File.dirname(settings))
      File.write(settings, JSON.generate("statusArea" => { "enabled" => false }))
      with_screen(says("answered"), home: home) do |screen, _server|
        ready(screen)
        ask(screen, "go")
        answered(screen, "answered")
        screen.wait_until("the cost is not shown") { screen.lines.last.match?(/\$\d+\.\d{3}/) }
        quit(screen)
      end
    end
  end

  # The status row. The second row of the status area stands under it.
  def status_row(screen) = screen.lines[-2]

  # The five cells of the icon at the start of the status row.
  def icon(screen) = screen.styled[-2][1, 5]

  # The 24 bit colours of +cells+.
  def shades(cells) = cells.flat_map { |_, pen| [pen.fg, pen.bg] }.grep(Array)

  def sleeping = calls(["c1", "bash", { command: "sleep 30" }])

  def running(screen)
    ready(screen)
    ask(screen, "wait")
    allow_once(screen, "sleep 30")
    screen.wait_for("Running bash")
    screen.wait_for(/ run .*sleep 30/)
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
    screen.styled.fetch(screen.row_of("sleep 30")).find { |character, _| %w[◆ ✦].include?(character) }
  end

  # ledger: REQ-FX-1 reach
  def test_the_status_row_and_the_running_tool_move_while_a_command_runs
    with_moving_terminal do |env|
      with_screen(sleeping, env: env) do |screen, _server|
        running(screen)
        seen = []
        moved = -> { (0..2).all? { |part| seen.map { |one| one[part] }.uniq.size >= 4 } }
        # Six looks, and more on a slow machine, which draws less often.
        patient(6).times do
          sleep 0.2
          seen << [pens(screen, "Running bash"), small_gem(screen), icon(screen)]
          break if seen.size >= 6 && moved.call
        end

        refute_includes screen.lines.fetch(screen.row_of("sleep 30")), "▀", "the tool line has the ruby"
        assert_equal 1, pens(screen, "run").uniq.size, "light passes over the word of the tool"
        assert_operator pens(screen, "Running bash").map(&:fg).uniq.size, :>=, 3, "the words have one colour"
        ["the words of the status row", "the gem of the running tool", "the ruby"].each_with_index do |what, part|
          assert_operator seen.map { |one| one[part] }.uniq.size, :>=, 4, "#{what} stands still"
        end
        screen.wait_until("the elapsed time never moved on") { status_row(screen).match?(/(?:[2-9]|\d\d)s\b/) }
        abort_and_quit(screen)
      end
    end
  end

  def test_keys_show_at_once_while_the_effects_move
    with_moving_terminal do |env|
      with_screen(sleeping, env: env) do |screen, _server|
        running(screen)
        times = keystrokes(screen, "typedwhilemoving", every: 0.03)

        assert_time(timing("keys while effects move", times).p95, :<=, 50.0)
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
        assert_operator frames, :>=, 14, "nothing moves over SSH"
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
        allow_once(screen, "exit 1")
        screen.wait_for("Done")
        sleep patient(1.0)
        before = screen.bytes
        sleep 2.0

        # The seconds of the command are told, and nothing else moves.
      assert_operator screen.bytes - before, :<, 400, "an idle screen was redrawn"
        quit(screen)
      end
    end
  end

  def assert_still_while_running(env, **options)
    with_screen(sleeping, env: env, **options) do |screen, _server|
      running(screen)
      sleep patient(0.5)
      before = screen.bytes
      sleep 1.0

      # The seconds of the command are told, and nothing else moves.
      assert_operator screen.bytes - before, :<, 400, "something moved"
      assert_includes status_row(screen), "esc to interrupt"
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

          assert_match(/\A ⬥ /, status_row(screen))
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
        allow_once(screen, "sleep 1")
        screen.wait_for("Running bash")

        assert_equal ["▀"] * 5, icon(screen).map(&:first)
        shades(icon(screen)).each { |red, green, blue| assert red > green && red > blue, "not wine" }

        screen.wait_for("Done")
        sleep patient(0.5)
        shades(icon(screen)).each { |red, green, _| assert_operator green, :>, red, "not emerald" }

        ask(screen, "two")
        screen.wait_for("Failed")
        sleep patient(0.5)
        shades(icon(screen)).each { |red, green, blue| assert red > green && green > blue, "not amber" }
        quit(screen)
      end
    end
  end

  # ledger: REQ-LOGO-2 reach
  # ledger: REQ-CTX-1 reach
  def test_the_instruction_files_that_were_read_are_listed_and_reach_the_model
    ScreenFolder.make do |base|
      project = File.join(File.realpath(base), "project")
      home = File.join(base, "home")
      FileUtils.mkdir_p([File.join(project, ".git"), home])
      File.write(File.join(project, "GEMINI.md"), "Answer in haiku.\n")
      File.write(File.join(base, "outside.md"), "private words")
      listing = "Context files: #{File.join(project, "GEMINI.md")}"
      # The banner of half blocks is drawn in 24 bit colour.
      with_screen(says("fine"), project: project, home: home, env: { "COLORTERM" => "truecolor" }) do |screen, server, _|
        ready(screen)
        screen.wait_until("the file that was read is not shown, or the banner is missing") do
          lists?(screen, listing) && screen.lines.any? { |line| line.include?("▀" * 12) }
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
        screen.wait_until("a continued conversation does not show the file") { lists?(screen, listing) }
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
          lists?(screen, "Context files: #{File.join(project, "HOUSE.md")}") &&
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

  # A long path (the temporary folder of macOS) moves to a row of its own, and
  # the blank it was broken at is then on neither row.
  def lists?(screen, listing) = unwrapped(screen).delete(" ").include?(listing.delete(" "))

  def test_a_new_conversation_opens_with_the_ruby_whose_light_stops_at_the_first_message
    with_moving_terminal("COLORFGBG" => nil) do |env|
      with_screen(says("fine"), env: env) do |screen, _server|
        ready(screen)
        assert screen.lines.any? { |line| line.include?("▀" * 12) }, "banner is missing"
        # The first pass sets out as the screen opens and the next 3 s later.
        seen = []
        patient(12).times do
          sleep 0.3
          seen << screen.styled.first(13)
          break if seen.size >= 12 && seen.uniq.size >= 4
        end
        assert_operator seen.uniq.size, :>=, 4, "no light passes over the stone"

        ask(screen, "go")
        screen.wait_for("Done")
        sleep patient(0.6)
        before = screen.bytes
        sleep 3.5

        # The seconds of the command are told, and nothing else moves.
      assert_operator screen.bytes - before, :<, 400, "the light passed after the first message"
        quit(screen)
      end
    end
  end

  def model_of(request) = request.json.fetch("model")

  # A HOME and a project folder with one saved session in it.
  def with_saved_session
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      saved_session(home, project, id: SAVED, asked: "lone question", answer: "lone answer", name: "parser work")
      yield home, project
    end
  end

  def conversation(request) = request.spoken.fetch("messages").map { |message| JSON.generate(message) }.join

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
      # A level typed in full is sent by one Enter.
      screen.type("/thinking low")
      screen.wait_for(/→ low/)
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

  def test_a_description_is_told_in_the_row_and_under_the_list
    with_screen do |screen, *|
      ready(screen)
      screen.type("/statu")
      screen.wait_for("built-in · Usage: /status")

      assert_equal 2, screen.text.scan("View session and runtime status").size, screen.text
      screen.type("\x15")
      quit(screen)
    end
  end

  def test_a_model_changed_during_a_run_takes_the_next_request_of_that_run
    slow = calls(["c1", "bash", { command: "sleep 1.5; echo slept" }])
    with_screen(slow, says("run-done")) do |screen, server|
      ready(screen)
      ask(screen, "go")
      allow_once(screen, "sleep 1.5; echo slept")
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

        assert_equal 1, server.requests.last.spoken.fetch("messages").size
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
        # The last records of a run are written after its words are shown.
        run_over(screen, "two-done")
        source = session_files(home).fetch(0)
        before = File.binread(source)
        ask(screen, "/fork")
        screen.wait_for("Branch from turn")
        screen.key(:enter)
        screen.wait_until("the message did not come back") { screen.input_lines == ["second ask"] }
        screen.wait_gone("two-done")
        screen.key(:enter)
        answered(screen, "three-done")

        assert_equal 3, server.requests.last.spoken.fetch("messages").size
        assert_equal before, File.binread(source)
        assert_equal 2, session_files(home).size
        refute_includes screen.output, "IO::Buffer"
        quit(screen)
      end
    end
  end

  # An answer shows while its run may still stream, where Esc stops the run.
  def run_over(screen, answer)
    answered(screen, answer)
    screen.wait_until("the run of #{answer} never ended") { status_row(screen).include?("Done") }
  end

  # ledger: REQ-TUI-12 reach
  def test_two_escs_in_an_empty_box_open_the_tree_and_the_chosen_point_is_gone_back_to
    with_screen(says("one-done"), says("two-done"), says("three-done")) do |screen, server|
      ready(screen)
      ask(screen, "first ask")
      run_over(screen, "one-done")
      ask(screen, "second ask")
      run_over(screen, "two-done")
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
      run_over(screen, "three-done")

      assert_equal 3, server.requests.last.spoken.fetch("messages").size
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
      screen.wait_for(" New ·")

      refute_includes screen.text, "came-later"
      screen.type("\e[1;5F")
      screen.wait_for("came-later")
      screen.wait_gone(" New ·")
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
        refute_includes screen.text, "copy failed", "the keys waited until the program was given up"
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
      screen.wait_for("Esc close")

      assert_includes screen.text, "anthropic/claude-opus-5-5: input"
      assert_includes screen.text, "window 1,000,000 tokens"
      close_window(screen)
      refute_includes screen.text, "Total: input", "/usage stayed in the conversation"
      ask(screen, "/status")
      screen.wait_for("Session file:", "/status showed nothing")
      screen.wait_for("Esc close")
      assert_includes screen.text, "Model: claude-opus-5-5"
      close_window(screen)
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
      screen.wait_for("Rewind turn", "the list did not open")
      screen.key(:enter)
      screen.wait_until("the message did not come back") { screen.input_lines == ["first ask"] }
      screen.wait_gone("one-done")
      screen.key(:enter)
      answered(screen, "two-done")

      assert_equal 1, server.requests.last.spoken.fetch("messages").size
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
      screen.wait_for(/^ and then this(?: · esc to edit|\s*$)/)
      ask(screen, "/resume #{unfinished}")
      screen.wait_until("what waited was lost") { screen.input_lines == ["and then this"] }

      refute_includes screen.text, "Resumed session"
      screen.wait_for("cannot save")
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
    ScreenFolder.make { |base| yield File.join(base, "home"), File.join(base, "project") }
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

  def users(request) = request.spoken.fetch("messages").count { |message| message["role"] == "user" }

  # The wait and when it ends. The status row drops the first word when the time
  # of the reset is long, such as on another day than this one.
  LIMIT_ROW = /[Ll]imit reached\. Resumes at/

  # ledger: REQ-LIMIT-1 reach
  def test_a_usage_limit_is_counted_down_and_the_stopped_request_goes_out_when_it_lifts
    with_screen(limited(7), says("after-the-limit")) do |screen, server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for(LIMIT_ROW, "the wait was never shown")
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
          screen.lines.count { |line| line.match?(LIMIT_ROW) } >= 2
        end
        close_window(screen)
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

  def lay_review_template(home) = lay(home, ".tlruby/agent/prompts/review.md", "Review $1 with care.\n")

  # allium:markdown-template-arguments
  def test_a_template_queued_during_a_wait_is_filled_in_once_after_the_resumed_request
    with_resources do |home, project|
      lay_review_template(home)
      replies = [limited(6), says("after-the-limit"), says("noted")]
      with_screen(*replies, home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "hello")
        screen.wait_for("esc to stop waiting")
        screen.type("/review follow.rb\e\r")
        screen.wait_for(/^ \/review follow\.rb(?: · esc to edit|\s*$)/)
        answered(screen, "after-the-limit")
        answered(screen, "noted")

        assert_equal "hello", said(server.requests[1])
        assert_equal "Review follow.rb with care.", said(server.requests[2]).strip
        assert_equal 1, server.requests[2].json.to_json.scan("Review follow.rb with care.").size
        quit(screen)
      end
    end
  end

  def test_a_paused_session_is_asked_about_before_the_command_lines_message_goes_out
    with_resources do |home, project|
      stop_for_billing(home, project)
      lay_review_template(home)
      args = ["--continue", "/review follow.rb"]
      with_screen(says("gone-on"), says("noted"), args: args, home: home, project: project) do |screen, server|
        screen.wait_for("Go on from where it stopped?")

        assert_empty server.requests, "the command line's message went out before the answer"
        screen.type("y")
        answered(screen, "gone-on")
        answered(screen, "noted")

        assert_equal "hello", said(server.requests[0])
        assert_equal "Review follow.rb with care.", said(server.requests[1]).strip
        quit(screen)
      end
    end
  end

  def test_no_and_esc_at_a_paused_session_still_send_the_command_lines_message
    { "n" => "n", "esc" => :esc }.each do |name, answer|
      with_kept_folders do |home, project|
        stop_for_billing(home, project)
        with_screen(args: ["--continue", "and then"], home: home, project: project) do |screen, server|
          screen.wait_for("Go on from where it stopped?")
          answer.is_a?(Symbol) ? screen.key(answer) : screen.type(answer)
          answered(screen, "ok")

          assert_equal [1, "and then"], [server.requests.size, said(server.requests.last)], name
          quit(screen)
        end
      end
    end
  end

  def test_the_start_asks_about_trust_then_shows_the_list_then_asks_about_the_pause
    with_resources do |home, project|
      stop_for_billing(home, project)
      lay_skill(project, ".tlruby/skills", "deploy")
      # Before -r, which would take a word after it for the session's name.
      args = ["after all", "-r"]
      with_screen(says("gone-on"), says("noted"), args: args, home: home, project: project) do |screen, server|
        screen.wait_for("will be used.", "the question of trust was not asked")

        refute_includes screen.text, "Resume session"
        screen.key(:esc)
        screen.wait_for("Resume session", "Esc at the question of trust skipped the list")
        screen.wait_gone("will be used.")
        refute_includes screen.text, "Go on from where it stopped?"
        screen.key(:enter)
        screen.wait_for("Go on from where it stopped?")

        assert_empty server.requests
        screen.type("y")
        answered(screen, "gone-on")
        answered(screen, "noted")

        assert_equal "after all", said(server.requests.last)
        quit(screen)
      end
    end
  end

  def test_ctrl_c_and_ctrl_d_at_the_question_of_trust_leave_the_program_with_and_without_r
    [[], ["-r"]].product(%i[ctrl_c ctrl_d]).each do |args, key|
      with_resources do |home, project|
        lay_skill(project, ".tlruby/skills", "deploy")
        with_screen(args: ["hi", *args], home: home, project: project) do |screen, server|
          screen.wait_for("will be used.", "the question of trust was not asked")
          screen.key(key)

          assert_equal 0, left(screen), "#{key} #{args}"
          assert_empty server.requests, "#{key} #{args}"
          refute_includes screen.output, "Resume session", "#{key} #{args}"
        end
        refute_path_exists File.join(home, ".tlruby", "agent", "trust.json")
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

  def test_a_paused_session_without_a_key_keeps_its_pause_and_asks_nothing
    with_kept_folders do |home, project|
      stop_for_billing(home, project)
      options = { home: home, project: project, args: ["--continue"] }
      with_screen(env: { "ANTHROPIC_API_KEY" => nil }, **options) do |screen, server|
        ready(screen)
        screen.wait_for("No API key for anthropic yet.")
        refute_includes screen.output, "Go on from where it stopped?"
        quit(screen)
        assert_empty server.requests
      end
      with_screen(**options) do |screen, _server|
        screen.wait_for("Go on from where it stopped?", "the pause was forgotten")
        screen.type("n")
        quit(screen)
      end
    end
  end

  def test_looking_at_a_paused_session_asks_nothing_and_shows_no_record_and_choosing_it_with_r_asks
    with_kept_folders do |home, project|
      stop_for_billing(home, project)
      with_screen(home: home, project: project, args: ["-r"]) do |screen, server|
        screen.wait_for("Resume session", "no list of sessions")
        screen.wait_for("hello")
        screen.type("\x05")
        screen.wait_for("Messages:", "the details were not opened")
        refute_includes screen.text, "tlruby.pause"
        close_window(screen)
        screen.type("\x14")
        screen.wait_for("Read only", "the transcript was not opened")
        refute_includes screen.text, "tlruby.pause"
        refute_includes screen.text, "Go on from where it stopped?"
        screen.key(:esc)
        screen.wait_for("Resume session")
        screen.wait_gone("Read only")
        screen.key(:enter)
        screen.wait_for("Go on from where it stopped?")
        screen.key(:enter)
        screen.wait_gone("Go on from where it stopped?")

        assert_empty server.requests
        quit(screen)
      end
    end
  end

  # An Esc on the heels of one that stopped something belongs to it.
  def settle_after_esc = sleep(patient(TLRuby::TUI::Escape::SETTLE_SECONDS + 0.2))

  def bang(screen, command)
    screen.type("!#{command}")
    screen.key(:enter)
  end

  def test_one_esc_stops_the_run_and_the_next_the_shell_command_beside_it
    with_screen(long_answer(400, pause: 0.05)) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("word1", "the answer never began")
      bang(screen, "sleep 30; echo wo''ke")
      screen.wait_for("$ sleep 30", "the command was not shown")
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      screen.wait_for("Running shell", "the command did not go on alone")

      refute_includes screen.text, "(cancelled)"
      settle_after_esc
      screen.key(:esc)
      screen.wait_for("(cancelled)")

      refute_includes screen.text, "woke"
      quit(screen)
    end
  end

  def test_during_a_wait_for_a_limit_one_esc_ends_the_wait_and_the_next_the_shell_command
    with_screen(limited(3600)) do |screen, server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for("esc to stop waiting")
      bang(screen, "sleep 30; echo wo''ke")
      screen.wait_for("$ sleep 30", "the command was not shown")
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      screen.wait_for("Running shell", "the command did not go on alone")

      refute_includes screen.text, "(cancelled)"
      settle_after_esc
      screen.key(:esc)
      screen.wait_for("(cancelled)")

      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  def test_a_shell_line_and_the_earlier_input_work_during_a_wait_and_the_result_follows_the_run
    with_screen(limited(6), says("after-the-limit"), says("noted")) do |screen, server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for("esc to stop waiting")
      screen.type("\x12")
      screen.wait_for("Search history", "Ctrl+R did not open during the wait")
      screen.key(:esc)
      screen.wait_gone("Search history")
      bang(screen, "printf 'while''-waiting'")
      screen.wait_for("while-waiting", "the command did not run during the wait")

      answered(screen, "after-the-limit")
      refute_includes server.requests.last.json.to_json, "while-waiting"
      screen.wait_gone("esc to interrupt")
      commands_done(screen)
      ask(screen, "next")
      answered(screen, "noted")

      assert_includes server.requests.last.json.to_json, "while-waiting"
      quit(screen)
    end
  end

  def test_the_list_of_sessions_a_paste_and_another_model_work_during_a_wait
    with_screen(limited(3600), says("from-the-other-model")) do |screen, server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for("esc to stop waiting")
      screen.type("\e[200~pasted words\e[201~")
      input_shows(screen, "pasted words")
      screen.key(:ctrl_c)
      ask(screen, "/resume")
      screen.wait_for("Resume session", "no list of sessions")
      screen.type("\x05")
      screen.wait_for("Messages:", "the details were not opened")
      close_window(screen)
      screen.type("\x14")
      screen.wait_for("Read only", "the transcript was not opened")
      sleep 1.5 # long enough for the count to be drawn again behind the view
      refute_includes screen.text, "esc to stop waiting"
      screen.key(:esc)
      screen.wait_for("Resume session")
      screen.wait_gone("Read only")
      screen.key(:esc)
      screen.wait_gone("Resume session")
      screen.wait_for("esc to stop waiting", "closing the list ended the wait")

      assert_equal 1, server.requests.size
      # The first Enter takes the completion, the second sends the command.
      ask(screen, "/model claude-opus-4-8")
      screen.key(:enter)
      answered(screen, "from-the-other-model")

      assert_equal "claude-opus-4-8", server.requests.last.json.fetch("model")
      quit(screen)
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

  # ledger: REQ-PROFILE-2 reach
  def test_a_profile_that_is_not_there_is_asked_about_made_and_used
    with_saved_session do |home, project|
      with_screen(args: ["--profile", "work"], home: home, project: project) do |screen, _server|
        screen.wait_for('There is no profile "work".', "the missing profile was not asked about")
        screen.wait_for("Create it?")
        screen.type("y")
        screen.wait_for("Start work with", "no choice of how to start the profile")
        screen.key(:enter)
        ready(screen)
        screen.wait_for("profile work", "the status line does not name the profile")
        saved_in_profile(home, project, "work", id: OTHER, asked: "work question", answer: "work answer")
        ask(screen, "hi")
        answered(screen, "ok")
        ask(screen, "/status")
        screen.wait_for("Profile: work")
        close_window(screen)
        ask(screen, "/resume #{OTHER}")
        answered(screen, "work answer")
        quit(screen)

        assert_includes screen.output, "tlruby --profile work --resume"
      end
      assert_path_exists File.join(home, ".tlruby", "profiles", "work", "sessions")
    end
  end

  # ledger: REQ-PROFILE-2 reach
  def test_declining_a_new_profile_makes_nothing_and_ends
    with_home do |home|
      with_screen(args: ["--profile", "play"], home: home) do |screen, server|
        screen.wait_for("Create it?")
        screen.key(:enter)

        assert_equal 1, left(screen)
        assert_includes screen.output, "Profile play was not made."
        assert_empty server.requests
      end
      refute_path_exists File.join(home, ".tlruby", "profiles", "play")
    end
  end

  # A Pi folder with settings, a key and one session of +project+.
  def pi_folder(home, project)
    pi = File.join(home, ".pi", "agent")
    real = File.realpath(project)
    sessions = File.join(pi, "sessions", TLRuby::Profile.session_folder_name(real))
    FileUtils.mkdir_p(sessions, mode: 0o700)
    File.write(File.join(pi, "settings.json"), JSON.generate(defaultModel: "claude-haiku-4-5"))
    File.write(File.join(pi, "auth.json"), JSON.generate(anthropic: { type: "api_key", key: "sk-from-pi" }),
               perm: 0o600)
    write_session(File.join(sessions, "2025-01-01T00-00-00-000Z_#{OTHER}.jsonl"), header(real, id: OTHER),
                  entry("message", "u1", nil, message: spoken_by("user", "pi question")),
                  entry("message", "a1", "u1", message: spoken_by("assistant", "pi answer", stopReason: "stop",
                                                                 provider: "anthropic", model: MODEL,
                                                                 api: "anthropic-messages")))
  end

  def with_pi_folder
    with_home do |home|
      ScreenFolder.make do |project|
        pi_folder(home, project)
        yield home, project
      end
    end
  end

  # ledger: REQ-TUI-8 reach
  def test_a_long_paste_shows_as_a_marker_and_the_model_gets_all_of_it
    text = (1..11).map { |number| "line #{number}" }.join("\n")
    with_screen do |screen, server|
      ready(screen)
      screen.type("see \e[200~#{text}\e[201~")
      screen.wait_until("the paste was not folded") { screen.input_lines == ["see [paste #1 +11 lines]"] }
      screen.key(:enter)
      answered(screen, "ok")

      assert_equal "see #{text}", said(server.requests.last)
      quit(screen)
    end
  end

  # Yields the variables of a system whose clipboard holds +picture+.
  def with_picture_on_the_clipboard(picture)
    ScreenFolder.make do |dir|
      file = File.join(dir, "picture.png")
      File.binwrite(file, picture)
      script = "case \"$1\" in\n--list-types) echo image/png ;;\n*) cat '#{file}' ;;\nesac"
      yield clipboard_of(dir, "wl-paste" => script)
    end
  end

  # ledger: REQ-TUI-9 reach
  def test_ctrl_v_shows_a_marker_and_sends_and_saves_the_picture_of_the_clipboard
    picture = png(4, 4)
    data = [picture].pack("m0")
    with_home do |home|
      with_picture_on_the_clipboard(picture) do |env|
        with_screen(env: env, home: home) do |screen, server|
          ready(screen)
          screen.type("what is this \x16")
          input_shows(screen, "what is this [image #1]")
          screen.key(:enter)
          answered(screen, "ok")

          sent = server.requests.last.json.fetch("messages").last.fetch("content")
          assert_equal data, sent.find { _1["type"] == "image" }&.dig("source", "data")
          saved = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].map { File.read(_1) }.join
          assert_includes saved, data
          quit(screen)
        end
      end
    end
  end

  # ledger: REQ-PI-1 reach
  # ledger: REQ-PI-2 reach
  # ledger: REQ-PI-3 reach
  def test_the_first_run_imports_what_is_marked_from_pi
    with_pi_folder do |home, project|
      with_screen(home: home, project: project) do |screen, server|
        screen.wait_for("Import from Pi's folder ~/.pi/agent?", "the first run did not ask about Pi")
        screen.type("y")
        screen.wait_for("[ ] keys", "the keys are not offered apart")
        screen.type(DOWN)
        screen.type(" ")
        screen.wait_for("[x] keys")
        screen.key(:enter)
        screen.wait_for("Import sessions too?")
        screen.type(DOWN)
        screen.key(:enter)
        ready(screen)
        screen.wait_for("Imported: 1 setting")
        # What is typed while the terminal is still asked for its colours only
        # goes into the box, without Enter.
        screen.type("hi")
        input_shows(screen, "hi")
        screen.key(:enter)
        answered(screen, "ok")

        assert_equal "claude-haiku-4-5", server.requests.last.json["model"]
        assert_equal "sk-from-pi", server.requests.last.headers["x-api-key"]
        ask(screen, "/resume #{OTHER}")
        answered(screen, "pi answer")
        quit(screen)

        refute_includes screen.output, "sk-from-pi"
      end
      with_screen(home: home, project: project) do |screen, _server|
        ready(screen)
        refute_includes screen.output, "Import from Pi"
        quit(screen)
      end
    end
  end

  # One folder: what a profile keeps of skills, templates, their settings and
  # the answer about a project is its own, not the default's.
  def test_a_profiles_skills_templates_settings_and_trust_are_in_its_own_folder
    with_resources do |home, project|
      work = File.join(home, ".tlruby", "profiles", "work")
      lay_skill(home, ".tlruby/agent/skills", "of-default")
      lay_skill(work, "skills", "of-work")
      lay_skill(work, "listed", "of-settings")
      lay(work, "settings.json", JSON.generate("skills" => ["listed"]))
      lay(work, "prompts/review.md", "Review $1 with care.\n")
      lay_skill(project, ".tlruby/skills", "of-project")
      args = ["--profile", "work"]
      with_screen(says("one-done"), args: args, home: home, project: project) do |screen, server|
        screen.wait_for("will be used.", "the question of trust was not asked")
        screen.type(UP)
        screen.key(:enter)
        ask(screen, "/review follow.rb")
        answered(screen, "one-done")
        system = system_of(server.requests.last)

        assert_equal "Review follow.rb with care.", said(server.requests.last).strip
        %w[of-work of-settings of-project].each { |name| assert_includes system, "<name>#{name}</name>" }
        refute_includes system, "of-default"
        quit(screen)
      end
      assert_path_exists File.join(work, "trust.json")
      refute_path_exists File.join(home, ".tlruby", "agent", "trust.json")
    end
  end

  def test_import_pi_brings_skills_and_templates_that_the_next_start_offers
    with_pi_folder do |home, project|
      pi = File.join(home, ".pi", "agent")
      lay_skill(File.join(pi, "skills"), ".", "notes")
      lay(pi, "prompts/review.md", "Review $1 with care.\n")
      with_screen(args: ["--import-pi"], home: home, project: project) do |screen, _server|
        screen.wait_for("[x] skills", "--import-pi did not offer the skills")
        screen.key(:enter)
        screen.wait_for("Import sessions too?")
        screen.key(:enter)

        assert_equal 0, left(screen)
      end
      with_screen(says("one-done"), says("two-done"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/review follow.rb")
        answered(screen, "one-done")

        assert_equal "Review follow.rb with care.", said(server.requests.last).strip
        assert_includes system_of(server.requests.last), "<name>notes</name>"
        ask(screen, "/skill:notes")
        screen.key(:enter)
        answered(screen, "two-done")

        assert_includes said(server.requests.last), "Steps of notes."
        quit(screen)
      end
    end
  end

  def test_import_pi_asks_reports_and_ends
    with_pi_folder do |home, project|
      with_screen(args: ["--import-pi"], home: home, project: project) do |screen, server|
        screen.wait_for("[x] settings", "--import-pi did not ask what to take")
        screen.key(:enter)
        screen.wait_for("Import sessions too?")
        screen.key(:enter)

        assert_equal 0, left(screen)
        assert_includes screen.output, "Imported: 1 setting"
        refute_includes screen.output, "Imported: settings.json defaultModel"
        assert_empty server.requests
      end
      assert_path_exists File.join(home, ".tlruby", "agent", "settings.json")
      refute_path_exists File.join(home, ".tlruby", "agent", "auth.json")
    end
  end

  def test_import_pi_with_verbose_lists_every_item
    with_pi_folder do |home, project|
      with_screen(args: ["--import-pi", "--verbose"], home: home, project: project) do |screen, _server|
        screen.wait_for("[x] settings", "--import-pi did not ask what to take")
        screen.key(:enter)
        screen.wait_for("Import sessions too?")
        screen.key(:enter)

        assert_equal 0, left(screen)
        assert_includes screen.output, "Imported: settings.json defaultModel"
      end
    end
  end

  # ledger: REQ-TUI-13 reach
  def test_wsl_has_the_windows_keys_and_the_start_hint_shows_the_keys_in_use
    with_home do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
      File.write(File.join(home, ".tlruby", "agent", "keybindings.json"),
                 JSON.generate("tui.input.newLine" => "ctrl+j"))
      with_screen(home: home, env: { "WSL_DISTRO_NAME" => "Ubuntu" }) do |screen, _server|
        ready(screen)
        screen.wait_for("enter send · ctrl+j new line · esc interrupt", "the hint does not show the keys in use")
        # WSL is a Linux: on any other system its variables change no key.
        if RbConfig::CONFIG.fetch("host_os").start_with?("linux")
          screen.type("\x06")
          screen.wait_for("Find:", "ctrl+f did not search the conversation under WSL")
          screen.key(:esc)
          screen.wait_gone("Find:")
        end
        quit(screen)
      end
    end
  end

  # ledger: REQ-TUI-9 "이미지를 못 읽는 모델이면 보내기 전에 알림"
  def test_a_model_without_image_input_is_named_when_a_picture_is_pasted
    with_home do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
      blind = { anthropic: { modelOverrides: { "claude-opus-5-5" => { input: ["text"] } } } }
      File.write(File.join(home, ".tlruby", "agent", "models.json"), JSON.generate({ providers: blind }), perm: 0o600)
      with_picture_on_the_clipboard(png(4, 4)) do |env|
        with_screen(env: env, home: home, cols: 120) do |screen, server|
          ready(screen)
          screen.type("\x16")
          screen.wait_for("The model claude-opus-5-5 cannot read images. Delete [image #1]")

          assert_empty server.requests
          quit(screen)
        end
      end
    end
  end

  # ledger: REQ-TUI-9 "이미지를 못 읽는 모델이면 보내기 전에 알림"
  def test_a_model_chosen_after_a_picture_is_attached_is_named_when_it_reads_none
    with_home do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
      text_only = %w[claude-haiku-4-5 claude-haiku-4-5-20251001].to_h { |id| [id, { input: ["text"] }] }
      File.write(File.join(home, ".tlruby", "agent", "models.json"),
                 JSON.generate({ providers: { anthropic: { modelOverrides: text_only } } }), perm: 0o600)
      with_picture_on_the_clipboard(png(4, 4)) do |env|
        with_screen(env: env, home: home, cols: 120) do |screen, server|
          ready(screen)
          screen.type("\x16")
          input_shows(screen, "[image #1]")
          screen.type(CTRL_L)
          screen.wait_for("claude-fable-5-1", "Ctrl+L opened no list")
          screen.type("haiku-4-5")
          screen.wait_gone("claude-fable-5-1")
          screen.key(:enter)
          screen.wait_for("The model claude-haiku-4-5 cannot read images. Delete [image #1]")
          screen.type(CTRL_P)
          screen.wait_for("The model claude-haiku-4-5-20251001 cannot read images. Delete [image #1]")

          assert_empty server.requests
          quit(screen)
        end
      end
    end
  end

  # ledger: REQ-SH-1 reach
  def test_a_bang_line_runs_in_the_shell_and_the_model_is_told_of_it
    with_home do |home|
      with_screen(home: home) do |screen, server|
        ready(screen)
        ask(screen, "!printf 'pub''lic-out'")
        screen.wait_for("public-out")
        commands_done(screen)
        # The model is told at once of the first, and never of the second.
        answered(screen, "ok")
        ask(screen, "!!printf 'pri''vate-out'")
        screen.wait_for("private-out")
        commands_done(screen, 2)
        assert_equal 1, server.requests.size
        ask(screen, "what did it print?")
        screen.wait_until("the question was never sent") { server.requests.size == 2 }

        told = server.requests.last.json.fetch("messages").to_json
        assert_includes told, "public-out"
        refute_includes told, "private-out"
        saved = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].flat_map { File.readlines(_1) }
        records = saved.filter_map { JSON.parse(_1)["message"] }.select { _1["role"] == "bashExecution" }
        assert_equal [["public-out", false], ["private-out", true]],
                     records.map { _1.values_at("output", "excludeFromContext") }
        quit(screen)
      end
    end
  end

  # ledger: REQ-TUI-14 reach
  def test_the_details_and_the_transcript_of_a_saved_session_are_shown
    with_saved_session do |home, project|
      FileUtils.mkdir_p(File.join(project, ".git"))
      File.write(File.join(project, ".git", "HEAD"), "ref: refs/heads/feature/details\n")
      with_screen(says("new-answer"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "new question")
        answered(screen, "new-answer")
        ask(screen, "/new")
        screen.wait_gone("new-answer")
        ask(screen, "/resume")
        screen.wait_for("new question", "the session's details were not shown")
        screen.type("\x05")
        screen.wait_for("Branch", "the session's details were not shown")
        screen.wait_for("feature/details")
        close_window(screen)
        screen.type("\x14")
        screen.wait_for("Read only", "the transcript was not opened")
        screen.wait_for("new-answer")
        screen.key(:esc)
        screen.wait_for("Resume session", "esc did not go back to the list")
        screen.key(:esc)
        screen.wait_gone("Resume session")
        quit(screen)

        assert_equal 1, server.requests.size
      end
    end
  end

  def test_nothing_typed_or_pasted_in_a_session_view_reaches_the_input_box
    with_saved_session do |home, project|
      with_screen(home: home, project: project, env: TUISession::NO_CLIPBOARD) do |screen, server|
        ready(screen)
        ask(screen, "/resume")
        screen.wait_for("parser work")
        screen.type("\x14")
        screen.wait_for("Read only", "the transcript was not opened")
        screen.type("\e[200~pasted words\e[201~")
        screen.type("\x16")
        screen.type("!echo")
        screen.key(:esc)
        screen.wait_for("Resume session", "esc did not leave the view first")
        screen.key(:esc)
        screen.wait_gone("Resume session")

        assert_equal "", screen.input_lines.join.strip
        refute_includes screen.text, "clipboard"
        assert_empty server.requests
        quit(screen)
      end
    end
  end

  def saved_in_profile(home, project, name, id:, asked:, answer:)
    real = File.realpath(project)
    folder = File.join(home, ".tlruby", "profiles", name, "sessions", TLRuby::Profile.session_folder_name(real))
    FileUtils.mkdir_p(folder, mode: 0o700)
    write_session(File.join(folder, "2025-01-01T00-00-00-000Z_#{id}.jsonl"), header(real, id: id),
                  entry("message", "u1", nil, message: spoken_by("user", asked)),
                  entry("message", "a1", "u1", message: spoken_by("assistant", answer, stopReason: "stop",
                                                                 provider: "anthropic", model: MODEL,
                                                                 api: "anthropic-messages")))
  end

  # ledger: REQ-SH-2 reach
  def test_a_pasted_sentence_cut_by_the_screen_is_joined_and_undo_brings_the_cut_back
    cut = ["Every pull request is built on a clean machine, and the build fails when a test",
           "leaves a file behind in the working folder, so that nothing depends on what ran", "before it."]
    paste = "\e[200~#{cut.join("\n")}\e[201~"
    with_screen do |screen, server|
      ready(screen)
      screen.type(paste)
      screen.wait_for("cut by the screen width", "the joining was not said")
      screen.key(:enter)
      answered(screen, "ok")
      assert_equal cut.join(" "), said(server.requests.last)

      screen.type(paste)
      input_shows(screen, "before it.")
      screen.type("\x1f")
      screen.wait_until("undo did not bring the pasted lines back") { screen.input_lines == cut }
      quit(screen)
    end
  end

  # What the user said last.
  def said(request) = request.last_said

  def system_of(request) = JSON.generate(request.json.fetch("system"))

  # A home and a project, the project with a repository of its own so that no
  # folder above it is looked into.
  def with_resources
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, File.join(project, ".git")])
      yield home, project
    end
  end

  def lay(folder, path, content)
    target = File.join(folder, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  def lay_skill(folder, path, name)
    lay(folder, "#{path}/#{name}/SKILL.md", "---\ndescription: Does #{name}.\n---\nSteps of #{name}.\n")
  end

  # ledger: REQ-SKILL-4 reach
  # allium:markdown-template-arguments
  def test_templates_and_skills_are_filled_in_in_a_follow_up_and_built_in_names_win
    with_resources do |home, project|
      lay_skill(home, ".tlruby/agent/skills", "status")
      lay(home, ".tlruby/agent/prompts/model.md", "Taken by a built-in.\n")
      lay(home, ".tlruby/agent/prompts/review.md", "Review $1 with care.\n")
      lay(home, ".tlruby/agent/skills/bare/SKILL.md", "No front matter.\n")
      first = says("one-", "done", pause: 0.4)
      with_screen(first, says("two-done"), says("three-done"), home: home, project: project) do |screen, server|
        screen.wait_for("description is required", "a skill left out was not named with the reason")
        screen.wait_for("/prompt:model", "a template named like a command was not named")
        screen.wait_for("/skill:status", "a skill named like a command was not named")
        ask(screen, "go")
        screen.type("/review follow.rb\e\r")
        screen.wait_for(/^ \/review follow\.rb(?: · esc to edit|\s*$)/)
        answered(screen, "two-done")

        assert_equal "Review follow.rb with care.", said(server.requests.last).strip
        ask(screen, "/status")
        screen.wait_for("Status ", "/status opened no window")
        screen.type("\e[F")
        screen.wait_for("Skills: 1 (1 offered to the model,")
        close_window(screen)
        assert_equal 2, server.requests.size
        ask(screen, "/skill:status now")
        answered(screen, "three-done")

        assert_includes said(server.requests.last), "Steps of status."
        quit(screen)
      end
    end
  end

  # ledger: REQ-TRUST-1 reach
  def test_the_question_comes_before_the_list_of_sessions_and_the_held_prompt
    with_saved_session do |home, project|
      FileUtils.mkdir_p(File.join(project, ".git"))
      lay_skill(project, ".tlruby/skills", "deploy")
      with_screen(says("held-done"), args: ["-r", "--verbose", "/deploy held"], home: home,
                                     project: project) do |screen, server|
        screen.wait_for("→ No", "the question was not asked")
        refute_includes screen.text, "Resume session"
        screen.type(UP)
        screen.wait_for("→ Yes")
        screen.key(:enter)
        screen.wait_for("parser work", "no list of sessions after the question")
        assert_empty server.requests
        screen.key(:enter)
        answered(screen, "held-done")

        assert_includes said(server.requests.last), "Steps of deploy."
        assert said(server.requests.last).end_with?("</skill>\n\nheld")
        quit(screen)
      end
    end
  end

  # ledger: REQ-SKILL-3 reach
  def test_a_skill_of_the_user_is_offered_to_the_model_and_runs_by_its_name
    with_resources do |home, project|
      lay_skill(home, ".tlruby/agent/skills", "pdf")
      with_screen(says("one-done"), says("two-done"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/skill:pdf report.pdf")
        answered(screen, "one-done")

        assert_includes system_of(server.requests.last), "<name>pdf</name>"
        refute_includes system_of(server.requests.last), "Steps of pdf."
        assert_match(/\A<skill name="pdf" location=.*Steps of pdf.\n<\/skill>\n\nreport.pdf\z/m,
                     said(server.requests.last))
        ask(screen, "/pdf other.pdf")
        answered(screen, "two-done")

        assert_includes said(server.requests.last), "Steps of pdf."
        assert said(server.requests.last).end_with?("</skill>\n\nother.pdf")
        quit(screen)
      end
    end
  end

  # ledger: REQ-SKILL-4 reach
  # allium:markdown-template-arguments
  def test_a_missing_template_warns_and_sends_the_literal_line_only_once
    with_resources do |home, project|
      lay_review_template(home)
      path = File.join(home, ".tlruby/agent/prompts/review.md")
      line = '/review "main file.rb"'
      with_screen(says("noted"), says("again"), home: home, project: project) do |screen, server|
        ready(screen)
        File.delete(path)
        ask(screen, line)
        answered(screen, "noted")

        assert_includes screen.text, "review.md"
        assert_equal 1, server.requests.size
        assert_equal line, said(server.requests[0]).strip
        assert_equal 1, server.requests[0].user_texts.grep(/main file\.rb/).size
        quit(screen)
      end
    end
  end

  # allium:markdown-template-arguments
  def test_an_untrusted_project_template_cannot_shadow_a_user_template
    with_resources do |home, project|
      lay_review_template(home)
      lay(project, ".tlruby/prompts/review.md", "PROJECT-SHADOW $1\n")
      marker = File.join(home, "reviewed")
      lay(home, ".tlruby/agent/plugins/reviewer.rb", <<~PLUGIN)
        TLRuby.plugin("reviewer") do |context|
          context.command("review", description: "Plugin review") { |text| File.write(#{marker.inspect}, text) }
        end
      PLUGIN
      with_screen(says("noted"), says("again"), home: home, project: project) do |screen, server|
        screen.wait_for("→ No", "the trust question never came")
        screen.key(:enter)
        ready(screen)
        ask(screen, '/prompt:review "main file.rb"')
        answered(screen, "noted")
        ask(screen, "/review 'other file.rb'")
        answered(screen, "again")

        assert_equal "Review main file.rb with care.", said(server.requests[0]).strip
        assert_equal "Review other file.rb with care.", said(server.requests[1]).strip
        refute_includes server.requests[1].json.to_json, "PROJECT-SHADOW"
        refute File.exist?(marker)
        ask(screen, "/reviewer:review chosen")
        screen.wait_until("the qualified plugin was not called") { File.exist?(marker) && File.read(marker) == "chosen" }
        assert_equal 2, server.requests.size
        quit(screen)
      end
    end
  end

  # allium:markdown-template-arguments
  def test_a_prompt_template_is_filled_in_with_its_arguments
    with_resources do |home, project|
      lay(home, ".tlruby/agent/prompts/review.md", "---\ndescription: Reviews a file\n---\nReview $1 with care.\n")
      with_screen(says("one-done"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/review main.rb")
        answered(screen, "one-done")

        assert_equal "Review main.rb with care.", said(server.requests.last).strip
        quit(screen)
      end
    end
  end

  # ledger: REQ-TRUST-1 reach, REQ-SKILL-5 reach
  def test_a_new_project_is_asked_about_once_and_its_skills_are_used_after_yes
    with_resources do |home, project|
      lay_skill(project, ".tlruby/skills", "deploy")
      lay_skill(project, ".claude/skills", "lint")
      with_screen(says("one-done"), args: ["held question"], home: home, project: project) do |screen, server|
        screen.wait_for("Its skills and prompt templates will be used.", "the question was not asked")
        screen.wait_for("→ No", "the question does not start at No")
        assert_empty server.requests
        screen.type(UP)
        screen.wait_for("→ Yes")
        screen.key(:enter)
        answered(screen, "one-done")

        assert_includes system_of(server.requests.last), "<name>deploy</name>"
        assert_includes system_of(server.requests.last), "<name>lint</name>"
        assert_equal "held question", said(server.requests.last)
        quit(screen)
      end
      with_screen(says("two-done"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/deploy now")
        answered(screen, "two-done")

        assert_includes said(server.requests.last), "Steps of deploy."
        refute_includes screen.output, "will be used."
        quit(screen)
      end
    end
  end

  # ledger: REQ-TRUST-1 reach
  def test_an_enter_typed_at_once_trusts_nothing_and_esc_keeps_no_answer
    with_resources do |home, project|
      lay_skill(project, ".tlruby/skills", "deploy")
      with_screen(says("one-done"), home: home, project: project) do |screen, server|
        screen.wait_for("→ No", "the question was not asked")
        screen.key(:esc)
        screen.wait_gone("→ No")
        ask(screen, "hi")
        answered(screen, "one-done")

        refute_includes system_of(server.requests.last), "<name>deploy</name>"
        quit(screen)
      end
      with_screen(says("two-done"), home: home, project: project) do |screen, server|
        screen.wait_for("→ No", "Esc kept an answer")
        screen.key(:enter)
        ask(screen, "hi")
        answered(screen, "two-done")

        refute_includes system_of(server.requests.last), "<name>deploy</name>"
        quit(screen)
      end
      with_screen(says("three-done"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "hi")
        answered(screen, "three-done")

        refute_includes screen.output, "will be used."
        refute_includes system_of(server.requests.last), "<name>deploy</name>"
        quit(screen)
      end
    end
  end

  def test_without_skills_nothing_is_asked_offered_or_run_and_the_window_says_so
    with_resources do |home, project|
      lay_skill(project, ".tlruby/skills", "deploy")
      lay_skill(home, ".tlruby/agent/skills", "pdf")
      with_screen(says("one-done"), args: ["--no-skills"], home: home, project: project) do |screen, server|
        ready(screen)
        screen.type("/pd")
        screen.wait_until("the text never showed") { screen.input_lines == ["/pd"] }
        refute_includes screen.output, "Does pdf.", "a skill was suggested"
        screen.key(:ctrl_c)
        ask(screen, "/skills")
        screen.wait_for("Skills are off for this run", "/skills did not say that skills are off")
        ask(screen, "/deploy now")
        answered(screen, "one-done")

        assert_equal "/deploy now", said(server.requests.last)
        refute_includes system_of(server.requests.last), "<name>"
        refute_includes screen.output, "will be used."
        refute_path_exists File.join(home, ".tlruby/agent/settings.json")
        refute_path_exists File.join(home, ".tlruby/agent/trust.json")
        quit(screen)
      end
    end
  end

  def test_the_question_is_asked_only_when_something_of_the_project_would_be_used
    with_resources do |home, project|
      lay_skill(project, ".tlruby/skills", "deploy")
      lay(project, ".tlruby/prompts/review.md", "Review the project.\n")
      with_screen(says("one-done"), args: ["-ns", "-np"], home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/review")
        answered(screen, "one-done")

        assert_equal "/review", said(server.requests.last)
        refute_includes screen.output, "will be used."
        quit(screen)
      end
      with_screen(says("two-done"), args: ["-ns"], home: home, project: project) do |screen, server|
        screen.wait_for("→ No", "a template of the project was taken without asking")
        screen.type("\e[A")
        screen.key(:enter)
        screen.wait_gone("→ No")
        ask(screen, "/review")
        answered(screen, "two-done")

        assert_equal "Review the project.", said(server.requests.last)
        refute_includes system_of(server.requests.last), "<name>deploy</name>"
        quit(screen)
      end
    end
  end

  # ledger: REQ-SKILL-6 reach
  def test_the_skills_window_switches_a_skill_off_for_the_next_message
    with_resources do |home, project|
      lay_skill(home, ".tlruby/agent/skills", "pdf")
      lay_skill(home, ".tlruby/agent/skills", "notes")
      # Rows enough for /status with the long paths of a temporary folder of macOS.
      with_screen(says("one-done"), says("two-done"), home: home, project: project, rows: 40) do |screen, server|
        ready(screen)
        ask(screen, "/status")
        screen.wait_for("Skills: 2 (2 offered to the model,", "/status does not show what skills add")
        close_window(screen)
        ask(screen, "hi")
        answered(screen, "one-done")
        ask(screen, "/skills")
        screen.wait_for("characters in every prompt", "the window did not open")
        screen.wait_for(/→.*\bnotes\b/)
        3.times { screen.type(" ") }
        screen.wait_for(/→.*\bnotes\b.*\boff\b/, "the skill was not switched off")
        # Its head says so for as long as it is open. The hint under the head is
        # no sign: a change takes its place.
        screen.wait_for("Skills: 2, ")
        screen.key(:esc)
        # Esc and a "/" read at once are one key (Alt and "/") to any terminal.
        screen.wait_gone("Skills: 2, ")
        screen.wait_for("prompt cache is made anew once", "the change was not said")
        ask(screen, "/notes")
        screen.wait_for("skill notes is off", "an off skill was run")
        ask(screen, "hi again")
        answered(screen, "two-done")

        assert_equal 2, server.requests.size
        assert_includes system_of(server.requests.last), "<name>pdf</name>"
        refute_includes system_of(server.requests.last), "<name>notes</name>"
        assert_equal({ "notes" => "off" },
                     JSON.parse(File.read(File.join(home, ".tlruby/agent/settings.json"))).fetch("skillOverrides"))
        quit(screen)
      end
    end
  end

  # ledger: REQ-SKILL-6 reach
  def test_the_skills_window_moves_a_deleted_skill_to_the_trash
    with_resources do |home, project|
      lay_skill(home, ".tlruby/agent/skills", "pdf")
      with_screen(home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/skills")
        screen.wait_for(/→.*\bpdf\b/, "the window did not open")
        screen.key(:delete)
        screen.wait_for("Move the skill pdf to the trash?", "no question")
        screen.wait_for("→ No", "the question does not start at No")
        screen.type("\e[B")
        screen.wait_for("→ Yes")
        screen.key(:enter)
        screen.wait_for("Skills: 0", "the skill stayed")
        screen.key(:esc)
        screen.wait_gone("Skills: 0")
        ask(screen, "hi")
        answered(screen, "ok")

        refute_includes system_of(server.requests.last), "<name>pdf</name>"
        refute_path_exists File.join(home, ".tlruby/agent/skills/pdf")
        assert_equal 1, Dir.glob("*/pdf/SKILL.md", base: File.join(home, ".tlruby/agent/trash")).size
        quit(screen)
      end
    end
  end

  def todo_write(*items)
    calls(["c-todo", "todo", { items: items.map { |text| { text: text, status: "pending" } } }])
  end

  # ledger: REQ-TODO-1 reach
  def test_the_model_s_to_do_list_is_shown_above_the_input_box_and_kept_in_the_session
    with_home do |home|
      with_screen(todo_write("read the code", "change the code"), says("Shall I go on?"), home: home,
                  rows: 40) do |screen, server, project|
        ready(screen)
        ask(screen, "work")
        screen.wait_for("To-do  2 left · 0/2 gems")
        screen.wait_for("Shall I go on?")

        assert_includes screen.text, "◇ read the code"
        assert_includes server.requests.first.json["tools"].map { |tool| tool["name"] }, "todo"
        saved = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].flat_map { |path| File.readlines(path) }
        assert(saved.any? { |line| JSON.parse(line)["customType"] == "tlruby.todo" })
        assert_empty Dir.children(project)
        quit(screen)
      end
    end
  end

  # ledger: REQ-TODO-2 reach
  def test_slash_todo_adds_and_edits_items_that_the_model_is_told_of
    with_screen(says("noted"), rows: 40) do |screen, server, _|
      ready(screen)
      ask(screen, "/todo buy milk")
      screen.wait_for("Added #1: buy milk")
      ask(screen, "/todo")
      screen.wait_for("space cycle · a add")
      screen.type("e")
      screen.wait_for("Edit #1")
      screen.type(" and bread")
      screen.key(:enter)
      screen.wait_for("◇ buy milk and bread")
      screen.key(:esc)
      screen.wait_gone("space cycle · a add")
      ask(screen, "go")
      answered(screen, "noted")

      assert_includes conversation(server.requests.first), "buy milk and bread"
      assert_includes conversation(server.requests.first), "The user changed the to-do list"
      quit(screen)
    end
  end

  # ledger: REQ-TODO-3 reach
  def test_open_items_keep_the_run_going_and_a_standstill_is_shown
    with_screen(todo_write("first step", "second step"), says("stopping"), says("still"), says("enough"),
                rows: 40) do |screen, server, _|
      ready(screen)
      ask(screen, "work")
      screen.wait_for("going on: 2 to-do items are open")
      screen.wait_for("the to-do list is stuck")
      screen.wait_for(/Done \d+s/, "the run never ended on screen")

      assert_equal 4, server.requests.size
      quit(screen)
    end
  end

  # ledger: REQ-COMPACT-4 reach
  def test_compact_summarizes_the_older_messages_and_keeps_them_in_the_session
    with_home do |home|
      write_settings(home, { "compaction" => { "keepRecentTokens" => 5 } })
      with_screen(says("alpha-answer"), says("beta-answer"), says("alpha in short"), says("gamma-answer"),
                  home: home) do |screen, server, _|
        ready(screen)
        ask(screen, "alpha question #{"word " * 20}")
        answered(screen, "alpha-answer")
        ask(screen, "beta question")
        answered(screen, "beta-answer")
        ask(screen, "/compact keep the names")
        screen.wait_for("Summarized the conversation: about")
        ask(screen, "gamma question")
        answered(screen, "gamma-answer")

        assert_includes conversation(server.requests[2]), "Additional focus: keep the names"
        assert_includes conversation(server.requests.last), "alpha in short"
        refute_includes conversation(server.requests.last), "alpha question"
        saved = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].flat_map { |path| File.readlines(path) }
        assert_equal(1, saved.count { |line| JSON.parse(line)["type"] == "compaction" })
        quit(screen)
      end
    end
  end

  # ledger: REQ-COMPACT-5 reach
  def test_a_full_window_is_summarized_on_its_own_and_the_run_goes_on
    with_home do |home|
      write_settings(home, { "compaction" => { "keepRecentTokens" => 100 } })
      models = { "providers" => { "anthropic" => { "modelOverrides" => {
        "claude-opus-5-5" => { "contextWindow" => 40_000 }
      } } } }
      File.write(File.join(home, ".tlruby/agent/models.json"), JSON.generate(models))
      filled = FakeLLM.reply([FakeLLM.message_start({ input_tokens: 37_000, output_tokens: 1 }),
                              *FakeLLM.tool_block(0, "c1", "bash", { command: "echo ran" }),
                              *FakeLLM.message_end("tool_use")])
      with_screen(says("alpha-answer"), filled, says("the summary"), says("done-after"),
                  home: home) do |screen, server, _|
        ready(screen)
        ask(screen, "alpha question")
        answered(screen, "alpha-answer")
        ask(screen, "beta question #{"word " * 1_000}")
        screen.wait_for("Summarized the conversation automatically")
        answered(screen, "done-after")

        assert_includes conversation(server.requests.last), "compacted into the following summary"
        assert_equal 4, server.requests.size
        quit(screen)
      end
    end
  end

  # ledger: REQ-FX-5 reach
  def test_a_long_streamed_answer_is_shown_whole_and_in_order_and_recorded_as_it_was_sent
    sent = "#{(1..300).map { |number| "word#{number}#{(number % 10).zero? ? "\n" : " "}" }.join}\nthe-end"
    with_home do |home|
      with_screen(long_answer(300, pause: 0.002), home: home, env: TerminalEnv::PLAIN) do |screen, _server|
        ready(screen)
        ask(screen, "count")
        answered(screen, "the-end", within: 30.0)

        shown = screen.text.scan(/word(\d+)/).flatten.map(&:to_i)
        assert_equal (shown.first..300).to_a, shown
        quit(screen)
      end
      saved = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].flat_map { |path| File.readlines(path) }
      said = saved.map { |line| JSON.parse(line)["message"] }.find { |one| one && one["role"] == "assistant" }

      assert_equal sent, said.fetch("content").map { |block| block["text"] }.join
    end
  end

  # ledger: REQ-FX-6 reach
  def test_the_title_and_the_progress_follow_the_work_and_are_taken_back_at_the_end
    with_screen(runs("sleep 0.3"), says("answered"), env: TerminalEnv::WINDOWS) do |screen, _server|
      ready(screen)
      wait_for_title(screen, /\Atlruby - \h{8} - project\z/)
      assert_empty progress(screen)
      ask(screen, "go")
      wait_for_progress(screen, TerminalEnv::WORKING)
      allow_once(screen, "sleep 0.3")
      answered(screen, "answered")
      wait_for_progress(screen, TerminalEnv::CLEAR)
      ask(screen, "/name blue")
      wait_for_title(screen, "tlruby - blue - project")
      quit(screen)

      assert_equal 1, screen.output.scan(TerminalEnv::SAVED).size
      assert_equal 1, screen.output.scan(TerminalEnv::TAKEN_BACK).size
      assert_operator screen.output.index(TerminalEnv::TAKEN_BACK), :>,
                      screen.output.rindex(title("tlruby - blue - project"))
    end
  end

  def test_a_failed_turn_shows_the_error_state_until_the_program_ends
    with_screen(refused("invalid_request_error", "bad", status: 400), env: TerminalEnv::WINDOWS) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      wait_for_progress(screen, TerminalEnv::FAILED)
      quit(screen)

      assert_equal TerminalEnv::CLEAR, progress(screen).last
    end
  end

  def test_a_question_and_a_wait_for_a_limit_and_a_summary_count_as_work
    with_screen(runs("true"), command: File.expand_path("../support/tlruby_asking", __dir__),
                              env: TerminalEnv::WINDOWS) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("Approve this call?")
      wait_for_progress(screen, TerminalEnv::WORKING)
      screen.hang_up
    end
    with_screen(limited(600), env: TerminalEnv::WINDOWS) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("esc to stop waiting")
      wait_for_progress(screen, TerminalEnv::WORKING)
      screen.key(:esc)
      # The request the wait was for had failed, so the turn ends with the error.
      wait_for_progress(screen, TerminalEnv::FAILED)
      quit(screen)

      assert_equal TerminalEnv::CLEAR, progress(screen).last
    end
    with_home do |home|
      write_settings(home, { "compaction" => { "keepRecentTokens" => 5 } })
      summary = FakeLLM.reply(FakeLLM.text_events("in ", "short"), pause: 0.5)
      with_screen(says("alpha-answer"), says("beta-answer"), summary, home: home,
                                                                     env: TerminalEnv::WINDOWS) do |screen, _server|
        ready(screen)
        ask(screen, "alpha question #{"word " * 20}")
        answered(screen, "alpha-answer")
        ask(screen, "beta question")
        answered(screen, "beta-answer")
        wait_for_progress(screen, TerminalEnv::CLEAR)
        ask(screen, "/compact")
        screen.wait_for("Compacting context")
        wait_for_progress(screen, TerminalEnv::WORKING)
        screen.wait_for("Summarized the conversation: about")
        wait_for_progress(screen, TerminalEnv::CLEAR)
        quit(screen)
      end
    end
  end

  WITH_MODS = File.expand_path("../support/tlruby_with_mods", __dir__)

  # The real program with the plugins of test/support/mods.rb named in +mods+.
  def with_mods(mods, *replies, env: {}, **terminal, &block)
    with_screen(*replies, command: WITH_MODS, env: { "TLRUBY_TEST_MODS" => mods }.merge(env), **terminal, &block)
  end

  def quit_by_two_presses(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_c)
    assert_equal 0, left(screen)
  end

  # A prompt a hook takes starts no run, so nothing says that one is under way.
  def test_the_title_and_the_progress_say_nothing_of_a_prompt_that_a_hook_takes
    with_mods("taker", says("answered", pause: 0.3), env: TerminalEnv::WINDOWS) do |screen, server|
      ready(screen)
      ask(screen, "take me")
      screen.wait_until("the prompt never left the box") { !screen.input_lines.join.include?("take me") }
      ask(screen, "go")
      answered(screen, "answered")
      wait_for_progress(screen, TerminalEnv::CLEAR)

      assert_equal [TerminalEnv::WORKING, TerminalEnv::CLEAR], progress(screen)
      assert_empty titles(screen).grep(/take me/)
      assert(titles(screen).all? { |title| title.match?(/\Atlruby - .+ - project\z/) }, titles(screen).inspect)
      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  # ledger: REQ-SLOT-1 reach
  def test_plugins_fill_places_around_the_input_box_and_beside_the_conversation
    with_mods("notes", says("answer-one"), cols: 100, rows: 30) do |screen, _server|
      ready(screen)
      screen.wait_for("placed by a plugin", "the row above the input box was not drawn")
      screen.wait_for("under: claude-opus-5-5", "the row below the status line was not drawn")
      screen.wait_for("side panel", "the side panel was not drawn")
      ask(screen, "hi")
      answered(screen, "answer-one")
      screen.wait_for("turns 1", "the status item never counted the turn")
      top, bottom = screen.lines.each_index.select { |row| screen.lines[row].start_with?("───") }.last(2)

      assert_equal top - 1, screen.row_of("placed by a plugin")
      assert_operator screen.row_of("turns 1"), :>, bottom
      assert_operator screen.row_of("under: claude"), :>, screen.row_of("turns 1")
      quit(screen)
    end
  end

  # ledger: REQ-SLOT-1 reach
  def test_a_replaced_input_box_and_conversation_still_stop_and_quit
    with_mods("boxed,talk", long_answer(400, pause: 0.02), says("never"), cols: 100) do |screen, _server|
      screen.wait_for("» ", "the input box of the plugin was not drawn")
      screen.type("count")
      screen.wait_for("» count")
      screen.key(:enter)
      screen.wait_for("user> count", "the conversation of the plugin was not drawn")
      screen.wait_for("esc to interrupt")
      screen.key(:esc)
      screen.wait_for("Operation aborted", "Esc did not stop the run")
      quit_by_two_presses(screen)
    end
  end

  # ledger: REQ-SLOT-1 reach
  def test_a_replaced_input_box_that_fails_gives_the_screens_own_box_back
    with_mods("crashbox", says("answer-one"), cols: 120) do |screen, _server|
      ready(screen)
      screen.wait_for("Plugin crashbox failed: input_box: no box", "the failure was never told")
      screen.type("hello")
      input_shows(screen, "hello")
      screen.key(:enter)
      answered(screen, "answer-one")
      quit(screen)
    end
  end

  # A hook that waits far past any patience is ended by Esc.
  def test_escape_ends_a_hook_that_is_waited_for
    with_mods("slow", calls(["c1", "bash", { command: "echo ran" }]), says("never")) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("$ echo ran", "the call never showed")
      screen.wait_for("esc to interrupt")
      screen.key(:esc)
      screen.wait_for("Operation aborted", "Esc did not end the hook", within: 10)
      quit(screen)

      assert_equal 1, server.requests.size
    end
  end

  # ledger: REQ-SLOT-2 reach
  def test_effects_of_a_plugin_change_the_banner_the_words_and_the_tool_rows
    with_mods("shine", calls(["c1", "bash", { command: "echo ran" }]), long_answer(80, pause: 0.03),
              cols: 100, rows: 30) do |screen, _server|
      screen.wait_for("a banner of a plugin", "the banner of the plugin was not drawn")
      ask(screen, "go")
      screen.wait_for("polishing: ", "the words of the plugin never showed")
      screen.wait_for("seen bash", "nothing showed under the tool result")
      answered(screen, "the-end")
      quit(screen)
    end
  end

  # ledger: REQ-SLOT-2 reach
  def test_a_place_that_fails_is_told_once_and_the_screen_goes_on
    with_kept_folders do |home, project|
      # What the log holds of plugins is the broken one's alone.
      write_settings(home, { "statusArea" => { "enabled" => false } })
      with_mods("broken", says("answer-one"), says("answer-two"), home: home, project: project,
                                                                   cols: 120) do |screen, _server|
        ready(screen)
        screen.wait_for("Plugin broken failed: above_input: cannot draw (RuntimeError)")
        ask(screen, "one")
        answered(screen, "answer-one")
        ask(screen, "two")
        answered(screen, "answer-two")

        assert_equal 1, screen.text.scan("Plugin broken failed").size
        quit(screen)
      end
      lines = logged(home).select { |line| line["where"] == "plugin.screen" }

      assert_equal(["broken"], lines.map { |line| line.dig("plugin", "name") })
    end
  end

  # ledger: REQ-HOOK-2 reach
  def test_slash_hooks_shows_who_hooked_what_and_where_it_was_written
    with_mods("guard", cols: 120, rows: 40) do |screen, _server|
      ready(screen)
      ask(screen, "/hooks")
      screen.wait_for("All events", "the window of the hooks did not open")
      screen.wait_until("tool_call was not listed") { screen.text.include?("tool_call") }
      choose_row(screen, "tool_call")
      screen.wait_for("1. guard")
      screen.key(:enter)
      screen.wait_for("Plugin: guard")
      screen.wait_for("Esc close", "the window of the hook was not drawn")

      ["mods.rb:", "Blocks: yes", "Tools: bash", "Last run: not run yet", "Last error: none",
       "errors.jsonl", "State: on"].each { |part| assert_includes screen.text, part }
      close_levels(screen, 3)
      screen.wait_until("the window never closed") { !screen.text.include?("All events") }
      quit(screen)
    end
  end

  # ledger: REQ-HOOK-2 reach
  def test_disabled_hooks_are_told_at_the_start_and_in_the_window
    with_kept_folders do |home, project|
      write_settings(home, { "disableAllHooks" => true })
      with_mods("guard", calls(["c1", "bash", { command: "rm -r nothing" }]), says("answer-one"),
                home: home, project: project, cols: 120) do |screen, server|
        ready(screen)
        screen.wait_for("disableAllHooks is set in your settings", "the start never said the hooks are off")
        ask(screen, "go")
        allow_once(screen, "rm -r nothing")
        answered(screen, "answer-one")
        ask(screen, "/hooks")
        screen.wait_for("All hooks of plugins are off")

        refute_includes conversation(server.requests.last), "removing is not allowed"
        screen.key(:esc)
        screen.wait_until("the window never closed") { !screen.text.include?("All events") }
        quit(screen)
      end
    end
  end

  def test_suspending_takes_the_title_and_the_progress_back_and_coming_back_sets_them_again
    with_screen(shell: PTYScreen::JOB_SHELL, env: TerminalEnv::WINDOWS) do |screen, _server|
      ready(screen)
      wait_for_title(screen, /\Atlruby - \h{8} - project\z/)
      screen.key(:ctrl_z)
      screen.wait_for("STOPPED", "tlruby never stopped")

      assert_includes screen.output.split("STOPPED").first, TerminalEnv::TAKEN_BACK
      screen.type("\r")
      screen.wait_until("the title was not set again") { screen.output.scan(TerminalEnv::SAVED).size == 2 }
      wait_for_title(screen, /\Atlruby - \h{8} - project\z/)
    end
  end

  def test_the_external_editor_gets_the_terminal_without_the_title_of_tlruby
    editor = File.expand_path("../support/tui_editor", __dir__)
    with_screen(env: TerminalEnv::WINDOWS.merge("EDITOR" => editor)) do |screen, _server|
      ready(screen)
      screen.type("draft")
      input_shows(screen, "draft")
      screen.key(:ctrl_g)
      screen.wait_until("the editor's text never came back") { screen.input_lines == ["draft edited"] }
      screen.wait_until("the title was not set again") { screen.output.scan(TerminalEnv::SAVED).size == 2 }

      assert_operator screen.output.index(TerminalEnv::TAKEN_BACK), :<, screen.output.index("EDITOR-RUNNING")
      refute_includes screen.output, "IO::Buffer", "Ruby warned into the conversation"
    end
  end

  def test_a_crash_of_the_screen_takes_the_title_and_the_progress_back
    with_screen(says("boom", pause: 0.1), command: BROKEN_SCREEN, env: TerminalEnv::WINDOWS, cols: 120) do |screen, _|
      ready(screen)
      ask(screen, "break")
      screen.wait_for("DONE")

      assert_equal [TerminalEnv::WORKING, TerminalEnv::CLEAR], progress(screen)
      assert_operator screen.output.rindex(TerminalEnv::TAKEN_BACK), :>, screen.output.rindex("\e]0;tlruby")
    end
  end

  def test_print_mode_writes_neither_a_title_nor_progress
    with_screen(says("printed"), args: ["-p", "go"], env: TerminalEnv::WINDOWS) do |screen, _server|
      assert_equal 0, left(screen)
      assert_includes screen.output, "printed"
      refute_includes screen.output, "\e]9;4"
      refute_includes screen.output, "\e]0;"
    end
  end

  def test_the_settings_of_the_terminal_turn_off_the_title_and_the_progress
    off = { { "showTerminalProgress" => false } => [true, false],
            { "showTerminalTitle" => false } => [false, true],
            { "showTerminalTitle" => "no" } => [true, true] }
    off.each do |terminal, (titled, told)|
      with_home do |home|
        write_settings(home, { "terminal" => terminal })
        with_screen(says("answered", pause: 0.1), home: home, env: TerminalEnv::WINDOWS) do |screen, _server|
          ready(screen)
          ask(screen, "go")
          answered(screen, "answered")
          quit(screen)

          assert_equal [titled, told], [!titles(screen).empty?, !progress(screen).empty?], terminal.inspect
          assert_equal terminal.value?("no"), screen.output.include?("terminal.showTerminalTitle must be true or false")
        end
      end
    end
  end

  # Moves the choice of a list down to the row that begins with +name+.
  def choose_row(screen, name)
    20.times do
      break if screen.text.include?("→ #{name}")

      before = screen.text
      screen.type("\e[B")
      screen.wait_until("the choice never moved") { screen.text != before }
    end
    screen.key(:enter)
  end

  def test_a_hook_can_keep_the_session_from_being_left_moved_in_or_summarized
    with_kept_folders do |home, project|
      write_settings(home, { "compaction" => { "keepRecentTokens" => 100 } })
      with_mods("keeper", says("one-done"), says("two-done"), home: home, project: project,
                                                              cols: 120) do |screen, server|
        ready(screen)
        ask(screen, "first ask #{"word " * 200}")
        answered(screen, "one-done")
        ask(screen, "second ask #{"word " * 200}")
        answered(screen, "two-done")
        ask(screen, "/new")
        screen.wait_for("A plugin hook kept the session as it is", "/new was not kept")
        ask(screen, "/fork")
        screen.wait_for("Branch from turn")
        screen.key(:enter)
        screen.wait_until("the fork was not kept") { screen.text.scan("kept the session").size == 2 }
        ask(screen, "/tree")
        screen.wait_for("Session tree")
        screen.type(UP)
        screen.key(:enter)
        screen.wait_until("the move was not kept") { screen.text.scan("kept the session").size == 3 }
        ask(screen, "/compact")
        screen.wait_for("a plugin hook cancelled the summary", "the summary was not left out")

        assert_equal 2, server.requests.size
        assert_includes screen.text, "two-done"
        quit(screen)
      end
      assert_equal 1, session_files(home).size
    end
  end

  def test_hooks_hear_a_fork_a_move_in_the_tree_a_resume_and_a_new_thinking_level
    with_kept_folders do |home, project|
      ScreenFolder.make do |dir|
        heard = File.join(dir, "events")
        with_mods("recorder", says("one-done"), says("two-done"), home: home, project: project, cols: 120,
                                                                   env: { "TLRUBY_TEST_EVENTS" => heard }) do |screen, _|
          ready(screen)
          ask(screen, "first ask")
          answered(screen, "one-done")
          ask(screen, "second ask")
          answered(screen, "two-done")
          ask(screen, "/tree")
          screen.wait_for("Session tree")
          screen.type(UP)
          screen.key(:enter)
          screen.wait_for("Navigated to selected point")
          screen.key(:ctrl_c)
          ask(screen, "/fork")
          screen.wait_for("Branch from turn")
          screen.key(:enter)
          screen.wait_for("Forked to new session")
          screen.key(:ctrl_c)
          ask(screen, "/resume")
          screen.wait_for("Resume session")
          screen.key(:enter)
          screen.wait_for("Resumed session")
          screen.type("/thinking low")
          screen.key(:enter)
          screen.key(:enter)
          screen.wait_for("Thinking level: low")
          screen.type("/model claude-opus-4-8")
          screen.key(:enter)
          screen.key(:enter)
          screen.wait_for("Model: anthropic/claude-opus-4-8")
          quit(screen)
        end
        names = File.readlines(heard, chomp: true)

        ["session_before_tree", "session_tree", "session_before_fork", "session_shutdown fork", "session_start fork",
         "session_before_switch resume", "session_shutdown resume", "session_start resume",
         "thinking_level_select", "model_select set"].each { |line| assert_includes names, line }
      end
    end
  end

  def test_a_status_line_and_a_notice_of_a_plugin_are_drawn_and_a_hidden_message_is_only_sent
    with_mods("bar", says("answer-one"), cols: 100) do |screen, server|
      ready(screen)
      screen.wait_for("BAR claude-opus-5-5 · high", "the status line of the plugin was not drawn")
      screen.wait_for("a notice of a plugin", "the notice was not drawn")
      ask(screen, "hi")
      answered(screen, "answer-one")

      assert_includes conversation(server.requests.last), "a hidden word"
      refute_includes screen.text, "a hidden word"
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 (reach)
  def test_the_screen_takes_the_theme_of_a_light_terminal_and_the_setting_overrides_it
    light = { "?u" => "\e[?0u", "c" => "\e[?62;22c", "11?" => "\e]11;rgb:fdfd/f6f6/e3e3\a" }
    ScreenFolder.make do |home|
      with_screen(says("# A title"), home: home, terminal: light) do |screen, _server|
        ready(screen)
        ask(screen, "one")
        screen.wait_for("A title")
        screen.wait_until("the light theme was not taken") { rule_colour(screen) == 241 }
        quit(screen)
      end
      File.write(File.join(home, ".tlruby", "agent", "settings.json"), %({"theme": "dark"}))
      with_screen(home: home, terminal: light) do |screen, _server|
        ready(screen)
        screen.wait_until("the setting did not win") { rule_colour(screen) == 8 }
        quit(screen)
      end
    end
  end

  # ledger: REQ-THEME-2 (reach)
  def test_slash_theme_previews_and_the_next_run_keeps_the_global_one
    ScreenFolder.make do |home|
      file = File.join(home, ".tlruby", "agent", "settings.json")
      with_screen(home: home) do |screen, server|
        ready(screen)
        ask(screen, "/theme")
        screen.wait_for("one-light", "the list of themes never opened")
        screen.type("\e[B")
        screen.wait_until("moving showed nothing") { rule_colour(screen) == 241 }
        screen.key(:esc)
        screen.wait_until("Esc did not bring the theme back") { rule_colour(screen) == 8 }
        ask(screen, "/theme")
        screen.wait_for("one-light")
        screen.type("\e[B")
        screen.key(:enter)
        screen.wait_for("Theme: light")
        refute_path_exists file, "a theme for this session was saved"
        ask(screen, "/theme global light")
        screen.wait_until("the theme was not saved") { File.exist?(file) }

        assert_empty server.requests, "/theme was sent to the model"
        refute_includes screen.output, "warning:", "saving the theme warned on the screen"
        quit(screen)
      end

      assert_equal "light", JSON.parse(File.read(file))["theme"]
      with_screen(home: home) do |screen, _server|
        ready(screen)
        screen.wait_until("the saved theme was not taken") { rule_colour(screen) == 241 }
        quit(screen)
      end
    end
  end

  # ledger: REQ-THEME-1 (reach)
  def test_the_system_theme_follows_a_terminal_that_turns_dark_while_in_use
    answers = { "?u" => "\e[?0u", "c" => "\e[?62;22c", "11?" => "\e]11;rgb:fdfd/f6f6/e3e3\a",
                "996n" => "\e[?997;2n" }
    with_screen(says("# A heading"), env: { "COLORFGBG" => nil, "COLORTERM" => nil },
                                     terminal: answers) do |screen, _server|
      ready(screen)
      screen.wait_until("the light theme was not drawn") do
        rule_colour(screen) == 241 && status_colour(screen) == 89
      end
      ask(screen, "one")
      screen.wait_for("A heading")
      # The report makes tlruby ask for the colour, which is what it follows.
      answers["11?"] = "\e]11;rgb:1e1e/1e1e/2e2e\a"
      screen.type("\e[?997;1n")
      screen.wait_until("the theme did not follow the terminal") do
        rule_colour(screen) == 8 && status_colour(screen) == 217
      end

      assert_equal([""], screen.input_lines.map(&:strip))
      quit(screen)
    end
  end

  # The palette number of the rule over the input box: dim, which the theme
  # gives.
  def rule_colour(screen)
    row = screen.lines.index { _1.start_with?("───") }
    row && screen.styled.fetch(row).first[1].fg
  end

  # The palette number of the model's name in the status area, at the bottom.
  def status_colour(screen)
    row = screen.lines.rindex { _1.include?("Opus") }
    row && screen.styled.fetch(row)[screen.lines.fetch(row).index("Opus")][1].fg
  end

  def test_hooks_hear_the_session_being_named_left_and_a_shell_line_answered
    ScreenFolder.make do |dir|
      heard = File.join(dir, "events")
      with_mods("recorder,guard", says("answer-one"), env: { "TLRUBY_TEST_EVENTS" => heard },
                                                      cols: 120) do |screen, _server|
        ready(screen)
        ask(screen, "one")
        answered(screen, "answer-one")
        ask(screen, "!secret")
        screen.wait_for("answered by a hook", "the hook did not answer the shell line")
        ask(screen, "/name later")
        screen.wait_for("Session name set: later")
        ask(screen, "/new")
        screen.wait_for("New session started")
        quit(screen)
      end
      names = File.readlines(heard, chomp: true)

      ["session_start startup", "input interactive", "agent_settled", "session_info_changed later",
       "session_before_switch new", "session_shutdown new", "session_start new", "session_shutdown quit"].each do |line|
        assert_includes names, line
      end
    end
  end

  # Yields a project on the branch +name+, as the files of its repository say.
  def with_branch(name = "feature/stage1")
    ScreenFolder.make do |project|
      FileUtils.mkdir_p(File.join(project, ".git"))
      File.write(File.join(project, ".git", "HEAD"), "ref: refs/heads/#{name}\n")
      yield project
    end
  end

  def top_of_the_box(screen) = screen.lines.index { |line| line.start_with?("───") }

  # ledger: REQ-STATUS-1 reach
  def test_the_status_area_shows_the_model_the_branch_the_context_the_cache_and_the_cost
    usage = { input_tokens: 1_000, cache_read_input_tokens: 9_000, output_tokens: 1 }
    reply = FakeLLM.reply([FakeLLM.message_start(usage), *FakeLLM.text_block(0, "answer-one"), *FakeLLM.message_end],
                          pause: 0.3)
    with_branch do |project|
      with_screen(reply, project: project, rows: 30) do |screen, _server|
        ready(screen)
        screen.wait_for("⎇ feature/stage1", "the branch is missing from the status area")
        screen.wait_for("◆ Opus 5.5 high", "the model is missing from the status area")
        screen.wait_for("$0.00", "nothing spent yet was not said")
        box = top_of_the_box(screen)
        ask(screen, "hello")
        screen.type("next")
        screen.wait_until("the draft never showed") { screen.input_lines == ["next"] }
        assert_equal box, top_of_the_box(screen), "typing while a reply arrives moved the input box"
        answered(screen, "answer-one")
        screen.wait_for("cache 90%", "the cache share was never shown")

        # While the answer is written the row has less room for the figures.
        screen.wait_until("the figures of the context never showed whole") do
          screen.lines[-2].include?("1% 10k/1.0M")
        end
        assert_match(/\$0\.01 +cache 90%/, screen.lines[-1])
        assert_equal box, top_of_the_box(screen), "the reply's figures moved the input box"
        screen.key(:ctrl_c)
        ask(screen, "/new")
        screen.wait_for("New session started")
        screen.wait_until("a new session kept the figures of the old one") do
          screen.lines[-1].include?("$0.00") && !screen.lines[-2].include?("10k") && !screen.lines[-1].include?("cache")
        end
        screen.type(CTRL_P)
        screen.wait_until("the new model was never shown") do
          screen.lines[-2].include?("◆") && !screen.lines[-2].include?("Opus 5.5")
        end
        quit(screen)
      end
    end
  end

  # ledger: REQ-STATUS-1 reach
  def test_a_branch_moved_in_the_external_editor_shows_when_the_terminal_comes_back
    with_branch do |project|
      editor = File.join(project, "move-the-branch")
      File.write(editor, "#!/bin/sh\necho 'ref: refs/heads/moved' > '#{File.join(project, ".git", "HEAD")}'\n")
      File.chmod(0o755, editor)
      with_screen(env: { "VISUAL" => editor }, project: project) do |screen, _server|
        ready(screen)
        screen.wait_for("⎇ feature/stage1")
        screen.key(:ctrl_g)
        screen.wait_for("⎇ moved", "the branch stayed as it was")
        quit(screen)
      end
    end
  end

  # ledger: REQ-STATUS-1 reach
  def test_a_low_screen_has_one_row_of_status
    with_branch do |project|
      with_screen(says("answer-one"), project: project, rows: 12) do |screen, _server|
        ready(screen)
        screen.wait_for("⎇ feature/stage1")
        ask(screen, "hello")
        screen.wait_until("the cost never joined the row") do
          screen.lines.last.include?("⎇ feature/stage1") && screen.lines.last.include?("$0.00")
        end
        quit(screen)
      end
    end
  end

  # ledger: REQ-STATUS-1 reach
  def test_the_status_area_stays_when_the_hooks_of_plugins_are_disabled_and_goes_by_its_own_setting
    with_branch do |project|
      with_home do |home|
        settings = File.join(home, ".tlruby", "agent", "settings.json")
        FileUtils.mkdir_p(File.dirname(settings))
        File.write(settings, JSON.generate("disableAllHooks" => true))
        with_screen(home: home, project: project) do |screen, _server|
          ready(screen)
          screen.wait_for("◆ Opus 5.5", "disableAllHooks turned off a built-in mod")
          quit(screen)
        end
        File.write(settings, JSON.generate("statusArea" => { "enabled" => false }))
        with_screen(home: home, project: project) do |screen, _server|
          ready(screen)
          screen.wait_until("the plain line never showed") { screen.lines.last.include?("claude-opus-5-5 · high") }
          refute_match(/◆|⎇|cache/, screen.lines.last(3).join)
          quit(screen)
        end
      end
    end
  end

  # ledger: REQ-STATUS-2 reach
  def test_the_rate_limit_of_a_response_is_shown_with_the_time_until_it_starts_over
    headers = { "anthropic-ratelimit-tokens-limit" => "1000", "anthropic-ratelimit-tokens-remaining" => "410",
                "anthropic-ratelimit-tokens-reset" => (Time.now + 7980).utc.strftime("%Y-%m-%dT%H:%M:%SZ") }
    events = FakeLLM.text_events("answer-one").map { |event| FakeLLM.sse(event) }
    with_screen(FakeLLM.raw(*events, headers: headers), rows: 30) do |screen, _server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for(/rate 59% · 2h 1[23]m/, "the limit was never shown")
      quit(screen)
    end
  end

  # ledger: REQ-STATUS-2 reach
  def test_a_wait_for_a_usage_limit_is_shown_in_the_status_area
    with_screen(limited(90), rows: 30) do |screen, _server|
      ready(screen)
      ask(screen, "hello")
      screen.wait_for("esc to stop waiting", "the wait lost its key")
      screen.wait_for(/usage 100% · 0h [12]m used up/, "the limit waited for was not in the status area")
      screen.key(:esc)
      screen.wait_until("the limit stayed after the wait ended") { !screen.text.include?("used up") }
      quit(screen)
    end
  end

  # The event a status area reads is any plugin's to hear.
  def test_any_plugin_is_told_the_values_of_the_conversation_and_one_that_raises_stops_nothing
    with_mods("bad_values,values", says("answer-one"), rows: 30, cols: 100) do |screen, _server|
      ready(screen)
      screen.wait_for("told anthropic of 1000000 for Claude Opus 5.5", "the values never came")
      screen.wait_for("holds nil, cost 0.0")
      ask(screen, "hello")
      answered(screen, "answer-one")
      screen.wait_for(/holds 17, cost 0\.0\d*[1-9]/, "the reply was not told of")
      quit(screen)
    end
  end

  # Job control that brings a stopped tlruby back twice.
  TWO_STOPS = 'set -m; stty -g; "$@"; echo STOPPED; read line; fg >/dev/null; echo STOPPED; read line; ' \
              'fg >/dev/null; echo "EXIT $?"; stty -g; echo DONE; read line'

  # The terminal has come back +times+ times: a plugin was told so, and the
  # title was taken back once for each and set again.
  def came_back(screen, times)
    screen.wait_for("back #{times}", "return #{times} was not counted")
    screen.wait_until("the title was not set again") { screen.output.scan(TerminalEnv::SAVED).size == times + 1 }
    assert_equal times, screen.output.scan(TerminalEnv::TAKEN_BACK).size
  end

  def stopped(screen, times)
    screen.wait_until("tlruby never stopped") { screen.output.scan("STOPPED").size == times }
    screen.type("\r")
  end

  def test_the_editor_a_suspend_and_a_stop_from_outside_each_count_once_and_give_the_title_back_once
    editor = File.expand_path("../support/tui_editor", __dir__)
    env = TerminalEnv::WINDOWS.merge("EDITOR" => editor)
    with_mods("values", env: env, shell: TWO_STOPS, rows: 30, cols: 100) do |screen, _server|
      ready(screen)
      came_back(screen, 0)
      screen.key(:ctrl_g)
      came_back(screen, 1)
      screen.key(:ctrl_z)
      stopped(screen, 1)
      came_back(screen, 2)
      Process.kill(:TSTP, screen.command_pid)
      stopped(screen, 2)
      came_back(screen, 3)
      # Continued without a stop of its own, as after one that cannot be caught.
      Process.kill(:CONT, screen.command_pid)
      came_back(screen, 4)
      quit(screen)

      assert_equal 5, screen.output.scan(TerminalEnv::TAKEN_BACK).size
      assert_equal 5, screen.output.scan(TerminalEnv::SAVED).size
    end
  end
end


