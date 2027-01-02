# frozen_string_literal: true

require_relative "support/limit_fixtures"
require "tmpdir"

class AgentLimitTest < Minitest::Test
  include LimitFixtures

  START = Clock::START

  def assert_went_on(ran, requests: 2)
    assert_equal [requests, :done], [ran.requests, ran.verdict.kind], ran.verdict.reason
    assert_nil ran.agent.paused
    assert_equal ran.sent(0), ran.sent(requests - 1), "the stopped request is sent again as it was"
  end

  def assert_stopped(ran, *said)
    assert_equal [1, :blocked, 0], [ran.requests, ran.verdict.kind, ran.clock.polls]
    said.each { |text| assert_includes ran.verdict.reason, text }
  end

  def test_a_429_whose_retry_after_is_longer_than_the_retries_is_waited_out
    ran = run_limited(rate_limited({ "retry-after" => "3600" }), answer)

    assert_went_on(ran)
    assert_operator ran.clock.now, :>=, START + 3600
    assert_empty ran.of("auto_retry_start")
    assert_equal [["usage_limit", START + 3600]], ran.kept.map { |pause| [pause.why, pause.resets_at] }
  end

  def test_a_monthly_limit_that_names_its_day_is_waited_out
    message = "You have reached your specified API usage limits. You will regain access on 2027-01-01 at 00:00 UTC."
    ran = run_limited(refused(400, { type: "invalid_request_error", message: message }), answer) do |_agent, clock|
      clock.during { clock.advance(86_400) }
    end

    assert_went_on(ran)
    assert_operator ran.clock.now, :>=, Time.utc(2027, 1, 1)
    assert_equal [Time.utc(2027, 1, 1)], ran.of("limit_wait_start").map(&:resets_at)
  end

  def test_a_usage_limit_with_resets_at_is_waited_out
    ran = run_limited(used_up(START + 7200), answer)

    assert_went_on(ran)
    assert_operator ran.clock.now, :>=, START + 7200
    assert_operator ran.clock.now, :<, START + 7200 + Clock::POLL
  end

  def test_a_wait_the_computer_slept_through_ends_at_the_first_look_after_waking
    ran = run_limited(used_up(START + 7200), answer) do |_agent, clock|
      clock.during { clock.slept = 86_400 }
    end

    assert_went_on(ran)
    assert_equal 1, ran.clock.polls
  end

  def test_a_limit_with_no_known_reset_stops_and_says_so
    ran = run_limited(refused(429, { type: "usage_limit_reached", message: "limit" }), answer)

    assert_stopped(ran, "Usage limit reached. The reset time is unknown", "limit")
    assert_equal [["usage_limit", nil]], ran.kept.map { |pause| [pause.why, pause.resets_at] }
  end

  def test_a_balance_or_billing_problem_stops_and_says_so
    ran = run_limited(refused(429, { type: "insufficient_quota", message: "check your billing" }), answer)

    assert_stopped(ran, "The provider reports a billing problem", "insufficient_quota")
    assert_equal ["billing"], ran.kept.map(&:why)
  end

  def test_esc_while_waiting_stops_and_forgets_the_pause
    ran = run_limited(used_up(START + 7200), answer) do |agent, clock|
      clock.during { |polls| agent.decline if polls == 2 }
    end

    assert_equal [1, :cancelled, 2], [ran.requests, ran.verdict.kind, ran.clock.polls]
    assert_equal [ran.kept.first, nil], ran.kept
    assert_equal [false], ran.of("limit_wait_end").map(&:success)
    assert_nil ran.agent.paused
  end

  def test_quitting_while_waiting_keeps_the_pause
    signal = Struct.new(:aborted?).new(false)
    ran = run_limited(used_up(START + 7200), answer, signal: signal) do |_agent, clock|
      clock.during { |polls| signal[:aborted?] = true if polls == 2 }
    end

    assert_equal [1, :cancelled, ["usage_limit"]], [ran.requests, ran.verdict.kind, ran.kept.map(&:why)]
    assert_equal "usage_limit", ran.agent.paused.why
  end

  def test_another_model_while_waiting_goes_on_at_once
    ran = run_limited(used_up(START + 7200), answer) do |agent, clock, _server, url|
      clock.during do |polls|
        next unless polls == 2

        agent.change(client: anthropic(url), model: "claude-sonnet-5-6", thinking: nil)
      end
    end

    assert_equal [2, :done, 2], [ran.requests, ran.verdict.kind, ran.clock.polls]
    assert_operator ran.clock.now, :<, START + 7200
    assert_equal "claude-sonnet-5-6", ran.server.requests.last.json.fetch("model")
  end

  def test_another_model_chosen_while_the_request_was_out_is_tried_at_once
    clock = Clock.new
    FakeLLM.run(used_up(START + 7200), answer) do |url, server|
      agent = loop_for(url, clock)
      agent.run([user("go")]) do |event|
        next unless event.type == "message_end" && event.message&.to_h&.[](:stopReason) == "error"

        agent.change(client: anthropic(url), model: "claude-sonnet-5-6", thinking: nil)
      end

      assert_equal [2, :done, 0], [server.requests.size, agent.verdict.kind, clock.polls]
      assert_equal "claude-sonnet-5-6", server.requests.last.json.fetch("model")
    end
  end

  def test_a_new_message_while_waiting_goes_out_at_once_after_the_stopped_request
    ran = run_limited(used_up(START + 7200), answer) do |agent, clock|
      clock.during { |polls| agent.steer(user("and this")) if polls == 2 }
    end

    assert_equal [2, :done, 2], [ran.requests, ran.verdict.kind, ran.clock.polls]
    said = ran.sent(1).flat_map { |message| Array(message["content"]) }.filter_map { |block| block["text"] }

    assert_equal ["go", "and this"], said, "the first message is not sent twice"
  end

  def test_a_limit_hit_again_after_it_lifted_is_waited_out_again
    ran = run_limited(used_up(START + 600), used_up(START + 1800), answer)

    assert_went_on(ran, requests: 3)
    assert_equal [START + 600, START + 1800], ran.of("limit_wait_start").map(&:resets_at)
  end

  def test_three_limits_in_a_row_without_progress_stop_the_run
    ran = run_limited(used_up(START + 600), used_up(START + 1800), used_up(START + 3000), answer)

    assert_equal [3, :blocked, 2], [ran.requests, ran.verdict.kind, ran.of("limit_wait_start").size]
    assert_includes ran.verdict.reason, "Stopped after 3 usage limits in a row without progress. Usage limit reached"
    assert_equal START + 3000, ran.agent.paused.resets_at
  end

  def test_progress_starts_the_count_of_limits_again
    clock = Clock.new
    replies = [used_up(START + 600), used_up(START + 1200), answer, used_up(START + 3000), used_up(START + 3600), answer]
    FakeLLM.run(*replies) do |url, server|
      agent = loop_for(url, clock)
      agent.run([user("one")])
      agent.run([user("two")])

      assert_equal [6, :done], [server.requests.size, agent.verdict.kind]
    end
  end

  def test_a_server_that_names_a_time_already_past_is_asked_again_at_once_and_not_for_ever
    ran = run_limited(used_up(START - 3600))

    assert_equal [3, :blocked, 0], [ran.requests, ran.verdict.kind, ran.clock.polls]
  end

  def test_a_network_that_is_down_when_the_limit_lifts_is_retried_as_usual
    ran = run_limited(used_up(START + 600), FakeLLM.raw(finish: :drop), FakeLLM.raw(finish: :drop), answer)

    assert_equal [4, :done], [ran.requests, ran.verdict.kind], ran.verdict.reason
    # The transport sent the request again by itself, which was the first retry.
    assert_equal [2], ran.of("auto_retry_start").map(&:attempt)
  end

  def test_a_time_that_is_absurd_or_no_number_stops_instead_of_waiting
    [99_999_999_999, "soon"].each do |resets_at|
      ran = run_limited(refused(429, { type: "usage_limit_reached", resets_at: resets_at }), answer)

      assert_stopped(ran, "The reset time is unknown")
    end
  end

  def test_control_characters_of_an_error_are_not_shown
    ran = run_limited(FakeLLM.raw("quota exceeded \e]0;owned\a\e[2J\x07", status: 429))

    assert_equal :blocked, ran.verdict.kind
    refute_match(/[\e\a]/, ran.verdict.reason)
    refute_match(/[\e\a]/, ran.agent.paused.message)
  end

  def test_nothing_is_sent_while_waiting
    seen = []
    ran = run_limited(used_up(START + 7200), answer) do |_agent, clock, server|
      clock.during { seen << server.requests.size }
    end

    assert_equal [2, [1]], [ran.requests, seen.uniq]
    assert_operator seen.size, :>=, 12
  end

  def test_the_reset_time_and_the_time_left_are_there_to_show
    ran = run_limited(used_up(START + 7980), answer)
    start, = ran.of("limit_wait_start")

    assert_equal START + 7980, start.resets_at
    in_utc do
      assert_equal ["Usage limit reached. Resumes at", "(in 2h 13m)"],
                   ran.kept.first.notice(now: START).split(/ \d\d:\d\d /).values_at(0, -1)
    end
    assert_match(/usage_limit_reached/, start.error_message)
    assert_equal [true], ran.of("limit_wait_end").map(&:success)
  end

  def test_the_time_limit_of_the_run_ends_a_wait
    limits = TLRuby::Agent::Controller.new(limits: TLRuby::Agent::Limits.new(seconds: 1000))
    ran = run_limited(used_up(START + 7200), answer, controller: limits)

    assert_equal [1, :limit, ["usage_limit"]], [ran.requests, ran.verdict.kind, ran.kept.map(&:why)]
  end

  def test_a_summary_asked_for_after_a_long_break_still_waits_out_a_usage_limit
    require "tlruby/agent/compactor"
    require "tlruby/session/store"
    store = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    compactor = TLRuby::Agent::Compactor.new(session: store,
                                             settings: TLRuby::Compaction::Settings.new(keep_recent_tokens: 5))
    limits = TLRuby::Agent::Controller.new(limits: TLRuby::Agent::Limits.new(seconds: 1000))
    clock = Clock.new
    FakeLLM.run(answer, answer, used_up(START + 2600), answer("the summary")) do |url, server|
      agent = loop_for(url, clock, controller: limits, compactor: compactor)
      %w[one two].each do |text|
        agent.run([user("#{text} #{"word " * 200}")]) do |event|
          store.record(event.message) if event.type == "message_end" && event.message
        end
      end
      clock.advance(2000)
      made = agent.compact

      assert_equal [4, :compacted], [server.requests.size, made&.status]
    end
  end

  # The screen reads the keys while it is told of the wait, so a message can
  # be in before the wait itself has begun.
  def test_a_message_sent_as_the_wait_is_announced_ends_it
    clock = Clock.new
    FakeLLM.run(used_up(START + 7200), answer) do |url, server|
      agent = loop_for(url, clock)
      agent.run([user("go")]) do |event|
        agent.steer(user("and this")) if event.type == "limit_wait_start"
      end

      assert_equal [2, :done, 0], [server.requests.size, agent.verdict.kind, clock.polls]
      assert_includes JSON.generate(server.requests.last.json.fetch("messages")), "and this"
    end
  end

  def test_a_message_sent_as_the_wait_before_the_first_request_is_announced_ends_it
    clock = Clock.new
    FakeLLM.run(answer) do |url, server|
      agent = loop_for(url, clock, messages: [user("go")])
      agent.run([], not_before: START + 7200) do |event|
        agent.steer(user("and this")) if event.type == "limit_wait_start"
      end

      assert_equal [1, :done, 0], [server.requests.size, agent.verdict.kind, clock.polls]
    end
  end

  def test_with_retrying_turned_off_a_limit_is_told_and_not_waited_for
    ran = run_limited(used_up(START + 600), answer, settings: { enabled: false })

    assert_stopped(ran, "Usage limit reached. Resumes at")
  end

  def test_a_run_that_has_not_reached_its_time_waits_before_the_first_request
    clock = Clock.new
    FakeLLM.run(answer) do |url, server|
      agent = loop_for(url, clock, messages: [user("go")])
      seen = []
      clock.during { seen << server.requests.size }
      events = []
      agent.run([], not_before: START + 1800) { |event| events << event }

      assert_equal [[0, 0, 0], 1, :done], [seen, server.requests.size, agent.verdict.kind]
      assert_equal [nil], events.select { |event| event.type == "limit_wait_start" }.map(&:message)
    end
  end

  def test_esc_before_the_first_request_sends_nothing
    clock = Clock.new
    FakeLLM.run(answer) do |url, server|
      kept = []
      agent = loop_for(url, clock, messages: [user("go")], keep_pause: ->(pause) { kept << pause })
      clock.during { agent.decline }
      types = []
      agent.run([], not_before: START + 1800) { |event| types << event.type }

      assert_equal [0, :cancelled, [nil]], [server.requests.size, agent.verdict.kind, kept]
      assert_equal %w[agent_start limit_wait_start limit_wait_end agent_end], types
    end
  end

  # How the screen's loop, which print mode builds, comes to wait.
  def test_a_loop_given_its_gate_after_it_was_built_waits
    clock = Clock.new
    FakeLLM.run(used_up(START + 600), answer) do |url, server|
      agent = loop_for(url, clock, waits: false)
      agent.gate = gate(clock)
      agent.run([user("go")])

      assert_equal [2, :done], [server.requests.size, agent.verdict.kind]
    end
  end

  # print and JSON mode, with the real program.
  def limited_program(*args)
    message = "quota"
    resets_at = Time.now + 7980
    FakeLLM.run(used_up(resets_at, message: message), answer) do |url, server|
      Dir.mktmpdir("tlruby-limit") do |home|
        out, err, status = FakeLLM.tlruby(url, *args, home: home, chdir: home)
        saved = Dir.glob("#{home}/.tlruby/agent/sessions/*/*.jsonl").flat_map { |path| File.readlines(path) }
        yield out, err, status, server.requests.size, saved.map { |line| JSON.parse(line) }
      end
    end
  end

  SHOWN = /Usage limit reached\. Resumes at (?:[A-Z][a-z]{2} \d+ )?\d\d:\d\d \(in 2h 1[23]m\)/

  def test_print_mode_does_not_wait_and_fails_with_the_reset_time
    limited_program("-p", "one", "two") do |out, err, status, requests, saved|
      assert_equal ["", 1, 1], [out, status.exitstatus, requests]
      assert_match SHOWN, err
      assert_equal ["usage_limit"], saved.filter_map { |entry| entry.dig("data", "why") }
    end
  end

  def test_json_mode_does_not_wait_and_fails_with_the_reset_time
    limited_program("--mode", "json", "one", "two") do |out, err, status, requests, _saved|
      assert_equal [1, 1], [status.exitstatus, requests]
      assert_match SHOWN, err
      refute_includes out, "limit_wait"
    end
  end
end
