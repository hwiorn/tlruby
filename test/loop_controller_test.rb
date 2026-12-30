# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tlruby"
require "tlruby/llm/plugin"
require "tlruby/agent/loop"
require "tlruby/session/store"
require "support/fake_llm"
require "support/session_files"

class LoopControllerTest < Minitest::Test
  include SessionFiles

  MODEL = "claude-opus-5-5"

  # A signal a test sets.
  class Signal
    def initialize = @aborted = false

    def abort! = @aborted = true

    def aborted? = @aborted
  end

  # A tool that answers with what the block returns.
  class Probe
    attr_reader :name

    def initialize(&work)
      @name = "probe"
      @work = work
    end

    def description = "Test tool probe"

    def parameters = { "type" => "object", "properties" => { "path" => { "type" => "string" } } }

    def changed_path(_arguments) = nil

    def execute(arguments, signal:, &) = TLRuby::Tools::Result.text(@work.call(arguments, signal))
  end

  class ProbePlugin
    def initialize(tools) = @tools = tools

    def name = "probes"

    def apply(context) = @tools.each { |tool| context.tool(tool) }
  end

  def test_the_same_call_with_the_same_result_stops_the_run
    replies = Array.new(10) { calls(["t1", "probe", { path: "a" }]) }
    with_loop(*replies, says("done"), tools: [Probe.new { "same" }]) do |agent, server|
      agent.run([user("go")])

      assert_equal 5, server.requests.size, "same tool call repeated without a stop"
      assert_equal :limit, agent.verdict.kind
      assert_includes agent.verdict.reason, "the same tool call gave the same result 5 times in a row (probe)"
    end
  end

  def test_the_model_is_warned_once_in_a_tool_result_before_the_run_stops
    replies = Array.new(10) { calls(["t1", "probe", { path: "a" }]) }
    with_loop(*replies, says("done"), tools: [Probe.new { "same" }]) do |agent, server|
      added = agent.run([user("go")])

      results = added.grep(TLRuby::LLM::ToolResultMessage).map { |message| message.content.map(&:text) }
      warned = results.each_index.select { |index| results[index].size > 1 }
      assert_equal [3], warned, "only the fourth result, the last before the stop, carries a warning"
      assert_equal "same", results[3].first
      assert_includes results[3].last, "The run stops if it happens once more."
      # The warning is new text at the end; nothing already sent has changed.
      sent = server.requests.map { |request| plain(request.json["messages"]) }
      sent.each_cons(2) { |before, after| assert_equal before, after.first(before.size) }
    end
  end

  def test_each_of_the_five_verdicts_has_its_case
    controller = controller(tokens: 100)

    assert_equal :continue, controller.decide(turn(calls: [call])).kind
    assert_equal :done, controller.decide(turn).kind
    blocked = controller.decide(turn(stop_reason: "error", error_message: "400 boom"))
    assert_equal [:blocked, "400 boom"], [blocked.kind, blocked.reason]
    assert_equal :limit, controller.decide(turn(calls: [call], spent: spent(input: 100))).kind
    assert_equal :cancelled, controller.decide(turn(stop_reason: "aborted", cancelled: true)).kind
  end

  def test_a_reply_cut_at_the_output_limit_without_a_call_is_blocked
    verdict = controller.decide(turn(stop_reason: "length"))

    assert_equal [:blocked, "Response was truncated: the model reached its output token limit."],
                 [verdict.kind, verdict.reason]
  end

  def test_a_waiting_message_keeps_the_run_going
    assert_equal :continue, controller.decide(turn(queued: true)).kind
  end

  def test_cancelled_wins_over_done_when_both_hold
    signal = Signal.new
    finished = lambda do |_request|
      signal.abort!
      says("끝")
    end
    records = []
    with_loop(finished, record: ->(data) { records << data }) do |agent, _server|
      agent.run([user("go")], signal: signal)

      assert_equal "stop", agent.messages.last.stop_reason, "the answer was complete"
      assert_equal ["cancelled"], records.map { |data| data["verdict"] }
    end
  end

  def test_a_turn_whose_verdict_cannot_be_recorded_is_not_done
    Dir.mktmpdir do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: StringIO.new)
      record = ->(data) { store.append(TLRuby::Session::Entry.custom("tlruby.verdict", data)) }
      with_loop(says("끝"), record: record) do |agent, _server|
        agent.run([user("go")]) do |event|
          store.record(event.message) if event.type == "message_end"
          File.chmod(0o400, store.path) if event.type == "turn_end"
        end

        assert_equal :blocked, agent.verdict.kind
        assert_includes agent.verdict.reason, "could not be recorded"
        assert_includes agent.verdict.reason, "cannot save the session to #{store.path}"
        refute_includes File.read(store.path), "tlruby.verdict"
      ensure
        store.close
      end
    end
  end

  def test_print_mode_says_why_a_verdict_could_not_be_recorded
    require "tlruby/modes/print"
    FakeLLM.run(says("끝")) do |url, _server|
      Dir.mktmpdir do |dir|
        store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: StringIO.new)
        # The disk fills between the answer and its verdict.
        store.define_singleton_method(:append) do |*entries, **options|
          raise TLRuby::Session::Error, "disk full" if entries.any? { |one| one["customType"] == "tlruby.verdict" }

          super(*entries, **options)
        end
        kernel = TLRuby::CLI.boot(FakeLLM.environment(url, dir), warnings: StringIO.new, tools: [])
        kernel.load(TLRuby::Session::Plugin.new(store, warnings: StringIO.new))
        out = StringIO.new
        err = StringIO.new
        status = TLRuby::Modes::Print.run(["go"], model: MODEL, kernel: kernel, out: out, err: err)

        assert_equal [1, "끝\n"], [status, out.string]
        assert_includes err.string, "could not be recorded: disk full"
      ensure
        kernel&.plugins&.reverse_each { |name| kernel.unload(name) }
        store&.close
      end
    end
  end

  def test_the_verdict_and_its_reason_are_in_the_session_file
    in_print_mode(calls(["t1", "ls", {}]), says("끝")) do |status, _out, _err, home, server|
      assert_equal 0, status
      verdicts = verdicts_of(home)
      assert_equal %w[continue done], verdicts.map { |data| data["verdict"] }
      verdicts.each { |data| refute_empty data["reason"] }
      assert_equal 34, verdicts.last.dig("usage", "totalTokens")
      refute_includes server.requests.map(&:body).join, "tlruby.verdict"
    end
  end

  def test_a_limit_of_zero_is_an_error
    error = assert_raises(ArgumentError) { limits(tokens: 0) }
    assert_equal "token limit must be a positive whole number, got 0; leave it unset for no limit", error.message
    error = assert_raises(ArgumentError) { limits(seconds: 0) }
    assert_equal "time limit must be a positive number of seconds, got 0; leave it unset for no limit", error.message
    assert_raises(ArgumentError) { limits(repeats: 0) }
    assert_raises(ArgumentError) { limits(repeats: 1) }
  end

  def test_a_negative_limit_is_an_error
    error = assert_raises(ArgumentError) { limits(tokens: -1) }
    assert_equal "token limit must be a positive whole number, got -1; leave it unset for no limit", error.message
    assert_raises(ArgumentError) { limits(seconds: -0.5) }
    assert_raises(ArgumentError) { limits(repeats: -3) }
  end

  def test_without_limits_any_usage_and_time_passes
    controller = controller()

    verdict = controller.decide(turn(calls: [call], spent: spent(input: 10**12), seconds: 1e9))
    assert_equal :continue, verdict.kind
    assert_nil controller.admit(spent: spent(input: 10**12), seconds: 1e9)
    refute controller.overdue?(1e9)
  end

  def test_the_same_call_with_a_changing_result_is_not_repetition
    controller = controller(repeats: 3)

    kinds = (1..20).map { |line| controller.decide(turn(calls: [call(output: "built #{line} of 20")])).kind }
    assert_equal [:continue], kinds.uniq
    # A different result starts the count again.
    same = turn(calls: [call(output: "waiting")])
    changed = turn(calls: [call(output: "done")])
    assert_equal %i[continue continue continue continue continue],
                 [same, same, changed, same, same].map { |one| controller.decide(one).kind }
  end

  def test_two_calls_alternating_stop_the_run
    controller = controller(repeats: 3)
    first = turn(calls: [call(arguments: { "path" => "a" })])
    second = turn(calls: [call(arguments: { "path" => "b" })])

    kinds = [first, second, first, second, first, second].map { |one| controller.decide(one).kind }
    assert_equal %i[continue continue continue continue continue limit], kinds
    assert_includes controller.decide(first).reason, "alternated"
  end

  def test_the_calls_of_a_turn_are_compared_as_a_set
    controller = controller(repeats: 3)
    one = call(arguments: { "path" => "a" })
    other = call(name: "grep", arguments: { "pattern" => "x" })
    turns = [turn(calls: [one, other]), turn(calls: [other, one]), turn(calls: [one, other])]

    assert_equal %i[continue continue limit], turns.map { |each| controller.decide(each).kind }
  end

  def test_a_repeated_call_beside_a_new_one_is_progress
    controller = controller(repeats: 3)

    kinds = (1..8).map do |page|
      controller.decide(turn(calls: [call, call(arguments: { "page" => page.to_s })])).kind
    end
    assert_equal [:continue], kinds.uniq
  end

  def test_a_new_message_from_the_user_starts_the_count_again
    controller = controller(repeats: 3)
    same = turn(calls: [call])

    2.times { controller.decide(same) }
    assert_equal :continue, controller.decide(turn(calls: [call], prompted: true)).kind
  end

  def test_the_warning_comes_one_turn_before_the_stop_and_only_once
    controller = controller(repeats: 3)
    first = turn(calls: [call(arguments: { "path" => "a" })])
    second = turn(calls: [call(arguments: { "path" => "b" })])

    warnings = [first, second, first, second, first].map do |one|
      warning = controller.warning(one)
      controller.decide(one)
      warning
    end
    assert_equal [false, false, false, true, false], warnings.map { |warning| !warning.nil? }
  end

  def test_the_reason_shows_usage_and_the_limit
    used = spent(input: 700, output: 200, cache_read: 90, cache_write: 10)
    verdict = controller(tokens: 1000).decide(turn(calls: [call], spent: used))

    assert_equal [:limit, "token limit of 1000 reached: 1000 tokens used " \
                          "(input 700, output 200, cache read 90, cache write 10)"], [verdict.kind, verdict.reason]
    late = controller(seconds: 60).decide(turn(calls: [call], spent: used, seconds: 61.24))
    assert_equal [:limit, "time limit of 60 s reached after 61.2 s: 1000 tokens used " \
                          "(input 700, output 200, cache read 90, cache write 10)"], [late.kind, late.reason]
  end

  def test_a_finished_answer_is_done_even_when_the_limit_is_passed
    assert_equal :done, controller(tokens: 10).decide(turn(spent: spent(input: 100))).kind
  end

  def test_the_token_limit_is_checked_before_a_request_is_sent
    records = []
    with_loop(says("하나"), says("둘"), limits: limits(tokens: 10), record: ->(data) { records << data }) do |agent, server|
      agent.follow_up(user("more"))
      agent.run([user("go")])

      assert_equal 1, server.requests.size
      assert_equal %w[limit], records.map { |data| data["verdict"] }
      assert_includes records.last["reason"], "token limit of 10 reached"
    end
  end

  def test_a_new_prompt_is_not_refused_for_the_tokens_earlier_runs_spent
    records = []
    with_loop(says("하나"), says("둘"), limits: limits(tokens: 10), record: ->(data) { records << data }) do |agent, server|
      agent.run([user("go")])
      agent.run([user("more")])

      assert_equal 2, server.requests.size
      assert_equal %w[done done], records.map { |data| data["verdict"] }
      assert_equal 34, records.last.dig("usage", "totalTokens"), "what is recorded stays the total"
      assert_equal 34, agent.spent.total
    end
  end

  def test_the_time_limit_counts_from_the_prompt_not_from_earlier_runs_or_idle_time
    now = 0.0
    with_loop(says("하나"), says("둘"), limits: limits(seconds: 10), clock: -> { now }) do |agent, server|
      agent.run([user("go")])
      now = 100.0
      agent.run([user("more")])

      assert_equal [2, :done], [server.requests.size, agent.verdict.kind], agent.verdict.reason
    end
  end

  def test_print_mode_gives_each_prompt_the_limits_anew
    in_print_mode(says("하나"), says("둘"), prompts: %w[go more], limits: limits(tokens: 10)) do |status, out, err, _, server|
      assert_equal [0, "둘\n", 2], [status, out, server.requests.size], err
    end
  end

  def test_the_token_limit_does_not_cut_off_a_running_tool
    probe = Probe.new do |_arguments, signal|
      sleep 0.05
      signal&.aborted? ? "cut" : "whole"
    end
    with_loop(calls(["t1", "probe", {}]), says("never"), tools: [probe], limits: limits(tokens: 1)) do |agent, server|
      added = agent.run([user("go")])

      assert_equal 1, server.requests.size
      assert_equal "whole", added.last.content.first.text
      assert_equal :limit, agent.verdict.kind
    end
  end

  def test_loop_passes_prompt_cache_key_as_tlruby_session_id_to_bash
    require "tlruby/tools/bash"
    replies = [calls(["t1", "bash", { command: 'printf %s "$TLRUBY_SESSION_ID"' }]), says("done")]
    with_loop(*replies, tools: [TLRuby::Tools::Bash.new], prompt_cache_key: "sess-loop-1") do |agent, _server|
      added = agent.run([user("go")])
      tool_result = added.find { |m| m.is_a?(TLRuby::LLM::ToolResultMessage) }
      assert_equal "sess-loop-1", tool_result.content.first.text
    end
  end

  def test_the_time_limit_stops_a_long_command
    require "tlruby/tools/bash"
    replies = [calls(["t1", "bash", { command: "sleep #{patient(30)}" }]), says("never")]
    with_loop(*replies, tools: [TLRuby::Tools::Bash.new], limits: limits(seconds: 0.5)) do |agent, server|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      added = agent.run([user("go")])

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, patient(10)
      assert_equal 1, server.requests.size
      assert_includes added.last.content.first.text, "Command aborted"
      assert_equal :limit, agent.verdict.kind
      assert_includes agent.verdict.reason, "time limit of 0.5 s reached"
    end
  end

  def test_a_waiting_message_is_kept_when_a_limit_stops_the_run
    with_loop(says("하나"), says("둘"), limits: limits(tokens: 10)) do |agent, server|
      agent.steer(user("first"))
      # Typed while the reply comes, so no request has carried it yet.
      agent.run([user("go")]) do |event|
        agent.steer(user("second")) if event.type == "turn_end"
      end

      assert_equal 1, server.requests.size
      assert_equal :limit, agent.verdict.kind
      refute_includes agent.messages.grep(TLRuby::LLM::UserMessage).map(&:content), "second"
      assert_equal ["second"], agent.unqueue.map(&:content)
    end
  end

  def test_print_mode_stops_at_a_limit_with_the_answer_so_far
    said = FakeLLM.reply([FakeLLM.message_start, *FakeLLM.text_block(0, "살펴볼게요"),
                          *FakeLLM.block(1, { type: "tool_use", id: "t1", name: "ls", input: {} }),
                          *FakeLLM.message_end("tool_use")])
    in_print_mode(said, says("never"), prompts: %w[go more], limits: limits(tokens: 10)) do |status, out, err, _, server|
      assert_equal [1, "살펴볼게요\n"], [status, out]
      assert_includes err, "token limit of 10 reached"
      assert_equal 1, server.requests.size, "a later prompt is not sent once a limit stopped the run"
    end
  end

  private

  def limits(**settings) = TLRuby::Agent.const_get(:Limits).new(**settings)

  def controller(**settings)
    require "tlruby/agent/controller"
    TLRuby::Agent::Controller.new(limits: limits(**settings))
  end

  def turn(**facts) = TLRuby::Agent::Turn.new(**facts)

  def call(name: "read", arguments: { "path" => "a" }, output: "same", error: false)
    TLRuby::Agent::Turn::Call.new(name: name, arguments: arguments, output: output, error: error)
  end

  def spent(input: 0, output: 0, cache_read: 0, cache_write: 0)
    usage = TLRuby::LLM::Usage.new
    usage.input = input
    usage.output = output
    usage.cache_read = cache_read
    usage.cache_write = cache_write
    TLRuby::Usage::Tally.new.tap { |tally| tally.add(usage) }
  end

  def with_loop(*replies, tools: [], **settings)
    limits = settings.delete(:limits)
    settings[:controller] = TLRuby::Agent::Controller.new(limits: limits) if limits
    FakeLLM.run(*replies) do |url, server|
      kernel = TLRuby::Kernel.new
      begin
        env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
        [TLRuby::LLM::ClientPlugin.new(env), TLRuby::Tools::Pipeline::Plugin.new,
         ProbePlugin.new(tools)].each { |plugin| kernel.load(plugin) }
        yield TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"), model: MODEL,
                                      **settings), server
      ensure
        kernel.plugins.reverse_each { |name| kernel.unload(name) }
      end
    end
  end

  # Runs print mode in this process, in an empty HOME and working folder.
  def in_print_mode(*replies, prompts: ["go"], **settings)
    FakeLLM.run(*replies) do |url, server|
      Dir.mktmpdir do |home|
        out = StringIO.new
        err = StringIO.new
        status = Dir.chdir(home) do
          TLRuby::CLI.run(["-p", *prompts], out: out, err: err, input: StringIO.new,
                                            env: FakeLLM.environment(url, home), **settings)
        end
        yield status, out.string.force_encoding(Encoding::UTF_8), err.string, home, server
      end
    end
  end

  def verdicts_of(home)
    records(session_files(home).fetch(0)).select { |entry| entry["customType"] == "tlruby.verdict" }
                                         .map { |entry| entry.fetch("data") }
  end

  # Messages without the cache markers, a text written as one string or one block alike.
  def plain(messages)
    messages.map do |message|
      content = message["content"]
      content = [{ "type" => "text", "text" => content }] if content.is_a?(String)
      message.merge("content" => content.map { |block| block.except("cache_control") })
    end
  end

  def calls(*calls) = FakeLLM.reply(FakeLLM.tool_events(*calls))

  def says(text) = FakeLLM.reply(FakeLLM.text_events(text))

  def user(text) = TLRuby::LLM::UserMessage.new(content: text)
end
