# frozen_string_literal: true

require_relative "support/limit_fixtures"
require "rbconfig"
require "stringio"
require "tmpdir"
require "tlruby/modes/print"
require "tlruby/session/paused"
require "tlruby/session/store"

class SessionPausedTest < Minitest::Test
  include LimitFixtures

  START = Clock::START
  Paused = TLRuby::Session::Paused
  Store = TLRuby::Session::Store

  def setup
    @home = Dir.mktmpdir("tlruby-paused")
    @path = File.join(@home, "session.jsonl")
    @warnings = StringIO.new
  end

  def teardown = FileUtils.remove_entry(@home)

  def open_store = Store.open(@path, cwd: @home, warnings: @warnings)

  # The pause of +store+, or of the session as a new process reads it.
  def found(store = nil, now: START)
    opened = store || open_store
    pause = Paused.find(opened, now: now, warnings: @warnings)
    opened.close unless store
    pause
  end

  # A loop that records into the session, as the program's modes do.
  def session_loop(url, clock, store, **options)
    loop_for(url, clock, keep_pause: ->(pause) { Paused.keep(store, pause) }, **options)
  end

  def say(agent, store, text, **options, &block)
    TLRuby::Modes::Print.ask(agent, store, text && [TLRuby::LLM::Text.new(text)], **options, &block)
  end

  # Runs one prompt, without waiting for limits, and closes the session.
  def stop_with(*replies, **options)
    FakeLLM.run(*replies) do |url, _server|
      store = open_store
      say(session_loop(url, Clock.new, store, waits: false, **options), store, "go")
      store.close
    end
  end

  # Goes on in the reopened session, as App does when the user says yes.
  def go_on(*replies, not_before: nil)
    clock = Clock.new
    FakeLLM.run(*replies) do |url, server|
      store = open_store
      agent = session_loop(url, clock, store, messages: Paused.go_on(store))
      clock.during { assert_empty server.requests, "nothing goes out before the reset time" } if not_before
      say(agent, store, nil, not_before: not_before)
      store.close
      yield server, clock, agent if block_given?
    end
  end

  def texts(messages)
    messages.map { |message| [message["role"], Array(message["content"]).filter_map { |block| block["text"] }] }
  end

  def records = File.readlines(@path).map { |line| JSON.parse(line) }

  def test_a_session_stopped_at_a_limit_is_found_with_its_reason_and_time
    stop_with(used_up(START + 7200))
    pause = found

    assert_equal ["usage_limit", START + 7200], [pause.why, pause.resets_at]
    assert_match(/usage_limit_reached/, pause.message)
    in_utc do
      assert_match(/\AUsage limit reached\. Resumes at \d\d:\d\d \(in 2h 0m\)\z/, pause.notice(now: START))
    end
    assert_match(/Usage limit reached.*\n.*usage_limit_reached.*\nGo on from where it stopped\?/,
                 pause.question(now: START))
  end

  def test_a_session_whose_retries_ran_out_is_found
    stop_with(FakeLLM.raw("busy", status: 503), settings: { max_retries: 2 })

    assert_equal ["retries", nil], [found.why, found.resets_at]
  end

  def test_billing_and_a_failure_that_was_not_retried_are_found_under_their_own_names
    stop_with(FakeLLM.raw("busy", status: 503), settings: { enabled: false })

    assert_equal "error", found.why
    stop_with(refused(429, { type: "insufficient_quota", message: "billing" }))

    assert_equal "billing", found.why
  end

  def test_a_request_that_can_never_work_leaves_no_pause_and_adds_no_record
    stop_with(refused(400, { type: "invalid_request_error", message: "bad" }))

    assert_nil found
    stop_with(refused(401, { type: "authentication_error", message: "invalid x-api-key" }))

    assert_nil found
    refute(records.any? { |record| record["customType"] == Paused::KIND })
  end

  def test_a_request_that_can_never_work_takes_back_the_pause_it_was_gone_on_from
    stop_with(used_up(START + 7200))
    go_on(refused(400, { type: "invalid_request_error", message: "bad" }))

    assert_nil found
  end

  def test_a_request_refused_for_good_after_a_wait_takes_the_pause_back
    FakeLLM.run(used_up(START + 3600), refused(400, { type: "invalid_request_error", message: "bad" })) do |url, _server|
      store = open_store
      say(session_loop(url, Clock.new, store), store, "go")
      store.close
    end

    assert_nil found
  end

  def test_a_session_that_ended_normally_has_no_pause
    stop_with(answer)

    assert_nil found
  end

  def test_a_session_the_user_stopped_with_esc_has_no_pause
    signal = TLRuby::Agent::Cancel.new
    clock = Clock.new
    FakeLLM.run(rate_limited) do |url, _server|
      store = open_store
      agent = session_loop(url, clock, store, waits: false)
      say(agent, store, "go", signal: signal) { |event| signal.abort! if event.type == "auto_retry_start" }
      store.close
    end

    assert_nil found
  end

  def test_an_answer_that_did_not_fit_the_window_is_no_pause
    stop_with(refused(400, { type: "invalid_request_error", message: "prompt is too long: 9 tokens > 1 maximum" }))

    assert_nil found
  end

  def test_saying_yes_before_the_limit_lifts_waits_for_it
    stop_with(used_up(START + 7200))

    go_on(answer, not_before: START + 7200) do |server, clock, agent|
      assert_equal [1, :done], [server.requests.size, agent.verdict.kind]
      assert_operator clock.now, :>=, START + 7200
    end
    assert_nil found
  end

  def test_saying_yes_after_the_limit_lifted_sends_the_stopped_request_once_and_the_message_is_not_doubled
    stop_with(used_up(START - 1))

    go_on(answer) do |server, clock, _agent|
      assert_equal 0, clock.polls
      assert_equal [["user", ["go"]]], texts(server.requests.fetch(0).json.fetch("messages"))
    end
    said = records.filter_map { |entry| entry.dig("message", "role") }

    assert_equal %w[user assistant assistant], said
    assert_equal 1, records.count { |entry| entry["type"] == "context_edit" }
  end

  def test_saying_no_clears_the_pause_for_good
    stop_with(used_up(START + 7200))
    store = open_store
    Paused.decline(store)
    store.close

    assert_nil found
    assert_empty @warnings.string
  end

  def test_after_going_on_a_reopened_session_has_no_pause_and_one_that_stops_again_has_the_new_one
    stop_with(used_up(START + 600))
    go_on(used_up(START + 1200), used_up(START + 1800), used_up(START + 2400))

    assert_equal START + 2400, found.resets_at
    go_on(answer)

    assert_nil found
  end

  def test_a_new_message_in_a_paused_session_leaves_the_pause_behind
    stop_with(used_up(START + 7200))
    stop_with(answer)

    assert_nil found
  end

  def test_the_pause_is_on_disk_when_the_waiting_program_is_killed
    child = <<~RUBY
      require "tlruby/llm/anthropic"
      require "tlruby/llm/limit"
      require "tlruby/agent/loop"
      require "tlruby/modes/print"
      require "tlruby/session/paused"
      require "tlruby/session/store"
      require "tlruby/tools/pipeline"
      path, url = ARGV
      store = TLRuby::Session::Store.open(path, cwd: File.dirname(path), warnings: $stderr)
      tools = Struct.new(:tools) { def hooks(_event) = [] }
      agent = TLRuby::Agent::Loop.new(
        client: TLRuby::LLM::Anthropic.new(api_key: "k", http: TLRuby::LLM::HTTP.new, base_url: url),
        pipeline: TLRuby::Tools::Pipeline.new(tools.new([])), model: "claude-opus-5-5",
        gate: TLRuby::LLM::Limit::Gate.new, keep_pause: ->(pause) { TLRuby::Session::Paused.keep(store, pause) })
      TLRuby::Modes::Print.ask(agent, store, [TLRuby::LLM::Text.new("go")])
    RUBY
    resets_at = Time.now + 3600
    FakeLLM.run(used_up(resets_at)) do |url, _server|
      pid = Process.spawn(RbConfig.ruby, "-I#{File.expand_path("../lib", __dir__)}", "-e", child, @path, url)
      kill_when_recorded(pid)
    end
    pause = found(now: Time.now)

    assert_equal ["usage_limit", resets_at.to_i], [pause.why, pause.resets_at.to_i]
  end

  def kill_when_recorded(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + patient(20)
    until File.exist?(@path) && File.read(@path).match?(/tlruby\.pause.*\n/)
      flunk "the pause was never written" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.05
    end
  ensure
    Process.kill(:KILL, pid)
    Process.wait(pid)
  end

  def test_going_on_answers_a_call_of_unknown_outcome_and_does_not_run_it_again
    store = open_store
    call = TLRuby::LLM::ToolCall.new(id: "t1", name: "bash", arguments: { "command" => "rm x" })
    turn = TLRuby::LLM::AssistantMessage.new(model: "claude-opus-5-5", content: [call])
    turn.stop_reason = "toolUse"
    store.record(user("go"))
    store.record(turn)
    store.tool_started(call)
    Paused.keep(store, TLRuby::LLM::Pause.new(why: "error", message: "boom"))
    store.close

    go_on(answer) do |server, _clock, agent|
      result = server.requests.fetch(0).json.fetch("messages").last.fetch("content").fetch(0)

      assert_equal ["tool_result", "t1"], result.values_at("type", "tool_use_id")
      assert_match(/interrupted.*not run again/i, JSON.generate(result))
      assert_equal :done, agent.verdict.kind
    end
  end

  def test_the_record_is_a_custom_entry_that_original_pi_passes_over
    stop_with(used_up(START + 600))
    entry = records.last
    store = open_store

    assert_equal %w[custom tlruby.pause], entry.values_at("type", "customType")
    assert_equal %w[customType data id parentId timestamp type], entry.keys.sort
    assert_equal %w[at from message resetsAt why], entry.fetch("data").keys.sort
    assert_equal (START + 600).to_i, entry.dig("data", "resetsAt")
    assert_equal records[-2]["id"], entry["parentId"]
    assert_equal %w[user assistant], store.messages.map { |message| message.to_h[:role] }
  end

  def test_a_damaged_record_is_ignored_with_a_notice
    stop_with(used_up(START + 600))
    good = records.last.fetch("data")
    damaged = [nil, "x", [], {}, good.merge("why" => "other"), good.merge("why" => nil),
               good.merge("resetsAt" => "soon"), good.merge("resetsAt" => 99_999_999_999),
               good.merge("from" => "nowhere"), good.except("from"), good.merge("message" => 7)]
    damaged.each do |data|
      @warnings.truncate(0)
      @warnings.rewind
      store = open_store
      # Written as a file could hold it, which is more than Entry.custom takes.
      store.append({ "type" => "custom", "customType" => "tlruby.pause", "data" => data })

      assert_nil found(store), data.inspect
      assert_equal "a damaged record of a paused run was ignored\n", @warnings.string, data.inspect
      store.close
    end
  end

  def test_control_characters_in_a_stored_message_are_not_shown
    stop_with(used_up(START + 600))
    store = open_store
    store.append(TLRuby::Session::Entry.custom("tlruby.pause", records.last.fetch("data")
                                                                   .merge("message" => "a\e[2Jb\a")))

    assert_equal "ab", found(store).message
  end
end
