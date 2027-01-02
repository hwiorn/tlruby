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
    screen.wait_for(/^ #{Regexp.escape(text)}(?: · esc to edit|\s*$)/, "#{text.inspect} is not shown as waiting")
  end

  def running(screen)
    ask(screen, "do one, two and three")
    allow_once(screen, WAIT)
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

      screen.wait_for("0/3 gems · paused", "the panel does not show the pause")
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
      screen.wait_for("Status ", "/status opened no window")
      screen.type("\e[F")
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
        # A list nobody touched for two prompts is told once more, as maybe stale.
        said, note = heard(server.requests[3]).last(2)
        assert_equal "yes, blue", said
        assert_includes note, "has not been updated for 2 user prompts"
        assert_equal 2, heard(server.requests[3]).count { _1.start_with?(NOTE) }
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

# Messages the selected judge reads while a command of the model's runs
# (REQ-STEER-3), with the real program, a real shell and a local provider.
class SteeringJudgeEndToEndTest < Minitest::Test
  include TUISession

  JUDGE_MODEL = "claude-haiku-4-5"
  UP = "\e[A"
  ALT_ENTER = "\e\r"
  ALT_UP = "\e[1;3A"
  CTRL_C = "\x03"

  def text_of(content) = content.is_a?(String) ? content : content.filter_map { _1["text"] }.join

  # What the user's side said, a message each, tool results left out.
  def heard(request)
    request.spoken.fetch("messages").select { _1["role"] == "user" }.map { text_of(_1["content"]) }.reject(&:empty?)
  end

  def tool_results(request)
    request.json.fetch("messages").flat_map { _1["content"].is_a?(Array) ? _1["content"] : [] }
           .select { _1["type"] == "tool_result" }
  end

  # A request of the conversation carries the tools; a judgment carries none.
  def turns(server) = server.requests.reject { Array(_1.json["tools"]).empty? }

  def judgments(server, message)
    server.requests.select { Array(_1.json["tools"]).empty? && _1.body.include?(message) }
  end

  def verdict(word, confidence: 0.99, reason: "judged #{word}")
    says(JSON.generate(verdict: word, confidence: confidence, reason: reason))
  end

  # Answers turns from +turn_replies+ in order, the judgment of a message from
  # +verdicts+, and any other judgment, which is of a command, as safe.
  def provider(turn_replies, verdicts)
    left = turn_replies.dup
    lock = Mutex.new
    lambda do |request|
      next lock.synchronize { left.size > 1 ? left.shift : left.first } unless Array(request.json["tools"]).empty?

      reply = verdicts.find { |message, _| request.body.include?(message) }&.last || verdict("safe")
      reply.respond_to?(:call) ? reply.call(request) : reply
    end
  end

  def with_judged(turn_replies, verdicts = {}, judge: true)
    ScreenFolder.make do |base|
      home, project = %w[home project].map { File.join(base, _1) }
      agent = File.join(home, ".tlruby", "agent")
      FileUtils.mkdir_p([agent, project])
      settings = judge ? { judgeModel: "anthropic/#{JUDGE_MODEL}" } : {}
      File.write(File.join(agent, "settings.json"), JSON.generate(settings), perm: 0o600)
      # Without a judge each command is asked about, and only a taller screen
      # shows the whole of one in the question.
      rows = judge ? PTYScreen::ROWS : 40
      with_screen(provider(turn_replies, verdicts), home: home, project: project, rows: rows) do |screen, server, _|
        ready(screen)
        yield screen, server, project
      end
    end
  end

  def marker(name) = "steer-#{name}-#{object_id}-#{Process.pid}"

  # Prints, says that it runs, and waits for the file +go+, two minutes at most.
  def shell_wait(name, go)
    ": #{marker(name)}; echo partial-#{name}; echo up > started-#{name}; " \
      "while [ ! -f #{go} ] && [ $SECONDS -lt 120 ]; do sleep 0.05; done; echo finished-#{name}"
  end

  def runs(name, go = "go-#{name}") = calls(["call-#{name}", "bash", { command: shell_wait(name, go) }])

  def alive?(name) = system("pgrep", "-f", "--", marker(name), out: File::NULL)

  def release(project, go) = File.write(File.join(project, go), "")

  def asked?(screen) = screen.text.include?("Approve this call?")

  def started(screen, project, name)
    path = File.join(project, "started-#{name}")
    screen.wait_until("the command #{name} never started") { File.exist?(path) || asked?(screen) }
    allow_once(screen, shell_wait(name, "go-#{name}")) if asked?(screen)
    screen.wait_until("the command #{name} never started") { File.exist?(path) }
  end

  def queue(screen, text, key = :enter)
    screen.type(text)
    screen.wait_for(text, "#{text.inspect} was not typed")
    key == :enter ? screen.key(:enter) : screen.type(key)
    screen.wait_for(/^ #{Regexp.escape(text)}(?: · esc to edit|\s*$)/, "#{text.inspect} is not shown as waiting")
  end

  def judged(screen, server, message)
    screen.wait_until("no judgment of #{message.inspect} was asked") { !judgments(server, message).empty? }
  end

  def turn(screen, server, number)
    screen.wait_until("turn #{number} was never asked for") { turns(server).size >= number }
    turns(server)[number - 1]
  end

  def assert_interrupted(request, name)
    result = tool_results(request).find { _1["tool_use_id"] == "call-#{name}" }
    refute_nil result, "the interrupted call has no result"
    output = text_of(result["content"])
    assert result["is_error"], "the interrupted result is not marked as one: #{output}"
    assert_includes output, "partial-#{name}"
    refute_includes output, "finished-#{name}"
  end

  # ledger: REQ-STEER-3 reach
  # allium:judged-command-steering
  def test_stop_and_redirect_interrupt_only_the_active_model_command
    { "stop" => "halt that command now", "redirect" => "read the README instead" }.each do |word, message|
      name = "cancel-#{word}"
      manual = "manual-#{word}"
      replies = [runs(name), says("after-#{word}")]
      gate, stopping = held(word, reason: "REASON-#{word}-wanted")
      judged_as = { message => stopping }
      with_judged(replies, judged_as) do |screen, server, project|
        ask(screen, "run the slow check")
        started(screen, project, name)
        ask(screen, "!!#{shell_wait(manual, "go-#{manual}")}")
        screen.wait_until("the manual command never started") do
          File.exist?(File.join(project, "started-#{manual}"))
        end

        queue(screen, message)
        judged(screen, server, message)
        gate << true
        screen.wait_until("#{word} did not interrupt the model command") { !alive?(name) }
        second = turn(screen, server, 2)

        assert_interrupted(second, name)
        assert_equal 1, heard(second).count(message), heard(second).inspect
        screen.wait_for("REASON-#{word}-wanted", "the reason of the interruption is not shown")
        answered(screen, "after-#{word}")
        assert alive?(manual), "the manual shell command was stopped too"
        assert_equal 1, judgments(server, message).size
        assert_equal JUDGE_MODEL, judgments(server, message).first.json["model"]
        release(project, "go-#{manual}")
      end
    end
  end

  # ledger: REQ-STEER-3 default, refusal and failure
  # allium:judged-command-steering
  def test_extra_or_uncertain_messages_wait_in_order
    cases = {
      "added" => verdict("add"),
      "unsure" => verdict("stop", confidence: 0.89),
      "malformed" => says("stop it, surely"),
      "silent" => FakeLLM.reply([], finish: :silent),
      "failed" => FakeLLM.reply([], status: 500),
      "unjudged" => nil
    }
    cases.each do |name, reply|
      first = "#{name}: also check the tests"
      second = "#{name}: and the docs"
      verdicts = reply ? { first => reply, second => reply } : {}
      judge = !reply.nil?
      with_judged([runs(name), says("done-#{name}")], verdicts, judge: judge) do |screen, server, project|
        ask(screen, "run the slow check")
        started(screen, project, name)
        queue(screen, first)
        queue(screen, second)
        [first, second].each { judged(screen, server, _1) } if judge
        sleep patient(0.5)

        assert alive?(name), "#{name}: the command was interrupted"
        assert_equal 1, turns(server).size, "#{name}: a turn was asked for while the command ran"
        release(project, "go-#{name}")
        answered(screen, "done-#{name}")

        said = heard(turns(server)[1])
        # The note on open work follows what the user typed.
        typed = said.grep_v(/\A<tlruby-note>/)
        assert_equal [first, second], typed.last(2), "#{name}: #{said.inspect}"
        assert_equal [1, 1], [first, second].map { said.count(_1) }
        assert_includes text_of(tool_results(turns(server)[1]).first["content"]), "finished-#{name}"
        expected = judge ? 1 : 0
        assert_equal [expected, expected], [first, second].map { judgments(server, _1).size }, name
        assert_equal 2, turns(server).size
      end
    end
  end

  # Reads the named pipe to its end. A write that was given up leaves no writer,
  # so the wait is bounded and the pipe is then opened to end the read.
  def drained(pipe)
    reader = Thread.new { File.binread(pipe) }
    return reader.value if reader.join(patient(8))

    File.open(pipe, File::WRONLY | File::NONBLOCK).close
    reader.join
    flunk "nothing was writing to the file any more"
  end

  def mutating(screen, call)
    tool = call[1]
    screen.wait_until("the #{tool} call never started") { asked?(screen) || screen.text.include?("Running #{tool}") }
    allow_once(screen, call) if asked?(screen)
    screen.wait_for("Running #{tool}", "the #{tool} call never started")
  end

  def assert_change_finished(screen, server, message, name)
    second = turn(screen, server, 2)
    result = tool_results(second).find { _1["tool_use_id"] == "call-#{name}" }
    refute result["is_error"], "the file change failed: #{result}"
    assert_equal 1, heard(second).count(message)
    answered(screen, "after-#{name}")
  end

  # A named pipe holds a write or an edit in the middle of the change until the
  # test reads it.
  # ledger: REQ-STEER-3 failure, partial
  # allium:judged-command-steering
  def test_urgent_steering_never_interrupts_a_file_change
    message = "stop writing right now"
    write = ["call-write", "write", { path: "held.pipe", content: "whole new content\n" }]
    with_judged([calls(write), says("after-write")], { message => verdict("stop") }) do |screen, server, project|
      pipe = File.join(project, "held.pipe")
      File.mkfifo(pipe)
      ask(screen, "save the notes")
      mutating(screen, write)
      queue(screen, message)
      judged(screen, server, message)
      sleep patient(0.5)

      assert_equal 1, turns(server).size, "the message did not wait for the write"
      assert_equal "whole new content\n", drained(pipe)
      assert_change_finished(screen, server, message, "write")
    end

    edit = ["call-edit", "edit", { path: "held.pipe", edits: [{ oldText: "old line", newText: "new line" }] }]
    with_judged([calls(edit), says("after-edit")], { message => verdict("redirect") }) do |screen, server, project|
      pipe = File.join(project, "held.pipe")
      File.mkfifo(pipe)
      ask(screen, "fix the notes")
      mutating(screen, edit)
      queue(screen, message)
      judged(screen, server, message)
      sleep patient(0.5)

      assert_equal 1, turns(server).size, "the message did not wait for the edit"
      feeder = Thread.new { File.binwrite(pipe, "old line\n") }
      assert feeder.join(patient(8)), "the edit was no longer reading the file"
      sleep patient(0.3)
      assert_equal "new line\n", drained(pipe)
      assert_change_finished(screen, server, message, "edit")
    end
  end

  # A judgment that is answered only when the test says so.
  def held(word, reason: "LATE-VERDICT")
    gate = Thread::Queue.new
    reply = verdict(word, reason: reason)
    [gate, lambda { |_| gate.pop && reply }]
  end

  # ledger: REQ-STEER-3 failure, partial
  # allium:judged-command-steering
  def test_late_steering_cannot_cancel_the_next_command
    %w[completed withdrawn cancelled switched].each do |way|
      message = "#{way}: stop that one"
      first = "#{way}-first"
      second = "#{way}-second"
      gate, late = held("stop")
      replies = [runs(first), runs(second), says("done-#{way}")]
      with_judged(replies, { message => late }) do |screen, server, project|
        ask(screen, "run the first check")
        started(screen, project, first)
        queue(screen, message)
        judged(screen, server, message)

        case way
        when "completed"
          release(project, "go-#{first}")
        when "withdrawn"
          screen.type(ALT_UP)
          screen.wait_until("the message was not taken back") { !screen.text.match?(/^ #{Regexp.escape(message)}(?: · esc to edit|\s*$)/) }
          screen.type(CTRL_C)
          release(project, "go-#{first}")
        when "cancelled"
          # Esc ends the run for the message, which goes out at once.
          screen.key(:esc)
          screen.wait_until("Esc did not stop the first command") { !alive?(first) }
        when "switched"
          ask(screen, "/new")
          screen.wait_for("New session", "no new session began")
          screen.wait_until("the message did not return to the input") { screen.input_lines.join.include?(message) }
          screen.type(CTRL_C)
          screen.wait_until("the input was not cleared") { !screen.input_lines.join.include?(message) }
          ask(screen, "run the second check")
        end
        started(screen, project, second)
        gate << true

        sleep patient(0.7)
        assert alive?(second), "a late judgment stopped the next command"
        refute_includes screen.text, "LATE-VERDICT"
        release(project, "go-#{second}")
        answered(screen, "done-#{way}")
        sent = heard(turns(server).last).count(message)
        assert_equal %w[completed cancelled].include?(way) ? 1 : 0, sent, "#{way}: the message was delivered #{sent} times"
        assert_equal 1, judgments(server, message).size
      end
    end
  end

  # ledger: REQ-STEER-3 lifecycle
  # allium:judged-command-steering
  def test_urgent_steering_preserves_follow_ups_and_a_paused_list
    extra = "also add four"
    later = "afterwards summarise it"
    urgent = "stop everything now"
    listed = calls(["call-list", "todo", { items: [{ text: "one", status: "in_progress" },
                                                   { text: "two", status: "pending" }] }])
    paused = calls(["call-pause", "todo", { items: [{ id: 1, text: "one", status: "pending" },
                                                    { id: 2, text: "two", status: "pending" }],
                                            paused: "you said stop" }])
    replies = [listed, runs("listed"), paused, says("stopped-here"), says("summary-done")]
    gate, stopping = held("stop", reason: "judged stop")
    verdicts = { urgent => stopping, later => verdict("add"), extra => verdict("add") }
    with_judged(replies, verdicts) do |screen, server, project|
      ask(screen, "do one and two")
      started(screen, project, "listed")
      queue(screen, extra)
      queue(screen, later, ALT_ENTER)
      judged(screen, server, extra)
      assert alive?("listed"), "an additional message interrupted the command"
      queue(screen, urgent)
      judged(screen, server, urgent)
      gate << true
      screen.wait_until("the urgent message did not interrupt the command") { !alive?("listed") }

      third = turn(screen, server, 3)
      assert_interrupted(third, "listed")
      said = heard(third)
      assert_equal [extra, urgent], said.grep(/\A(#{extra}|#{urgent})\z/), said.inspect
      refute_includes said, later
      answered(screen, "summary-done")
      assert_includes heard(turns(server)[4]).join("\n"), later
      screen.wait_for("0/2 gems · paused", "the list does not stay paused")
      sleep patient(0.5)
      assert_equal 5, turns(server).size, "the program went on by itself after the stop"
    end
  end
end

# The loop's side of REQ-STEER-3 without a screen: a real shell, a real judge
# and local providers, so that it holds apart from the screen's wiring.
class SteeringJudgeLoopTest < Minitest::Test
  MODEL = "claude-opus-5-5"
  COMMAND = "echo partial-output; sleep 3; echo finished-output"

  def judged_as(word)
    reply = JSON.generate(verdict: word, confidence: 0.99, reason: "REASON-#{word}")
    FakeLLM.completion([FakeLLM.chunk({ content: reply }), FakeLLM.chunk(finish: "stop", usage: {})])
  end

  # Sends +text+ once the command has printed something, and yields the events,
  # the loop's notices, the number of judgments and the loop.
  def steered(word, text)
    require "support/fake_llm"
    %w[agent/judge agent/loop config kernel llm/plugin session/store tools/bash tools/policy].each { require "tlruby/#{_1}" }

    Dir.mktmpdir("tlruby-urgent") do |home|
      folder = File.join(home, ".tlruby", "agent")
      FileUtils.mkdir_p(folder, mode: 0o700)
      turns = [FakeLLM.reply(FakeLLM.tool_events(["c1", "bash", { command: COMMAND }])),
               FakeLLM.reply(FakeLLM.text_events("done"))]
      judged = 0
      reply = lambda do |request|
        next turns.shift unless Array(request.json["tools"]).empty?
        # The policy asks about the command itself before it runs.
        next judged_as("safe") unless request.body.include?(text)

        judged += 1
        judged_as(word)
      end
      FakeLLM.run(reply) do |url, _server|
        lab = { baseUrl: "#{url}/v1", api: "openai-completions", apiKey: "test-key", models: [{ id: "local" }] }
        File.write(File.join(folder, "models.json"), JSON.generate(providers: { lab: lab }), perm: 0o600)
        kernel = TLRuby::Kernel.new
        begin
          env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
          [TLRuby::LLM::ClientPlugin.new(env), TLRuby::Tools::Bash::Plugin.new(cwd: home)].each { kernel.load(_1) }
          notices = []
          judge = TLRuby::Agent::Judge.new(config: TLRuby::Config.load(home: home, cwd: home, env: {}, project: false),
                                           kernel: kernel, session: TLRuby::Session::Store.memory(cwd: home),
                                           model: "lab/local", notice: ->(_) {})
          policy = TLRuby::Tools::Policy.new(cwd: home, folder: folder, session_id: "test", judge: judge)
          kernel.load(judged_pipeline(policy))
          agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"),
                                          model: MODEL, notice: ->(said) { notices << said })
          events = []
          sent = false
          agent.run([TLRuby::LLM::UserMessage.new(content: "go")]) do |event|
            events << event
            # The first update says only that the command started.
            next if sent || event.type != "tool_execution_update" || event.partial_result.content.empty?

            sent = true
            agent.steer(TLRuby::LLM::UserMessage.new(content: text))
          end
          yield events, notices, judged, agent
        ensure
          kernel.plugins.reverse_each { kernel.unload(_1) }
        end
      end
    end
  end

  # The tools service as the program builds it, with +policy+.
  def judged_pipeline(policy)
    pipeline = lambda do |context|
      context.service("tools", TLRuby::Tools::Pipeline.new(context, events: context.events, policy: policy))
    end
    Struct.new(:name, :pipeline) { def apply(context) = pipeline.call(context) }.new("tools", pipeline)
  end

  def outcome(events) = events.find { _1.type == "tool_execution_end" }.result

  def output(events) = outcome(events).content.grep(TLRuby::LLM::Text).map(&:text).join

  def said(agent) = agent.messages.grep(TLRuby::LLM::UserMessage).map { _1.content.to_s }

  # ledger: REQ-STEER-3 reach
  def test_a_confident_stop_ends_the_command_and_the_message_goes_next
    %w[stop redirect].each do |word|
      steered(word, "no, not that") do |events, notices, judged, agent|
        assert outcome(events).is_error, word
        assert_includes output(events), "partial-output"
        refute_includes output(events), "finished-output"
        assert_equal 1, judged
        assert_includes notices.join("\n"), "REASON-#{word}"
        assert_equal ["go", "no, not that"], said(agent)
      end
    end
  end

  # ledger: REQ-STEER-3 failure
  def test_an_extra_message_leaves_the_command_running
    steered("add", "also this") do |events, notices, judged, agent|
      refute outcome(events).is_error
      assert_includes output(events), "finished-output"
      assert_equal 1, judged
      assert_empty notices
      assert_equal ["go", "also this"], said(agent)
    end
  end
end
