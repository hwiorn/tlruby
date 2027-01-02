# frozen_string_literal: true

require "test_helper"
require "ratatui"
require "tlruby"
require "support/tui_session"
require "support/approved_operations"

# The full screen of tlruby. All but the frame cost runs the real command in a
# pseudo terminal against the fake model server.
class AppTest < Minitest::Test
  include TUISession
  include ApprovedOperations

  SUPPORT = File.expand_path("../support", __dir__)
  EDITOR = File.join(SUPPORT, "tui_editor")
  MARKDOWN = "## Title\n\n- first item\n- second item\n\n```ruby\nputs 1\n```\n\nUse `x` now.\n\n| a | b |\n"

  def wrapper(name) = File.join(SUPPORT, name)

  def bash(command, id: "c1") = [id, "bash", { command: command }]

  def rules(screen) = screen.lines.grep(/\A───/)

  # ledger: REQ-TUI-1 "80x24 화면"
  def test_an_80x24_screen_shows_the_conversation_the_input_box_and_the_status_line
    with_screen(says("Hel", "lo there")) do |screen, server|
      ready(screen, "answer never appeared on screen")
      ask(screen, "say hello")
      answered(screen, "Hello there")

      assert_equal 1, server.requests.size
      assert_operator screen.row_of("say hello"), :<, screen.row_of("Hello there")
      assert_equal ["─" * 80] * 2, rules(screen).last(2).map(&:rstrip)
      assert_equal [""], screen.input_lines
      screen.wait_for("cache 0%", "the tokens never appeared")
      status, figures = screen.lines.last(2)
      ["◆ Opus 5.5 high", "0% 17/1.0M"].each { |part| assert_includes status, part }
      assert_includes figures, "$0.00"
    end
  end

  # ledger: REQ-TUI-1 "20x5의 아주 작은 화면"
  def test_a_20x5_screen_still_takes_input_and_shows_the_answer
    with_screen(says("fine"), cols: 20, rows: 5) do |screen, _server|
      ready(screen)
      screen.type("a question that is longer than the screen")
      input_shows(screen, "screen")
      assert_equal 5, screen.lines.size
      screen.key(:enter)
      answered(screen, "fine")

      assert_equal 2, rules(screen).size
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end

  # ledger: REQ-TUI-1 "한글과 이모지"
  def test_korean_and_emoji_stay_aligned
    long = "가나다라마바사아자차카타파하" * 7
    with_screen(says("반갑습니다 🙂 é 끝\n\n", long)) do |screen, _server|
      ready(screen)
      screen.type("한글🙂")
      input_shows(screen, "한글🙂")
      assert_equal [6, screen.row_of("한글🙂")], screen.cursor
      screen.key(:left)
      screen.wait_until("the cursor did not step over the emoji") { screen.cursor[0] == 4 }
      screen.key(:enter)
      answered(screen, "반갑습니다 🙂 é 끝")

      wrapped = -> { screen.lines.map(&:strip).grep(/\A[가-힣]+\z/) }
      screen.wait_until("the long line never appeared whole") { wrapped.call.join == long }
      assert_operator wrapped.call.size, :>=, 2
      assert_equal ["─" * 80] * 2, rules(screen).last(2).map(&:rstrip)
    end
  end

  # ledger: REQ-TUI-1 "실행 중 크기 변경"
  def test_resizing_while_an_answer_streams_redraws_to_the_new_size
    with_screen(long_answer(300, pause: 0.005)) do |screen, _server|
      ready(screen)
      ask(screen, "count")
      answered(screen, "word50 ")
      screen.resize(50, 14)
      screen.wait_until("the screen never took the new width") { rules(screen).last.to_s.rstrip == "─" * 50 }
      screen.resize(100, 30)
      answered(screen, "the-end")

      assert_equal ["─" * 100] * 2, rules(screen).last(2).map(&:rstrip)
      screen.wait_until("the model is not named in its row") { screen.lines[-2].include?("◆ Opus 5.5") }
      assert_includes screen.text, "word300"
    end
  end

  # ledger: REQ-TUI-1 "터미널이 아닌 곳에서 실행"
  def test_without_a_terminal_the_screen_is_not_opened
    report = File.join(SUPPORT, "report_screen_code.rb")
    env = { "RUBYOPT" => "#{ENV.fetch("RUBYOPT", "")} -r#{report}" }
    FakeLLM.run(text: "plain answer") do |url, _server|
      [["-p", "hi"], ["hi"]].each do |argv|
        out, err, status = FakeLLM.tlruby(url, *argv, env: env)

        assert_equal ["plain answer\n", 0], [out, status.exitstatus], argv.inspect
        assert_includes err, "screen code: 0\n", argv.inspect
        refute_includes "#{out}#{err}", "\e", argv.inspect
      end
      out, err, status = FakeLLM.tlruby(url, "--version", env: env)
      assert_equal ["tlruby #{TLRuby::VERSION}\n", "screen code: 0\n", 0], [out, err, status.exitstatus]
    end
  end

  # ledger: REQ-TUI-1 "모델 출력에 든 터미널 제어 문자"
  def test_control_characters_from_outside_never_reach_the_terminal
    hostile = "\e]52;c;SGVsbG8=\a\e[?1049l\u009b31m"
    printing = "printf '\\033]52;c;VE9PTA==\\007\\033[?1049lvisible-three\\n'"
    first = [FakeLLM.message_start, *FakeLLM.text_block(0, "visible-one #{hostile}visible-two"),
             *FakeLLM.tool_block(1, "c1", "bash", { command: printing }),
             *FakeLLM.tool_block(2, "c2", "read", { path: "evil#{hostile}name" }), *FakeLLM.message_end("tool_use")]
    # The error text carries the control characters themselves.
    refused = FakeLLM.raw("visible-four #{hostile}", status: 400)
    with_screen(FakeLLM.reply(first), refused) do |screen, _server|
      ready(screen)
      ask(screen, "show me")
      allow_once(screen, printing)
      answered(screen, "visible-four")

      ["visible-one", "visible-two", "visible-three", "evil", "name"].each { |part| assert_includes screen.text, part }
      # A sequence goes as a whole: the screen library would only drop the
      # escape and show the rest.
      ["SGVsbG8=", "]52;c;UVVF", "[?1049l31m"].each { |rest| refute_includes screen.text.sub(/Error: 400.*/m, ""), rest }
      assert screen.lines.grep(/VE9PTA/).all? { |line| line.include?("$ printf") }
      refute_includes screen.text[/Error: 400.*/m], "]52;"
      assert_empty screen.osc.grep(/\A52;/)
      refute_includes screen.output, "\e]52"
      refute_includes screen.output, "\u009b"
      refute_includes screen.output, "\e[?1049l"
      assert screen.alternate?
    end
  end

  # What the frames of a scene of support/frame_times.rb took and showed.
  def frames(scene)
    script = File.join(SUPPORT, "frame_times.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", script, scene, chdir: ProjectCopy::ROOT)
    assert_predicate status, :success?, err
    JSON.parse(out)
  end

  # ledger: REQ-TUI-1 "프레임당 8ms 이하"
  def test_a_frame_of_a_long_conversation_takes_at_most_8_milliseconds
    drawn = frames("long_answer")

    assert_includes drawn.fetch("shown"), "more298"
    result = timing("frame", drawn.fetch("times"))
    assert_time(result.median, :<=, 8.0)
    assert_time(result.p95, :<=, 8.0)
  end

  def test_a_frame_with_the_status_area_takes_at_most_8_milliseconds
    drawn = frames("status_area")

    assert_includes drawn.fetch("shown"), "more298"
    assert_includes drawn.fetch("shown"), "48% 483k/1.0M", "the status area was dropped or drew nothing"
    result = timing("frame with the status area", drawn.fetch("times"))
    assert_time(result.median, :<=, 8.0)
    assert_time(result.p95, :<=, 8.0)
  end

  def test_two_thousand_messages_cost_little_memory_and_frame_time
    drawn = frames("many_messages")

    assert_includes drawn.fetch("shown"), "answer 999"
    puts "2000 messages: resident memory grew #{drawn.fetch("grown")} kB"
    assert_operator drawn.fetch("grown"), :<=, 40_000
    assert_time(timing("frame after 2000 messages", drawn.fetch("times")).p95, :<=, 8.0)
  end

  def test_no_size_of_terminal_breaks_a_frame
    require "tlruby/tui/app"
    require "tlruby/agent/events"
    require "tlruby/llm/message"
    app = TLRuby::TUI::App.new(cwd: "/tmp/project", model: MODEL, thinking: "high")
    app.receive(event("message_end", TLRuby::LLM::UserMessage.new(content: "한글 질문 🙂")))
    app.receive(event("message_end", assistant(MARKDOWN)))
    app.handle({ type: :paste, text: "a draft\nof two lines 한글" })

    [[0, 0], [1, 0], [0, 1], [1, 1], [2, 2], [80, 1], [80, 2], [80, 3], [2, 24], [5, 4]].each do |width, height|
      app.draw(Ratatui::Terminal.test(width, height))
    end
  end

  def event(type, message) = TLRuby::Agent::Event.new(type: type, message: message)

  def assistant(text)
    TLRuby::LLM::AssistantMessage.new(model: MODEL, content: [TLRuby::LLM::Text.new(text)], stop_reason: "stop")
  end

  def test_markdown_is_shown_as_headings_lists_code_and_tables
    with_screen(says(*MARKDOWN.each_char.each_slice(3).map(&:join))) do |screen, _server|
      ready(screen)
      ask(screen, "format")
      answered(screen, "└─────┴─────┘")

      shown = screen.lines.map(&:rstrip)
      ["Title", "- first item", "- second item", "│ puts 1", "│ a   │ b   │", "Use x now."].each do |line|
        assert_includes shown.map { |row| row.delete_suffix("copy").rstrip.delete_prefix(" ") }, line
      end
      refute_includes screen.text, "## Title"
      refute_includes screen.text, "`x`"
    end
  end

  def test_thinking_and_tool_calls_are_shown_with_their_state_and_a_part_of_their_output
    listing = "printf 'row%s\\n' 1 2 3 4 5 6 7 8"
    thought = [FakeLLM.message_start,
               *FakeLLM.block(0, { type: "thinking", thinking: "", signature: "" },
                              { type: "thinking_delta", thinking: "let me count" }),
               *FakeLLM.tool_block(1, "c1", "bash", { command: listing }),
               *FakeLLM.tool_block(2, "c2", "read", { path: "no-such-file" }), *FakeLLM.message_end("tool_use")]
    with_screen(FakeLLM.reply(thought), says("counted")) do |screen, _server|
      ready(screen)
      ask(screen, "count")
      allow_once(screen, listing)
      answered(screen, "counted")

      shown = screen.lines.map { |line| line.rstrip.delete_suffix("copy").strip }
      assert(shown.any? { |line| line.start_with?("◇Thought for") && line.end_with?("let me count") })
      assert(shown.any? { |line| line.include?("◆ ran") && line.include?("$ printf") })
      assert(shown.any? { |line| line.include?("read no-such-file") && line.include?("◆ err") })
      assert_includes shown, "row8"
      refute_includes shown, "row1"
      assert(shown.any? { |line| line.include?("more lines") })
    end
  end

  def test_the_status_line_says_what_is_running
    with_screen(calls(bash("sleep 30"))) do |screen, _server|
      ready(screen)
      ask(screen, "wait")
      screen.wait_until("the running command never showed in the status line") do
        screen.lines[-2].include?("bash")
      end

      assert(screen.lines.any? { |line| line.include?("$ sleep 30") && line.include?("◆ run") })
    end
  end

  def test_retries_are_shown
    overloaded = FakeLLM.raw('{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}', status: 529)
    retries = [overloaded, overloaded, says("recovered")]
    with_screen(*retries, command: wrapper("tlruby_with_short_retries")) do |screen, _server|
      ready(screen)
      ask(screen, "try")
      answered(screen, "recovered")

      assert_includes screen.text, "retry 1 of 3"
    end
  end

  def test_a_limit_that_ends_the_run_is_shown
    reply = calls(["c1", "read", { path: "note.txt" }])
    with_screen(reply, command: wrapper("tlruby_with_limits")) do |screen, _server, project|
      File.write(File.join(project, "note.txt"), "a note\n")
      ready(screen)
      ask(screen, "read it")
      answered(screen, "token limit of 10 reached")
    end
  end

  def test_a_continued_session_shows_what_was_said_before
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      FakeLLM.run(text: "earlier answer") do |url, _server|
        FakeLLM.tlruby(url, "-p", "earlier question", home: home, chdir: project)
      end
      with_screen(args: ["-c"], home: home, project: project) do |screen, server|
        answered(screen, "earlier answer")

        assert_includes screen.text, "earlier question"
        assert_empty server.requests
      end
    end
  end

  def test_nothing_is_drawn_while_idle
    with_screen(says("done")) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      answered(screen, "done")
      screen.wait_for("cache 0%")
      sleep patient(0.5)
      before = screen.bytes
      sleep 1.0

      assert_equal before, screen.bytes
    end
  end

  def test_frames_are_drawn_as_synchronized_updates
    with_screen(says("done")) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      answered(screen, "done")

      assert_includes screen.output, "\e[?2026h"
      # A frame may still be arriving, so the two are counted until they agree.
      screen.wait_until("a synchronized update was never ended") do
        screen.output.scan("\e[?2026h").size == screen.output.scan("\e[?2026l").size
      end
    end
  end

  # The bottom of the screen and the banner name the folder, which may hold the
  # letters of a short answer: a test must not take them for the answer.
  def test_a_short_answer_is_waited_for_although_the_folder_name_holds_its_letters
    ScreenFolder.make do |base|
      project = File.join(base, "look")
      with_screen(says("ok", pause: 0.3), project: project) do |screen, server|
        ready(screen)
        ask(screen, "say it")
        answered(screen, "ok")

        assert_equal 1, server.requests.size
      end
    end
  end

  def test_the_line_can_be_edited_and_broken_before_it_is_sent
    with_screen do |screen, server|
      ready(screen)
      screen.type("hello")
      input_shows(screen, "hello")
      2.times { screen.key(:left) }
      screen.key(:delete)
      input_shows(screen, "helo")
      screen.key(:right)
      screen.type("!x")
      screen.key(:backspace)
      input_shows(screen, "helo!")
      screen.key(:newline)
      screen.type("second")
      screen.key(:shift_enter)
      screen.type("third")
      input_shows(screen, "helo!\nsecond\nthird")
      assert_empty server.requests
      screen.key(:enter)
      answered(screen, "ok")

      sent = server.requests.first.json.fetch("messages").last.fetch("content")[0].fetch("text")
      assert_equal "helo!\nsecond\nthird", sent
    end
  end

  def test_pasted_lines_stay_in_the_input_box
    with_screen do |screen, server|
      ready(screen)
      screen.type("\e[200~one\rtwo\r\nthree\nfour\e[201~")
      input_shows(screen, "one\ntwo\nthree\nfour")
      sleep patient(0.3)

      assert_empty server.requests
    end
  end

  def test_ctrl_c_clears_the_input_and_twice_quits
    with_screen do |screen, _server|
      ready(screen)
      screen.type("draft")
      input_shows(screen, "draft")
      screen.key(:ctrl_c)
      screen.wait_until("the draft stayed") { screen.input_lines == [""] }
      # Past the time in which a second Ctrl+C quits.
      sleep 2.1
      screen.key(:ctrl_c)
      screen.type("still here")
      input_shows(screen, "still here")
      screen.key(:ctrl_c)
      screen.key(:ctrl_c)

      assert_equal 0, left(screen)
    end
  end

  def test_ctrl_d_deletes_ahead_and_quits_on_an_empty_line
    with_screen do |screen, _server|
      ready(screen)
      screen.type("ab")
      screen.key(:left)
      screen.key(:ctrl_d)
      screen.wait_until("ctrl+d did not delete") { screen.input_lines == ["a"] }
      screen.key(:backspace)
      screen.key(:ctrl_d)

      assert_equal 0, left(screen)
    end
  end

  # The role and text of each message the sessions under +home+ keep, in order.
  def session_messages(home)
    Dir.glob(File.join(home, ".tlruby", "agent", "sessions", "**", "*.jsonl")).flat_map { |path| File.readlines(path) }
       .map { |line| JSON.parse(line) }.select { |entry| entry["type"] == "message" }.map do |entry|
         message = entry.fetch("message")
         content = message.fetch("content")
         text = content.is_a?(String) ? content : content.filter_map { |block| block["text"] }.join
         [message.fetch("role"), text[0, 11]]
       end
  end

  def test_a_message_sent_during_a_run_steers_it
    ScreenFolder.make do |home|
      with_screen(long_answer(200, pause: 0.01), says("steered"), home: home) do |screen, server|
        ready(screen)
        ask(screen, "count")
        answered(screen, "word10")
        ask(screen, "more please")
        screen.wait_for(/^ more please(?: · esc to edit|\s*$)/)
        answered(screen, "steered")
        # The reply is on the screen while it streams; it is kept once the run ends.
        screen.wait_until("the run never ended") { !screen.lines[-2].include?("esc") }

        assert_equal 2, server.requests.size
        said, note = server.requests.last.json.fetch("messages").last(2).map { |one| one.fetch("content") }
        assert_equal "more please", said[0].fetch("text")
        assert_includes JSON.generate(note), "Work is open"
        refute_includes screen.text, "Steering:"
        refute_includes screen.text, "tlruby-note"
        assert_equal [["user", "count"], ["assistant", "word1 word2"], ["user", "more please"],
                      ["assistant", "steered"]], session_messages(home)
      end
    end
  end

  # Esc ends the answer for the message that waits. With none left, the next one
  # gives back what was asked.
  def test_cancelling_sends_the_steering_message_that_waits_at_once
    with_screen(long_answer(500, pause: 0.01), says("the second answer")) do |screen, server|
      ready(screen)
      ask(screen, "count")
      answered(screen, "word10")
      ask(screen, "more please")
      screen.wait_for(/^ more please(?: · esc to edit|\s*$)/)
      screen.key(:esc)
      answered(screen, "the second answer")

      assert_equal 2, server.requests.size
      assert_includes JSON.generate(server.requests.last.spoken["messages"]), "more please"
      screen.wait_until("the message came back as well") { screen.input_lines.map(&:strip) == [""] }
    end
  end

  # Runs +command+ behind a question and yields the screen once it is asked.
  def asking(command = "touch allowed")
    with_screen(calls(bash(command)), says("over"), command: wrapper("tlruby_asking")) do |screen, server, project|
      ready(screen)
      ask(screen, "do it")
      screen.wait_for("Approve this call?", "the question never appeared")
      marker = File.join(project, "allowed")
      refute File.exist?(marker)
      yield screen, server, marker
    end
  end

  # The window takes an answer once it was on the screen a short time.
  def settled = sleep(patient(0.7))

  def chosen(screen, choice)
    screen.wait_until("#{choice} is not chosen") { screen.lines.any? { |line| line.include?("→ #{choice}") } }
  end

  def test_a_question_of_a_plugin_shows_the_tool_and_is_answered_on_the_screen
    asking do |screen, _server, marker|
      assert_includes screen.text, "Run this command? touch allowed"
      assert_includes screen.text, "command: touch allowed"
      settled
      screen.type("\e[A")
      chosen(screen, "Yes")
      screen.key(:enter)
      allow_once(screen, "touch allowed")
      answered(screen, "over")
      assert File.exist?(marker)
    end
    asking do |screen, server, marker|
      settled
      screen.key(:enter)
      answered(screen, "over")
      refute File.exist?(marker)
      assert server.requests.last.json.fetch("messages").last.fetch("content")[0].fetch("is_error")
    end
  end

  def test_the_arrows_choose_an_answer_and_enter_then_gives_it
    asking do |screen, _server, marker|
      chosen(screen, "No")
      settled
      screen.type("\e[B")
      chosen(screen, "Yes")
      screen.type("\e[B")
      chosen(screen, "No")
      screen.type("\e[A")
      chosen(screen, "Yes")
      screen.key(:enter)
      allow_once(screen, "touch allowed")
      answered(screen, "over")

      assert File.exist?(marker)
    end
  end

  # What is typed as the question appears answers nothing and is kept.
  def test_typed_and_pasted_text_never_answers_and_stays_in_the_box
    asking do |screen, server, marker|
      screen.type("x\r\e[200~y\e[201~")
      input_shows(screen, "xy")
      settled

      refute File.exist?(marker)
      assert_equal 1, server.requests.size
      assert_includes screen.text, "Approve this call?"
      settled
      screen.key(:esc)
      answered(screen, "over")

      refute File.exist?(marker)
    end
  end

  def page_until(screen, message)
    # A frame may arrive in several reads. Send at most one key per
    # finished update so the next page cannot skip over the wanted row.
    previous = nil
    screen.wait_until(message) do
      frame = screen.output.rindex("\e[?2026l")
      next false if frame == previous

      previous = frame
      found = yield screen.text
      screen.type("\e[6~") unless found
      found
    end
  end

  def test_a_long_call_is_whole_in_the_question_and_scrolls
    asking("touch allowed # #{"x" * 4000}\e]52;c;UVVFUw==\a END") do |screen, _server, marker|
      # The last row of the window: with it the whole of it is drawn.
      screen.wait_for("PgUp/PgDn scroll")
      refute_includes screen.text, "END"
      # The question and the arguments show numbered controls. A third
      # copy at the bottom shows the exact, JSON-escaped command.
      page_until(screen, "the end of the command never showed") do |text|
        text.include?("END") && text.include?("<U+001B>]52")
      end
      assert_includes screen.text, "<U+001B>]52"
      page_until(screen, "the exact command never ended") { |text| text.include?('END"') && !text.include?("↓ more") }
      assert_includes screen.text, 'END"'
      refute_includes screen.output, "\e]52"
      settled
      screen.key(:enter)
      answered(screen, "over")
      refute File.exist?(marker)
    end
  end

  def test_esc_on_a_question_refuses_the_tool_and_the_run_goes_on
    asking do |screen, server, marker|
      settled
      screen.key(:esc)
      answered(screen, "over")

      refute File.exist?(marker)
      refute_includes screen.text, "Operation aborted"
      assert_equal 2, server.requests.size
    end
  end

  def test_images_of_a_message_that_was_not_sent_come_back_with_it_to_the_input_box
    { 1 => "[image #1]look at this", 2 => "[image #1][image #2]look at this" }.each do |count, box|
      ScreenFolder.make do |base|
        project = File.join(base, "project")
        Dir.mkdir(project)
        files = Array.new(count) { |number| "photo#{number}.png" }
        files.each { |name| File.binwrite(File.join(project, name), png(2, 2)) }
        args = [*files.map { |name| "@#{name}" }, "look at this"]
        with_screen(args: args, project: project, command: wrapper("tlruby_with_no_time")) do |screen, server|
          screen.wait_for("time limit of")
          input_shows(screen, box)

          assert_empty server.requests
        end
      end
    end
  end

  # A clipboard whose picture takes long to come.
  def with_slow_clipboard
    ScreenFolder.make do |dir|
      script = "case \"$1\" in\n--list-types) echo image/png ;;\n*) exec sleep 30 ;;\nesac"
      yield clipboard_of(dir, "wl-paste" => script)
    end
  end

  # ledger: REQ-TUI-9 "읽는 동안 화면이 멈추지 않음"
  def test_keys_are_taken_while_the_clipboard_is_read_and_esc_stops_the_reading
    with_slow_clipboard do |env|
      with_screen(env: env) do |screen, server|
        ready(screen)
        screen.type("look \x16")
        screen.wait_for("esc to cancel", "the reading was not said")
        screen.type("here")
        input_shows(screen, "look here")
        screen.key(:enter)
        screen.wait_for("press esc to cancel", "the message was not held")
        screen.key(:esc)
        screen.wait_gone("Reading the clipboard")

        assert_equal ["look here"], screen.input_lines
        assert_empty server.requests
      end
    end
  end

  # ledger: REQ-TUI-8 "1MB 붙여넣기가 화면을 100ms 넘게 멈추지 않음"
  def test_a_key_after_a_paste_of_a_megabyte_shows_at_once
    with_screen do |screen, _server|
      ready(screen)
      screen.type("\e[200~#{"word " * 200_000}\e[201~")
      input_shows(screen, "[paste #1 1000000 chars]")

      assert_time(keystrokes(screen, "ok").max, :<=, 100)
    end
  end

  def test_without_a_model_key_the_screen_opens_and_the_reason_is_shown
    with_screen(env: { "ANTHROPIC_API_KEY" => nil }) do |screen, server|
      ready(screen)
      screen.wait_for("No API key for anthropic yet.")
      screen.key(:ctrl_d)

      assert_equal 0, left(screen)
      assert_empty server.requests
    end
  end

  def test_with_a_broken_settings_file_the_reason_is_shown_and_no_screen_opens
    ScreenFolder.make do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby/agent"))
      File.write(File.join(home, ".tlruby/agent/settings.json"), "{")
      with_screen(home: home) do |screen, _server|
        # Read from the output: on a row the path may be cut, as a long one is.
        screen.wait_until("the reason was never said") { screen.output.include?("settings.json") }

        assert_equal 1, left(screen)
        refute_includes screen.output, "\e[?1049h"
      end
    end
  end

  def test_a_terminal_that_never_answers_about_the_keyboard_does_not_stop_the_start
    with_screen(says("ok"), says("later"), terminal: :silent) do |screen, _server|
      screen.wait_until("the screen never opened") { screen.alternate? }
      ask(screen, "hi")
      answered(screen, "ok", within: 5.0)

      assert_equal 0, screen.keyboard_pushes
      # What watches the question must not fire into the running screen.
      sleep 5.0
      ask(screen, "still there")
      answered(screen, "later")
    end
  end

  def test_a_terminal_that_answers_only_half_is_given_up_on_and_restored
    with_screen(terminal: :half) do |screen, _server|
      ready(screen)
      screen.key(:ctrl_c)
      screen.key(:ctrl_c)

      assert_equal 0, left(screen)
    end
  end

  # A command that waits for the file "NAME.release", with a child in its group
  # that ignores TERM and waits for the same. Each writes a file only once it is
  # released, and ends by itself after a minute if it never is.
  HELD = <<~'SH'
    sh -c 'trap "" TERM; echo $$ > "$1.child"; n=0
      while [ ! -e "$1.release" ] && [ $n -lt 1200 ]; do sleep 0.05; n=$((n+1)); done
      if [ -e "$1.release" ]; then echo late > "$1.child-wrote"; fi' sh "$name" > /dev/null 2>&1 &
    echo $$ > "$name.pid"
    n=0
    while [ ! -e "$name.release" ] && [ $n -lt 1200 ]; do
      if [ -e "$name.ping" ]; then echo pong > "$name.pong"; fi
      sleep 0.05
      n=$((n+1))
    done
    if [ -e "$name.release" ]; then echo late > "$name.wrote"; echo "$name-released"; fi
    wait
  SH

  def held(name) = "name=#{name}; . ./held.sh"

  # Starts a command of the model and a private one of the user, and yields the
  # screen, the project, the home and the process groups of both. Nothing of
  # either is left afterwards, whatever fails.
  def with_two_held_commands(terminal, command: nil)
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, project])
      File.write(File.join(project, "held.sh"), HELD)
      approve_operation(home, project, "bash", { command: held("model") })
      with_screen(calls(bash(held("model"))), says("all-finished"), home: home, project: project,
                  env: { "VISUAL" => "/bin/true" }, terminal: terminal,
                  **(command ? { command: command } : {})) do |screen, _server|
        groups = []
        begin
          ready(screen)
          ask(screen, "go")
          groups << started(project, "model")
          ask(screen, "!!#{held("mine")}")
          groups << started(project, "mine")
          yield screen, project, home, groups
        ensure
          release(project, "model", "mine")
          groups.each { |group| end_group(group) }
        end
      end
    end
  end

  # The process group of a held command, once it and its child both run.
  def started(project, name)
    command_started(File.join(project, "#{name}.child"))
    command_started(File.join(project, "#{name}.pid"))
  end

  def release(project, *names) = names.each { |name| FileUtils.touch(File.join(project, "#{name}.release")) }

  def written(project) = Dir.children(project).grep(/wrote\z/).sort

  def end_group(group)
    Process.kill(:KILL, -group) if group_alive?(group)
  rescue Errno::ESRCH
    # It ended between the look and the signal.
  end

  # The groups still alive once they had +within+ seconds to end.
  def survivors(groups, within: 3.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Patience.patient(within)
    sleep 0.02 while groups.any? { |group| group_alive?(group) } &&
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    groups.select { |group| group_alive?(group) }
  end

  # A command nobody of tlruby's started, which it has to leave alone.
  def with_unrelated_command(project)
    group = Process.spawn("/bin/sh", "-c", held("control"), chdir: project, pgroup: true, %i[out err] => File::NULL)
    waiter = Process.detach(group)
    begin
      started(project, "control")
      yield group
    ensure
      release(project, "control")
      end_group(group) unless waiter.join(Patience.patient(3.0))
    end
  end

  # ledger: REQ-FOLLOW-31
  # allium: emergency-screen-command-ownership
  def test_an_emergency_exit_after_the_editor_ends_both_running_commands
    answers = PTYScreen::ANSWERS.fetch(:kitty).dup
    stuck = File.expand_path("../support/tlruby_with_stuck_screen", __dir__)
    with_two_held_commands(answers, command: stuck) do |screen, project, home, groups|
      with_unrelated_command(project) do |unrelated|
        answers.delete("c")
        screen.key(:ctrl_g)
        # The watch's deadline, the grace of TERM before KILL, and slack. The
        # message on stderr is not looked for: a run keeps stderr for itself.
        screen.wait_for("DONE", "tlruby hung on a half answer", within: 15.0)
        assert_equal 1, left(screen)
        log = File.read(File.join(home, ".tlruby", "agent", "logs", "errors.jsonl"))
        assert_includes log, "the terminal did not answer; tlruby ended"

        alive = survivors(groups)
        release(project, "model", "mine")
        survivors(groups)

        assert_equal [], written(project), "commands wrote after tlruby had exited"
        assert_equal [], alive, "owned process groups outlived tlruby"
        assert group_alive?(unrelated), "the unrelated command was ended"
        release(project, "control")
        assert_equal [], survivors([unrelated])
        assert_equal %w[control.child-wrote control.wrote], written(project)
      end
    end
  end

  # ledger: REQ-FOLLOW-31
  # allium: emergency-screen-command-ownership
  def test_a_successful_editor_return_preserves_both_commands_until_quit
    with_two_held_commands(PTYScreen::ANSWERS.fetch(:kitty)) do |screen, project, _home, groups|
      entered = screen.output.scan("\e[?1049h").size
      screen.key(:ctrl_g)
      screen.wait_until("the screen never came back from the editor") do
        screen.output.scan("\e[?1049h").size > entered && screen.alternate? && screen.keyboard_pushes == 1
      end
      %w[model mine].each do |name|
        FileUtils.touch(File.join(project, "#{name}.ping"))
        screen.wait_until("#{name} did no work after the editor") { File.exist?(File.join(project, "#{name}.pong")) }
      end
      assert_equal groups, groups.select { |group| group_alive?(group) }

      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
      alive = survivors(groups)
      release(project, "model", "mine")
      survivors(groups)

      assert_equal [], written(project), "commands wrote after tlruby had quit"
      assert_equal [], alive, "owned process groups outlived tlruby"
    end
  end

  def test_the_keyboard_is_not_asked_about_when_the_environment_says_so
    with_screen(terminal: :half, env: { "TLRUBY_NO_KEYBOARD_QUERY" => "1" }) do |screen, _server|
      ready(screen)
      ask(screen, "hi")
      answered(screen, "ok", within: 3.0)

      refute_includes screen.output, "\e[?u"
      assert_equal 0, screen.keyboard_pushes
    end
  end

  # ledger: REQ-TUI-2 "Ctrl+Z로 멈춘 뒤 fg"
  def test_ctrl_z_hands_the_shell_a_sane_terminal_and_fg_brings_the_screen_back
    with_screen(shell: PTYScreen::JOB_SHELL) do |screen, _server|
      ready(screen)
      screen.type("draft")
      input_shows(screen, "draft")
      screen.key(:ctrl_z)
      screen.wait_for("STOPPED", "tlruby never stopped")
      screen.wait_until("the settings never showed") { screen.settings.size == 2 }

      assert_equal [false, true, false, 0],
                   [screen.alternate?, screen.cursor_visible?, screen.paste?, screen.keyboard_pushes]
      before, stopped = screen.settings
      assert_equal before, stopped
      screen.type("\r")
      screen.wait_until("fg did not bring the screen back") do
        screen.alternate? && screen.input_lines == ["draft"] && screen.keyboard_pushes == 1 && screen.paste?
      end
      screen.type(" goes on")
      input_shows(screen, "draft goes on")
    end
  end

  # ledger: REQ-TUI-2 "외부 편집기에서 돌아옴"
  def test_coming_back_from_the_external_editor_restores_the_screen_with_the_edited_text
    with_screen(env: { "EDITOR" => EDITOR }) do |screen, server|
      ready(screen)
      screen.type("draft")
      input_shows(screen, "draft")
      screen.key(:ctrl_g)
      screen.wait_until("the editor's text never came back") do
        screen.alternate? && screen.input_lines == ["draft edited"]
      end

      assert_includes screen.output, "EDITOR-RUNNING"
      before, inside = screen.settings
      refute_nil inside, "the editor never said how the terminal was set"
      assert_equal before, inside, "the editor did not get the terminal as the shell had it"
      assert_operator screen.output.index("\e[?1049l"), :<, screen.output.index("EDITOR-RUNNING")
      assert_equal 1, screen.keyboard_pushes
      assert_empty server.requests
      screen.key(:ctrl_c)
      screen.key(:ctrl_c)
      assert_equal 0, left(screen)
    end
  end

  # ledger: REQ-TUI-2 "편집기를 실행할 수 없음"
  def test_an_editor_that_cannot_be_started_leaves_the_screen_usable
    with_screen(env: { "EDITOR" => "/no/such/editor" }) do |screen, _server|
      ready(screen)
      screen.type("draft")
      input_shows(screen, "draft")
      screen.key(:ctrl_g)
      screen.wait_for("Failed to launch external editor: /no/such/editor")

      assert screen.alternate?
      assert_equal 1, screen.keyboard_pushes
      screen.type(" kept")
      input_shows(screen, "draft kept")
    end
  end

  # ledger: REQ-TUI-2 "예외로 종료"
  def test_an_exception_leaves_the_terminal_restored
    with_screen(command: wrapper("tlruby_with_broken_screen")) do |screen, _server|
      ready(screen)
      ask(screen, "break")

      assert_equal 1, left(screen)
    end
  end

  def test_a_key_that_fails_says_why_and_the_screen_goes_on
    with_screen(says("still here"), command: wrapper("tlruby_with_a_failing_key")) do |screen, _server|
      ready(screen)
      screen.type("\et")
      screen.wait_for("Permission denied - injected")
      ask(screen, "hi")
      answered(screen, "still here")
      screen.key(:ctrl_d)

      assert_equal 0, left(screen)
    end
  end

  # ledger: REQ-TUI-2 "예외 내용이 화면 복구 뒤에 보임"
  def test_the_text_of_an_exception_appears_after_the_screen_is_restored
    with_screen(command: wrapper("tlruby_with_broken_screen")) do |screen, _server|
      ready(screen)
      ask(screen, "break")
      screen.wait_for("Error: injected screen failure")
      screen.wait_for("DONE")

      refute_includes screen.output, "\e]52"
      shown = screen.output.index("injected screen failure")
      assert_operator screen.output.rindex("\e[?1049l"), :<, shown
      assert_equal 1, screen.output.scan("injected screen failure").size
    end
  end

  # ledger: REQ-TUI-3 "빠른 연속 입력"
  def test_fast_typing_is_all_shown_while_a_burst_of_text_arrives
    with_screen(long_answer(20_000)) do |screen, _server|
      ready(screen)
      ask(screen, "count")
      answered(screen, /word\d+ word/)
      typed = +""
      times = Array.new(5) do
        burst = ("a".."z").to_a.join
        typed << burst
        timed do
          burst.each_char { |character| screen.type(character) }
          screen.wait_until("the keys never all showed") { screen.input_lines.join.include?(typed) }
        end
      end

      assert_time(timing("26 keys at once", times).median, :<=, 100.0)
      answered(screen, "the-end", within: 30.0)
    end
  end

  # ledger: REQ-TUI-3 "스트리밍과 도구 출력이 동시에 진행"
  def test_typing_stays_quick_while_text_streams_and_a_command_prints
    command = "for i in $(seq 1 300); do echo out$i; sleep 0.01; done"
    first = [FakeLLM.message_start, *FakeLLM.text_block(0, *Array.new(400) { |number| "piece#{number} " }),
             *FakeLLM.tool_block(1, "c1", "bash", { command: command }), *FakeLLM.message_end("tool_use")]
    replies = [FakeLLM.reply(first, pause: 0.01), long_answer(100, pause: 0.01)]
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, project])
      # Granted beforehand: a question would take the keys that are timed.
      approve_operation(home, project, "bash", { command: command })
      with_screen(*replies, home: home, project: project) do |screen, _server|
        ready(screen)
        ask(screen, "work")
        answered(screen, "piece20 ")
        streaming = keystrokes(screen, "abcdefghij" * 4, every: 0.03)
        answered(screen, /out\d+/)
        screen.key(:ctrl_c)
        screen.wait_until("the input was not cleared") { screen.input_lines == [""] }
        printing = keystrokes(screen, "klmnopqrst" * 4, every: 0.03)
        answered(screen, "the-end", within: 20.0)

        assert_time(timing("keys while streaming", streaming).p95, :<=, 50.0)
        assert_time(timing("keys while a command prints", printing).p95, :<=, 50.0)
      end
    end
  end

  # ledger: REQ-TUI-3 "느린 서버"
  def test_typing_stays_quick_with_a_slow_server
    silent = FakeLLM::Reply.new(status: 200, chunks: [], finish: :silent)
    [silent, says("very ", "slow ", "answer", pause: 0.7)].each do |reply|
      with_screen(reply) do |screen, server|
        ready(screen)
        ask(screen, "slowly")
        screen.wait_until("nothing was asked") { server.requests.any? }

        assert_time(timing("keys with a slow server", keystrokes(screen, "typed-meanwhile")).p95, :<=, 50.0)
      end
    end
  end

  # ledger: REQ-TUI-3 "입력에서 화면까지 50ms 이하"
  def test_a_keystroke_reaches_the_screen_within_50_milliseconds
    with_screen(long_answer(4000, pause: 0.001)) do |screen, _server|
      ready(screen)
      ask(screen, "count")
      answered(screen, "word100")
      result = timing("keystroke to screen", keystrokes(screen, "abcdefghij" * 4, every: 0.03))

      assert_time(result.median, :<=, 50.0)
      assert_time(result.p95, :<=, 50.0)
    end
  end
end
