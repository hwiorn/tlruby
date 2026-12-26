# frozen_string_literal: true

require "test_helper"
require "async"
require "tlruby"
require "tlruby/llm/retry"
require "support/fake_llm"
require "support/timing"

# Cancelling a run of the agent loop from outside, as the screen, print mode,
# JSON mode and ACP do it.
class AbortTest < Minitest::Test
  include Timing

  MODEL = "claude-opus-5-5"
  LIMIT_MS = 100

  # The loop with the real client, pipeline and bash tool in +folder+.
  def with_loop(folder, *replies, **options)
    require "tlruby/llm/plugin"
    require "tlruby/agent/loop"
    require "tlruby/tools/read"
    require "tlruby/tools/bash"
    FakeLLM.run(*replies) do |url, server|
      kernel = TLRuby::Kernel.new
      begin
        env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
        [TLRuby::LLM::ClientPlugin.new(env), TLRuby::Tools::Pipeline::Plugin.new,
         TLRuby::Tools::Read::Plugin.new(cwd: folder), TLRuby::Tools::Bash::Plugin.new(cwd: folder)]
          .each { |plugin| kernel.load(plugin) }
        yield TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"), model: MODEL,
                                      **options),
              server
      ensure
        kernel.plugins.reverse_each { |name| kernel.unload(name) }
      end
    end
  end

  def in_folder
    Dir.mktmpdir("tlruby-abort") { |folder| yield folder }
  end

  def user(text) = TLRuby::LLM::UserMessage.new(content: text)

  def says(text) = FakeLLM.reply(FakeLLM.text_events(text))

  # An answer that has sent +text+ and then says nothing more.
  def stuck(text)
    FakeLLM.reply(FakeLLM.text_events(text).take(3), finish: :hang)
  end

  def bash(*commands)
    FakeLLM.reply(FakeLLM.tool_events(*commands.map.with_index { |command, i| ["c#{i}", "bash", { command: command }] }))
  end

  # Runs +prompt+, cancels +times+ times once +ready+ says so, and returns the
  # events and the milliseconds the run took to end.
  def cancel_run(agent, ready, prompt: "go", times: 1, &record)
    cancel = TLRuby::Agent::Cancel.new
    events = []
    took = nil
    Sync do |task|
      run = task.async do
        agent.run([user(prompt)], signal: cancel) do |event|
          events << event
          record&.call(event)
        end
      end
      task.with_timeout(patient(5)) do
        sleep 0.002 until ready.call(events)
        took = timed do
          times.times { cancel.abort! }
          run.wait
        end
      end
    ensure
      # A run that did not end must not keep the test waiting.
      run&.stop
    end
    [events, took]
  end

  def got_text = ->(events) { events.any? { |event| event.assistant_event&.type == "text_delta" } }

  def all_written(*paths) = ->(_) { paths.all? { |path| File.exist?(path) && File.read(path).end_with?("\n") } }

  def alive?(pid)
    Process.kill(0, -pid)
    true
  # macOS answers EPERM for a group of which only zombies are left.
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  def results(events) = events.select { |event| event.type == "tool_execution_end" }

  def text_of(message) = message.content.grep(TLRuby::LLM::Text).map(&:text).join

  # ledger: REQ-LOOP-3 "취소를 두 번 누름"
  def test_a_second_cancel_does_nothing_more
    in_folder do |folder|
      with_loop(folder, stuck("half an answer"), says("again")) do |agent, _server|
        events, = cancel_run(agent, got_text, times: 2)

        assert_equal 1, events.count { |event| event.type == "agent_end" }
        assert_equal(["aborted"], agent.messages.drop(1).map(&:stop_reason))
        agent.run([user("once more")])
        assert_equal "again", text_of(agent.messages.last)
      end
    end
  end

  # ledger: REQ-LOOP-3 "도구 호출 인자를 받는 중"
  def test_a_cancel_while_tool_arguments_arrive_runs_no_tool_and_keeps_what_came
    in_folder do |folder|
      begun = FakeLLM.tool_block(0, "c1", "bash", "{\"command\": \"touch ran").take(2)
      half = FakeLLM.reply([FakeLLM.message_start, *begun], finish: :hang)
      with_loop(folder, half, says("fine")) do |agent, server|
        arriving = ->(events) { events.any? { |event| event.assistant_event&.type == "toolcall_delta" } }
        events, took = cancel_run(agent, arriving)

        assert_time(took, :<=, LIMIT_MS)
        assert_empty events.select { |event| event.type.start_with?("tool_execution") }
        refute File.exist?(File.join(folder, "ran"))
        reply = agent.messages.last
        assert_equal ["aborted", ["bash"]], [reply.stop_reason, reply.content.map(&:name)]
        agent.run([user("go on")])
        blocks = server.requests.last.json.fetch("messages").flat_map { |message| message.fetch("content") }
        assert_empty(blocks.select { |block| block["type"] == "tool_use" })
        assert_equal "fine", text_of(agent.messages.last)
      end
    end
  end

  # Waits for every process of the groups to be gone.
  def assert_dies(*pids, within:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    sleep 0.01 while pids.any? { |pid| alive?(pid) } && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline

    assert_empty pids.select { |pid| alive?(pid) }, "still running after #{within} s"
  end

  # ledger: REQ-LOOP-3 "도구 네 개가 동시에 실행 중"
  def test_a_cancel_ends_four_commands_that_run_at_once
    in_folder do |folder|
      paths = (1..4).map { |number| File.join(folder, "pid#{number}") }
      commands = paths.map { |path| "echo $$ > #{path}; sleep 30 & wait" }
      with_loop(folder, bash(*commands), says("after")) do |agent, _server|
        events, took = cancel_run(agent, all_written(*paths))

        assert_time(took, :<=, 500)
        assert_dies(*paths.map { |path| Integer(File.read(path)) }, within: patient(1.0))
        assert_equal 4, results(events).size
        assert results(events).all? { |event| event.is_error && event.result.content[0].text.end_with?("Command aborted") }
        assert_equal "aborted", agent.messages.last.stop_reason
      end
    end
  end

  # ledger: REQ-LOOP-3 "SIGTERM을 무시하는 자식 프로세스"
  def test_a_command_that_ignores_sigterm_is_killed_after_a_second_without_holding_the_user
    in_folder do |folder|
      path = File.join(folder, "pid")
      with_loop(folder, bash("trap '' TERM; echo started; echo $$ > #{path}; sleep 30")) do |agent, _server|
        events, took = cancel_run(agent, all_written(path))
        group = Integer(File.read(path))

        returned = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_time(took, :<=, 500, "the run waited for a command that ignores SIGTERM")
        assert_dies(group, within: patient(1.5))
        # From the cancel to the death, which a slow machine only makes longer.
        lived = (took / 1000) + (Process.clock_gettime(Process::CLOCK_MONOTONIC) - returned)
        assert_operator lived, :>=, 0.9, "the command was killed before its second was over"
        assert_includes results(events).fetch(0).result.content[0].text, "started"
      end
    end
  end

  def test_a_command_that_cleans_up_after_sigterm_finishes_its_clean_up
    in_folder do |folder|
      path = File.join(folder, "pid")
      cleaned = File.join(folder, "cleaned")
      command = "trap 'sleep 0.3; echo done > #{cleaned}; exit' TERM; echo $$ > #{path}; sleep 30 & wait"
      with_loop(folder, bash(command)) do |agent, _server|
        _, took = cancel_run(agent, all_written(path))

        assert_time(took, :<=, 250)
        refute File.exist?(cleaned), "the run waited for the clean-up" if speed_judged?
        assert_dies(Integer(File.read(path)), within: patient(2.0))
        assert_equal "done\n", File.read(cleaned)
      end
    end
  end

  def test_what_is_left_of_a_cancelled_command_is_killed_at_once_when_the_tools_are_unloaded
    in_folder do |folder|
      path = File.join(folder, "pid")
      group = nil
      with_loop(folder, bash("trap '' TERM; echo $$ > #{path}; sleep 30")) do |agent, _server|
        cancel_run(agent, all_written(path))
        group = Integer(File.read(path))
        assert alive?(group)
      end

      assert_dies(group, within: patient(0.3))
    end
  end

  def test_output_of_a_cancelled_command_reaches_no_later_result
    in_folder do |folder|
      path = File.join(folder, "pid")
      # The word is split in the command, so only its output spells it whole.
      late = "trap 'echo LA\"\"TE; sleep 0.2; echo LA\"\"TE; exit' TERM; echo early; echo $$ > #{path}; sleep 30 & wait"
      with_loop(folder, bash(late), bash("sleep 0.5; echo next"), says("done")) do |agent, _server|
        events, = cancel_run(agent, all_written(path))
        later = []
        agent.run([user("again")]) { |event| later << event }

        assert_equal "next\n", results(later).fetch(0).result.content[0].text
        texts = (events + later).filter_map { |event| event.result || event.partial_result }
                                .map { |result| result.content[0]&.text }
        refute_includes texts.join, "LATE"
        said = agent.messages.grep(TLRuby::LLM::ToolResultMessage).map { |message| message.content[0].text }
        refute_includes said.join, "LATE"
      end
    end
  end

  # A client that fails where a request would be made.
  class BrokenClient
    def blank(model) = TLRuby::LLM::AssistantMessage.new(model: model)

    def stream(_request) = raise(ArgumentError, "broken client")
  end

  def test_an_error_of_the_model_request_reaches_the_caller_as_it_was
    in_folder do |folder|
      with_loop(folder, says("unused")) do |_, _|
        kernel = TLRuby::Kernel.new
        kernel.load(TLRuby::Tools::Pipeline::Plugin.new)
        agent = TLRuby::Agent::Loop.new(client: BrokenClient.new, pipeline: kernel.service("tools"), model: MODEL)
        error = nil
        _, logged = capture_subprocess_io do
          error = assert_raises(ArgumentError) { agent.run([user("go")], signal: TLRuby::Agent::Cancel.new) }
        end

        assert_equal ["broken client", :blocked, ""], [error.message, agent.verdict.kind, logged]
      end
    end
  end

  def test_a_failed_request_is_still_retried_under_a_cancel_signal
    in_folder do |folder|
      retries = TLRuby::LLM::Retry.new(TLRuby::LLM::Retry::Settings.new(base_delay_ms: 10))
      with_loop(folder, FakeLLM.raw('{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}', status: 529), says("recovered"), retries: retries) do |agent, server|
        events = []
        agent.run([user("go")], signal: TLRuby::Agent::Cancel.new) { |event| events << event }

        assert_equal "recovered", text_of(agent.messages.last)
        assert_equal([true], events.select { |event| event.type == "auto_retry_end" }.map(&:success))
        assert_equal 2, server.requests.size
      end
    end
  end

  # The open connections of the client to the server at +url+.
  def connections(url)
    port = URI(url).port
    ObjectSpace.each_object(TCPSocket).count do |socket|
      !socket.closed? && socket.remote_address.ip_port == port
    rescue SystemCallError
      false
    end
  end

  def test_a_hundred_cancels_leave_no_task_and_no_connection_behind
    in_folder do |folder|
      with_loop(folder, stuck("some")) do |agent, server|
        Sync do |task|
          task.with_timeout(60) do
            100.times do
              events = []
              cancel = TLRuby::Agent::Cancel.new
              run = task.async { agent.run([user("go")], signal: cancel) { |event| events << event } }
              sleep 0.001 until got_text.call(events)
              cancel.abort!
              run.wait
            end
          end
          GC.start

          assert_equal 1, ObjectSpace.each_object(Async::Task).count(&:alive?)
          assert_equal 0, connections(server.url)
        end
        assert_equal 100, server.requests.size
      end
    end
  end

  # ledger: REQ-LOOP-3 "취소까지 100ms 이하"
  def test_a_cancel_takes_at_most_100_milliseconds
    times = in_folder { |folder| Array.new(5) { |round| cancel_times(folder, round) }.flatten }

    result = timing("cancel", times)
    assert_operator result.median, :<=, LIMIT_MS
    assert_operator result.p95, :<=, LIMIT_MS
  end

  # Milliseconds to cancel a stream, an unanswered request, the wait before a
  # retry and a command that ignores SIGTERM.
  def cancel_times(folder, round)
    path = File.join(folder, "pid#{round}")
    asked = ->(_) { true }
    waiting = ->(events) { events.any? { |event| event.type == "auto_retry_start" } }
    overloaded = FakeLLM.raw('{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}', status: 529)
    slow_retries = TLRuby::LLM::Retry.new(TLRuby::LLM::Retry::Settings.new(base_delay_ms: 20_000))
    scenes = [[stuck("some"), got_text, {}],
              [FakeLLM::Reply.new(status: 200, chunks: [], finish: :silent), asked, {}],
              [overloaded, waiting, { retries: slow_retries }],
              [bash("trap '' TERM; echo $$ > #{path}; sleep 30"), all_written(path), {}]]
    scenes.map do |reply, ready, options|
      with_loop(folder, reply, **options) { |agent, _| cancel_run(agent, ready)[1] }
    end
  end

  # ledger: REQ-LOOP-3 "stopReason이 aborted인 메시지"
  def test_the_reply_that_was_cancelled_says_so_and_keeps_its_text
    in_folder do |folder|
      with_loop(folder, stuck("half an answer")) do |agent, _server|
        events, = cancel_run(agent, got_text)

        reply = events.select { |event| event.type == "message_end" }.last.message
        assert_equal ["aborted", "Request was aborted", "half an answer"],
                     [reply.stop_reason, reply.error_message, text_of(reply)]
        assert_same reply, agent.messages.last
      end
    end
  end

  def test_a_session_cancelled_mid_reply_can_be_opened_and_continued
    require "tlruby/session/store"
    in_folder do |folder|
      store = TLRuby::Session::Store.create(File.join(folder, "sessions"), cwd: folder, warnings: StringIO.new)
      with_loop(folder, stuck("kept text"), says("continued")) do |agent, _server|
        cancel_run(agent, got_text) { |event| store.record(event.message) if event.type == "message_end" }
      end
      store.close
      again = TLRuby::Session::Store.open(store.path, cwd: folder, warnings: StringIO.new)

      assert_equal(["go", "kept text"], again.messages.map do |message|
        message.content.is_a?(String) ? message.content : text_of(message)
      end)
      with_loop(folder, says("continued"), messages: again.resume) do |agent, server|
        agent.run([user("next")])
        assert_equal "continued", text_of(agent.messages.last)
        assert_equal 1, server.requests.size
      end
      again.close
    end
  end
end
