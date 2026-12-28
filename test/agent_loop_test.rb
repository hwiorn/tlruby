# frozen_string_literal: true

require "test_helper"
require "objspace"
require "tlruby"
require "support/fake_llm"

class AgentLoopTest < Minitest::Test
  MODEL = "claude-opus-5-5"

  # A tool whose behaviour a test scripts. One that +changes+ files says which.
  class Probe
    attr_reader :name

    def initialize(name = "probe", changes: false, &work)
      @name = name
      @changes = changes
      @work = work
    end

    def description = "a test tool"

    def parameters
      { "type" => "object", "properties" => { "path" => { "type" => "string" }, "tag" => { "type" => "string" } } }
    end

    def changed_path(arguments) = @changes ? arguments["path"] : nil

    def execute(arguments, signal:, &update) = @work.call(arguments, signal, update)
  end

  class ProbePlugin
    def initialize(tools, hooks)
      @tools = tools
      @hooks = hooks
    end

    def name = "probes"

    def apply(context)
      @tools.each { |tool| context.tool(tool) }
      @hooks.each { |event, hook| context.hook(event, &hook) }
    end
  end

  # Stands in for the model where a real server would keep every request.
  class ScriptedClient
    def initialize(turns)
      @turns = turns
      @turn = 0
    end

    def blank(model) = TLRuby::LLM::AssistantMessage.new(model: model)

    def stream(request)
      @turn += 1
      done = @turn == @turns
      content = done ? TLRuby::LLM::Text.new("done") : TLRuby::LLM::ToolCall.new(id: "c#{@turn}", name: "probe", arguments: { "turn" => @turn })
      TLRuby::LLM::AssistantMessage.new(model: request.model, content: [content], stop_reason: done ? "stop" : "toolUse")
    end
  end

  # Aborted from the moment +after+ is called.
  class Signal
    def initialize = @aborted = false

    def abort! = @aborted = true

    def aborted? = @aborted
  end

  def load_loop
    require "tlruby/llm/plugin"
    require "tlruby/agent/loop"
    require "tlruby/tools/read"
  end

  def with_loop(*replies, tools: [], hooks: [], retrying: true, plugins: [], **options)
    load_loop
    retries = TLRuby::LLM::Retry.new(TLRuby::LLM::Retry::Settings.new(enabled: retrying))
    FakeLLM.run(*replies) do |url, server|
      kernel = TLRuby::Kernel.new
      begin
        env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
        [TLRuby::LLM::ClientPlugin.new(env), TLRuby::Tools::Pipeline::Plugin.new,
         TLRuby::Tools::Read::Plugin.new, ProbePlugin.new(tools, hooks), *plugins].each { |plugin| kernel.load(plugin) }
        yield TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"), model: MODEL,
                                        retries: retries, events: kernel.registry.pi, **options),
              server
      ensure
        kernel.plugins.reverse_each { |name| kernel.unload(name) }
      end
    end
  end

  def calls(*calls) = FakeLLM.reply(FakeLLM.tool_events(*calls))

  def says(text) = FakeLLM.reply(FakeLLM.text_events(text))

  def user(text) = TLRuby::LLM::UserMessage.new(content: text)

  def text_result(text) = TLRuby::Tools::Result.text(text)

  def run_loop(agent, prompt = "go", **options)
    events = []
    agent.run([user(prompt)], **options) { |event| events << event }
    events
  end

  def results(events) = events.select { |event| event.type == "tool_execution_end" }

  def result_texts(events) = results(events).map { |event| event.result.content.map(&:text).join }

  def roles(request) = request.json["messages"].map { |message| message["role"] }

  # The tool_result blocks the model was sent in +request+, in order.
  def answers(request) = request.json["messages"].last["content"]

  # What was said in the last message of +messages+. The client wraps the last
  # one in a block to mark it for the cache.
  def said(messages) = Array(messages.last["content"]).map { |part| part.is_a?(Hash) ? part["text"] : part }.join

  def test_a_read_result_reaches_the_model
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.txt")
      File.write(path, "비밀번호 아님")
      FakeLLM.run(calls(["t1", "read", { path: path }]), says("끝")) do |url, server|
        FakeLLM.tlruby(url, "-p", "읽어 줘")

        assert_includes server.requests.last.json.to_s, "비밀번호 아님", "file content never reached the model"
      end
    end
  end

  # A plugin that hears every message end and changes nothing.
  class Listening
    def name = "listening"

    def apply(context) = context.on("message_end") { nil }
  end

  def texts_of(message) = message.content.map(&:text).join

  # +quick+ answers at once; +slow+ only once +seen+ holds what was handed over
  # before it ended.
  def quick_and_slow(kept, seen)
    slow = Probe.new("slow") do
      sleep 0.001 until kept.any? { |message| message.tool_name == "quick" }
      seen.concat(kept)
      text_result("late")
    end
    [slow, Probe.new("quick") { text_result("early") }]
  end

  def test_each_result_of_a_turn_with_several_calls_is_handed_over_as_it_ends
    kept = []
    seen = []
    delivered = nil
    with_loop(calls(["t1", "slow", {}], ["t2", "quick", {}], ["t3", "missing", {}]), says("done"),
              tools: quick_and_slow(kept, seen), keep_result: ->(message) { kept << message }) do |agent, server|
      events = Timeout.timeout(5) { run_loop(agent) }
      delivered = events.find { |event| event.type == "turn_end" }.tool_results

      assert_equal %w[t1 t2 t3], answers(server.requests.last).map { |block| block["tool_use_id"] }
    end

    assert_equal %w[t3 t2], seen.map(&:tool_call_id), "the finished results were not there while one still ran"
    assert_equal %w[t3 t2 t1], kept.map(&:tool_call_id)
    assert_equal delivered.map { |message| [message.tool_call_id, texts_of(message), message.is_error] },
                 kept.sort_by(&:tool_call_id).map { |message| [message.tool_call_id, texts_of(message), message.is_error] }
  end

  # The advice under a failed result is part of what the model is sent.
  def test_a_result_handed_over_early_carries_the_advice_it_is_sent_with
    kept = []
    bash = Probe.new("bash") { TLRuby::Tools::Result.text("Command timed out after 1 seconds", is_error: true) }
    quick = Probe.new("quick") { text_result("early") }
    with_loop(calls(["t1", "bash", {}], ["t2", "quick", {}]), says("done"), tools: [bash, quick],
              keep_result: ->(message) { kept << message }) do |agent, _|
      events = run_loop(agent)

      sent = events.find { |event| event.type == "turn_end" }.tool_results.first.content.map(&:text)
      held = kept.find { |message| message.tool_call_id == "t1" }.content.map(&:text)

      assert_operator held.size, :>, 1, "the result was handed over without its advice"
      assert_equal sent, held
    end
  end

  def test_the_only_result_of_a_turn_is_not_handed_over_early
    kept = []
    with_loop(calls(["t1", "quick", {}]), says("done"), tools: [Probe.new("quick") { text_result("early") }],
              keep_result: ->(message) { kept << message }) do |agent, _|
      run_loop(agent)
    end

    assert_empty kept
  end

  # Such a hook may take a secret out of a result, which must not be written
  # before it has.
  def test_no_result_is_handed_over_early_when_a_hook_may_change_messages
    kept = []
    with_loop(calls(["t1", "quick", {}], ["t2", "quick", {}]), says("done"),
              tools: [Probe.new("quick") { text_result("early") }], plugins: [Listening.new],
              keep_result: ->(message) { kept << message }) do |agent, _|
      run_loop(agent)
    end

    assert_empty kept
  end

  def test_a_response_without_tool_calls_ends_the_loop
    with_loop(says("안녕")) do |agent, server|
      added = agent.run([user("go")])

      assert_equal 1, server.requests.size
      assert_equal %w[UserMessage AssistantMessage], added.map { |message| message.class.name.split("::").last }
      assert_equal agent.messages, added
    end
  end

  # Pi: a running agent takes messages through steer and follow_up only.
  def test_a_second_run_while_one_is_running_is_refused
    with_loop(says("하나"), says("둘")) do |agent, server|
      refused = nil
      agent.run([user("go")]) do |event|
        next unless event.type == "agent_start"

        refused = assert_raises(RuntimeError) { agent.run([user("meanwhile")]) }
      end
      agent.run([user("next")])

      assert_equal "the loop is already running; use steer or follow_up", refused.message
      assert_equal 2, server.requests.size
    end
  end

  def test_three_tool_calls_are_all_answered_before_the_next_request
    echo = Probe.new { |arguments, _, _| text_result("ran #{arguments["tag"]}") }
    replies = [calls(["t1", "probe", { tag: "a" }], ["t2", "probe", { tag: "b" }], ["t3", "probe", { tag: "c" }]),
               says("끝")]
    with_loop(*replies, tools: [echo]) do |agent, server|
      agent.run([user("go")])

      assert_equal 2, server.requests.size
      assert_equal %w[user assistant user], roles(server.requests.last)
      assert_equal([["t1", "ran a"], ["t2", "ran b"], ["t3", "ran c"]],
                   answers(server.requests.last).map { |block| block.values_at("tool_use_id", "content") })
    end
  end

  def test_an_unknown_tool_becomes_an_error_result
    with_loop(calls(["t1", "no_such_tool", {}]), says("끝")) do |agent, server|
      agent.run([user("go")])

      answer = answers(server.requests.last).first
      assert_equal ["Tool no_such_tool not found", true], answer.values_at("content", "is_error")
      assert_equal "stop", agent.messages.last.stop_reason
    end
  end

  def test_arguments_that_break_the_schema_become_an_error_result
    with_loop(calls(["t1", "read", { offset: "many" }]), says("끝")) do |agent, server|
      agent.run([user("go")])

      answer = answers(server.requests.last).first
      assert answer["is_error"]
      assert_includes answer["content"], "Validation failed for tool \"read\":\n"
      assert_includes answer["content"], "  - path: missing"
      assert_includes answer["content"], "  - offset: expected number, got string"
    end
  end

  def test_arguments_that_are_not_an_object_become_an_error_result
    ran = false
    probe = Probe.new { |*| ran = true }
    with_loop(calls(["t1", "probe", "[1,2]"]), says("끝"), tools: [probe]) do |agent, server|
      agent.run([user("go")])

      answer = answers(server.requests.last).first
      refute ran
      assert answer["is_error"]
      assert_includes answer["content"], "Invalid arguments for tool \"probe\": Tool arguments must be a JSON object"
    end
  end

  def test_a_cut_off_response_stops_the_loop_without_running_tools
    ran = false
    probe = Probe.new { |*| ran = true }
    partial = [FakeLLM.message_start,
               { type: "content_block_start", index: 0,
                 content_block: { type: "tool_use", id: "t1", name: "probe", input: {} } }]
    with_loop(FakeLLM.reply(partial, finish: :sever), says("never"), tools: [probe], retrying: false) do |agent, server|
      events = run_loop(agent)

      refute ran
      assert_equal 1, server.requests.size
      assert_equal %w[message_end turn_end agent_end], events.map(&:type).last(3)
      assert_equal "error", agent.messages.last.stop_reason
      refute_empty agent.messages.last.error_message
    end
  end

  def test_steering_messages_sent_during_a_tool_are_taken_together_before_the_next_request
    agent_under_test = nil
    probe = Probe.new do |*|
      agent_under_test.steer(user("turn left"))
      agent_under_test.steer(user("then right"))
      text_result("ok")
    end
    with_loop(calls(["t1", "probe", {}]), says("one"), tools: [probe]) do |agent, server|
      agent_under_test = agent
      events = run_loop(agent)

      # The result goes first, then every steering message, in the order typed.
      second = server.requests.fetch(1).json["messages"]
      assert_equal "tool_result", second[-3]["content"].first["type"]
      assert_equal ["turn left", "then right"], [said([second[-2]]), said(second)]
      assert_equal 2, server.requests.size
      assert_equal 2, events.count { |event| event.type == "turn_start" }
      assert_equal 1, events.count { |event| event.type == "agent_end" }
    end
  end

  def test_a_follow_up_message_waits_until_the_loop_would_stop
    probe = Probe.new { |*| text_result("ok") }
    with_loop(calls(["t1", "probe", {}]), says("done"), says("again"), tools: [probe]) do |agent, server|
      agent.follow_up(user("and then"))
      events = run_loop(agent)

      assert_equal 3, server.requests.size
      refute_includes server.requests[1].body, "and then"
      assert_equal "and then", said(server.requests[2].json["messages"])
      assert_equal 1, events.count { |event| event.type == "agent_end" }
    end
  end

  def test_events_come_in_pi_order
    probe = Probe.new do |_, _, update|
      update.call(text_result("half"))
      text_result("whole")
    end
    with_loop(calls(["t1", "probe", { tag: "a" }]), says("끝"), tools: [probe]) do |agent, _|
      events = run_loop(agent)

      names = events.map { |event| event.message ? "#{event.type}:#{role(event.message)}" : event.type }
      assert_equal [
        "agent_start", "turn_start", "message_start:user", "message_end:user",
        "message_start:assistant", "message_update:assistant", "message_update:assistant",
        "message_update:assistant", "message_end:assistant",
        "tool_execution_start", "tool_execution_update", "tool_execution_end",
        "message_start:toolResult", "message_end:toolResult", "turn_end:assistant",
        "turn_start", "message_start:assistant", "message_update:assistant", "message_update:assistant",
        "message_update:assistant", "message_end:assistant", "turn_end:assistant", "agent_end"
      ], names
      start, update, ending = events.select { |event| event.type.start_with?("tool_execution") }
      assert_equal ["t1", "probe", { "tag" => "a" }], [start.tool_call_id, start.tool_name, start.args]
      assert_equal "half", update.partial_result.content.first.text
      assert_equal ["whole", false], [ending.result.content.first.text, ending.is_error]
      assert_equal ["t1"], events.find { |event| event.type == "turn_end" }.tool_results.map(&:tool_call_id)
      assert_equal agent.messages, events.last.messages
    end
  end

  def role(message)
    name = message.class.name.split("::").last.delete_suffix("Message")
    name[0].downcase + name[1..]
  end

  # Pi: a length stop may have cut the arguments short, so no call of it runs.
  def test_tool_calls_of_a_reply_cut_at_the_token_limit_are_not_run
    ran = false
    probe = Probe.new { |*| ran = true }
    cut = [FakeLLM.message_start,
           *FakeLLM.block(0, { type: "tool_use", id: "t1", name: "probe", input: {} }),
           *FakeLLM.message_end("max_tokens")]
    with_loop(FakeLLM.reply(cut), says("끝"), tools: [probe]) do |agent, server|
      events = run_loop(agent)

      refute ran
      assert_equal ["Tool call \"probe\" was not executed: the response hit the output token limit, so its " \
                    "arguments may be truncated. Re-issue the tool call with complete arguments."], result_texts(events)
      assert answers(server.requests.last).first["is_error"]
    end
  end

  # A reply cut at the output limit while it wrote a call, different each time.
  def cut_call(number)
    FakeLLM.reply([FakeLLM.message_start,
                   *FakeLLM.block(0, { type: "tool_use", id: "t#{number}", name: "probe",
                                       input: { "path" => "part #{number}" } }),
                   *FakeLLM.message_end("max_tokens")])
  end

  def test_calls_cut_turn_after_turn_end_the_run_as_blocked_whatever_their_arguments
    probe = Probe.new { |*| flunk "a cut call ran" }
    with_loop(*(1..6).map { |number| cut_call(number) }, tools: [probe]) do |agent, server|
      run_loop(agent)

      assert_equal [5, :blocked], [server.requests.size, agent.verdict.kind], agent.verdict.reason
      assert_includes agent.verdict.reason, "5 replies in a row were cut at the output limit"
      assert_includes agent.verdict.reason, "smaller pieces"
      warned = server.requests.map { |request| JSON.generate(answers(request)).include?("smaller pieces") }
      assert_equal [false, false, false, false, true], warned
    end
  end

  def test_a_turn_that_gets_on_between_cut_replies_starts_their_count_again
    probe = Probe.new { |*| text_result("ran") }
    replies = [*(1..4).map { |number| cut_call(number) }, calls(["ok", "probe", {}]),
               *(5..8).map { |number| cut_call(number) }, says("끝")]
    with_loop(*replies, tools: [probe]) do |agent, server|
      run_loop(agent)

      assert_equal [10, :done], [server.requests.size, agent.verdict.kind], agent.verdict.reason
    end
  end

  def test_an_aborted_run_answers_every_call_and_asks_the_model_no_more
    signal = Signal.new
    ran = []
    probe = Probe.new { |arguments, *| (ran << arguments["tag"]) && text_result("ok") }
    abort_on_second = lambda do |call|
      signal.abort! if call.arguments["tag"] == "b"
      :allow
    end
    replies = [calls(["t1", "probe", { tag: "a" }], ["t2", "probe", { tag: "b" }], ["t3", "probe", { tag: "c" }])]
    with_loop(*replies, tools: [probe], hooks: [["tool_call", abort_on_second]]) do |agent, server|
      events = run_loop(agent, signal: signal)

      assert_equal 1, server.requests.size
      assert_equal %w[t1 t2 t3], agent.messages.grep(TLRuby::LLM::ToolResultMessage).map(&:tool_call_id)
      assert_equal ["Operation aborted"] * 3, result_texts(events)
      assert_empty ran
      assert_equal "aborted", agent.messages.last.stop_reason
    end
  end

  def test_memory_over_200_turns_grows_only_with_the_conversation
    load_loop
    size = 20_000
    turn = 0
    probe = Probe.new { |*| text_result("#{turn += 1}".rjust(size, "x")) }
    skip "runtime RBS type checking adds allocation overhead" if ENV.keys.any? { |k| k.start_with?("RBS_TEST_") }

    kernel = TLRuby::Kernel.new
    [TLRuby::Tools::Pipeline::Plugin.new, ProbePlugin.new([probe], [])].each { |plugin| kernel.load(plugin) }
    agent = TLRuby::Agent::Loop.new(client: ScriptedClient.new(200), pipeline: kernel.service("tools"), model: MODEL)
    held = {}
    turns = 0
    agent.run([user("go")]) do |event|
      next unless event.type == "turn_end"

      turns += 1
      next unless [20, 199].include?(turns)

      3.times { GC.start }
      held[turns] = ObjectSpace.memsize_of_all
    end

    assert_equal 200, turns
    added = (199 - 20) * size
    growth = held.fetch(199) - held.fetch(20)
    assert_operator growth, :<, added * 1.5, "#{growth} bytes retained for #{added} bytes of conversation"
  end

  def test_a_single_tool_call_runs_and_answers
    probe = Probe.new { |*| text_result("one") }
    with_loop(calls(["t1", "probe", {}]), says("끝"), tools: [probe]) do |agent, server|
      agent.run([user("go")])

      assert_equal [["t1", "one"]], answers(server.requests.last).map { |b| b.values_at("tool_use_id", "content") }
    end
  end

  # Runs +count+ calls of a tool that sleeps and returns the most that ran at once.
  def peak_of_sleeping_calls(count)
    running = 0
    peak = 0
    probe = Probe.new do |*|
      peak = [peak, running += 1].max
      sleep 0.05
      running -= 1
      text_result("ok")
    end
    wanted = Array.new(count) { |index| ["t#{index}", "probe", {}] }
    with_loop(calls(*wanted), says("끝"), tools: [probe]) { |agent, _| agent.run([user("go")]) }
    peak
  end

  def test_four_reading_tools_run_at_the_same_time
    assert_equal 4, peak_of_sleeping_calls(4)
  end

  def test_no_more_than_four_reading_tools_run_at_once
    assert_equal 4, peak_of_sleeping_calls(6)
  end

  # Runs two changes and returns the order in which they started and ended.
  def change_log(first_path, second_path)
    log = []
    probe = Probe.new(changes: true) do |arguments, *|
      log << "start #{arguments["tag"]}"
      sleep(arguments["tag"] == "first" ? 0.1 : 0.01)
      log << "end #{arguments["tag"]}"
      text_result("ok")
    end
    wanted = [["t1", "probe", { path: first_path, tag: "first" }], ["t2", "probe", { path: second_path, tag: "second" }]]
    with_loop(calls(*wanted), says("끝"), tools: [probe]) { |agent, _| agent.run([user("go")]) }
    log
  end

  def test_two_changes_of_the_same_file_run_one_after_another
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        File.write("a.txt", "")
        File.symlink("a.txt", "link.txt")
        in_turn = ["start first", "end first", "start second", "end second"]

        assert_equal in_turn, change_log("a.txt", "./a.txt")
        assert_equal in_turn, change_log(File.join(dir, "a.txt"), "link.txt")
        assert_equal in_turn, change_log("new.txt", "./new.txt")
        assert_equal ["start first", "start second", "end second", "end first"], change_log("a.txt", "b.txt")
      end
    end
  end

  def test_results_keep_call_order_when_a_later_call_finishes_first
    probe = Probe.new do |arguments, *|
      sleep(arguments["tag"] == "slow" ? patient(0.1) : 0.01)
      text_result(arguments["tag"])
    end
    wanted = [["t1", "probe", { tag: "slow" }], ["t2", "probe", { tag: "fast" }]]
    with_loop(calls(*wanted), says("끝"), tools: [probe]) do |agent, server|
      events = run_loop(agent)

      assert_equal %w[fast slow], result_texts(events)
      assert_equal %w[t1 t2], answers(server.requests.last).map { |block| block["tool_use_id"] }
      tool_messages = events.select { |event| event.type == "message_end" && role(event.message) == "toolResult" }
      assert_equal %w[t1 t2], tool_messages.map { |event| event.message.tool_call_id }
    end
  end

  def test_one_failing_tool_does_not_lose_the_other_results
    probe = Probe.new do |arguments, *|
      raise "disk on fire" if arguments["tag"] == "bad"
      raise NotImplementedError, "not on this system" if arguments["tag"] == "unported"

      sleep 0.02
      text_result("fine")
    end
    wanted = %w[bad good unported].map.with_index { |tag, index| ["t#{index}", "probe", { tag: tag }] }
    with_loop(calls(*wanted), says("끝"), tools: [probe]) do |agent, server|
      agent.run([user("go")])

      assert_equal([["disk on fire", true], ["fine", false], ["not on this system", true]],
                   answers(server.requests.last).map { |block| block.values_at("content", "is_error") })
    end
  end

  def test_four_200ms_tools_finish_within_400ms
    probe = Probe.new do |*|
      sleep 0.2
      text_result("ok")
    end
    wanted = Array.new(4) { |index| ["t#{index}", "probe", {}] }
    with_loop(calls(*wanted), says("끝"), tools: [probe]) do |agent, _|
      times = Hash.new { |hash, type| hash[type] = [] }
      agent.run([user("go")]) { |event| times[event.type] << Process.clock_gettime(Process::CLOCK_MONOTONIC) }

      elapsed = times["tool_execution_end"].last - times["tool_execution_start"].first
      assert_equal 4, times["tool_execution_end"].size
      assert_operator elapsed, :>=, 0.2
      assert_operator elapsed, :<, 0.4
    end
  end

  def test_every_tool_call_has_a_start_and_an_end_event
    probe = Probe.new { |*| text_result("ok") }
    wanted = [["t1", "probe", {}], ["t2", "missing", {}], ["t3", "probe", {}]]
    with_loop(calls(*wanted), says("끝"), tools: [probe]) do |agent, _|
      events = run_loop(agent)

      %w[tool_execution_start tool_execution_end].each do |type|
        assert_equal %w[t1 t2 t3], events.select { |event| event.type == type }.map(&:tool_call_id).sort
      end
    end
  end

  def test_the_model_sees_the_same_tool_list_on_every_turn
    probe = Probe.new { |*| text_result("ok") }
    with_loop(calls(["t1", "probe", {}]), says("끝"), tools: [probe]) do |agent, server|
      agent.run([user("go")])

      lists = server.requests.map { |request| JSON.generate(request.json.fetch("tools")) }
      assert_equal 2, lists.size
      assert_equal 1, lists.uniq.size
      server.requests.each { |request| assert_includes request.body.b, lists.first.b }
    end
  end
end
