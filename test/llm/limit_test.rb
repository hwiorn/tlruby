# frozen_string_literal: true

require "test_helper"
require "async"
require "json"
require "tlruby/llm/limit"
require "tlruby/llm/openai_responses"
require "tlruby/llm/anthropic"
require_relative "../support/fake_llm"

class LimitClassificationTest < Minitest::Test
  NOW = Time.utc(2026, 12, 25, 12, 0, 0)

  def of(status, error = nil, headers: {}, text: nil, body: nil)
    body ||= error ? JSON.generate({ type: "error", error: error }) : ""
    failure = status && TLRuby::LLM::Failure.new(status: status, headers: headers, body: body)
    TLRuby::LLM::Limit.of(text || "#{status} #{body}", failure, now: NOW)
  end

  def rate(headers = {}, message: "slow down")
    of(429, { type: "rate_limit_error", message: message }, headers: headers)
  end

  def spent(message, status: 400, **fields) = of(status, { type: "invalid_request_error", message: message, **fields })

  def resets(value) = of(429, { type: "usage_limit_reached", resets_at: value })

  def test_a_429_is_temporary_with_the_wait_the_server_asks_for
    assert_equal [:temporary, 7.0], rate({ "retry-after" => "7" }).to_a.values_at(0, 2)
    assert_in_delta 1.5, rate({ "retry-after-ms" => "1500", "retry-after" => "9" }).wait
    assert_in_delta 30.0, rate({ "retry-after" => (NOW + 30).httpdate }).wait
    assert_nil rate.wait
  end

  def test_an_exhausted_limit_of_the_headers_says_how_long_to_wait
    headers = { "anthropic-ratelimit-requests-remaining" => "0",
                "anthropic-ratelimit-requests-reset" => "2026-12-25T12:00:20Z",
                "anthropic-ratelimit-input-tokens-remaining" => "0",
                "anthropic-ratelimit-input-tokens-reset" => "2026-12-25T12:00:45Z",
                "anthropic-ratelimit-tokens-remaining" => "10",
                "anthropic-ratelimit-tokens-reset" => "2026-12-25T13:00:00Z" }

    assert_in_delta 45.0, rate(headers).wait
    assert_in_delta 5.0, rate(headers.merge("retry-after" => "5")).wait, 0.001, "retry-after is the server's own ask"
    assert_nil rate({ "anthropic-ratelimit-tokens-remaining" => "0",
                      "anthropic-ratelimit-tokens-reset" => "soon" }).wait
  end

  def test_overloads_and_server_errors_are_temporary
    [of(529, { type: "overloaded_error", message: "Overloaded" }), of(500), of(503, body: "<html>"),
     of(429, { type: "rate_limit_error", message: "x", details: { error_code: "ramp_limit_exceeded" } },
        headers: { "retry-after" => "60" }),
     of(nil, text: "Connection refused - connect(2)")].each { |limit| assert_equal :temporary, limit.kind }
  end

  def test_the_monthly_cap_of_the_tier_is_a_usage_limit_with_the_date_in_its_words
    limit = of(429, { type: "rate_limit_error",
                      message: "You have reached your monthly spend. You will regain access on " \
                               "2027-01-01 at 00:00 UTC.",
                      details: { error_code: "enforced_spend_limit_reached" } })

    assert_equal [:usage, Time.utc(2027, 1, 1)], [limit.kind, limit.resets_at]
  end

  def test_a_spend_limit_the_user_set_is_a_usage_limit_although_it_is_a_400
    ["You have reached your specified API usage limits. You will regain access on 2026-12-31 at 18:30 UTC.",
     "You have reached your specified workspace API usage limits. You will regain access on " \
     "2026-12-31 at 18:30 UTC."].each do |message|
      limit = spent(message)

      assert_equal [:usage, Time.utc(2026, 12, 31, 18, 30)], [limit.kind, limit.resets_at], message
    end
  end

  def test_a_usage_limit_takes_resets_at_and_is_never_earlier_than_retry_after
    assert_equal [:usage, NOW + 3600], resets((NOW + 3600).to_i).to_a.values_at(0, 1)
    later = of(429, { type: "usage_limit_reached", resets_at: (NOW + 10).to_i }, headers: { "retry-after" => "90" })

    assert_equal NOW + 90, later.resets_at
  end

  def test_a_resets_at_of_a_plain_rate_limit_is_the_wait_it_asks
    limit = of(429, { type: "rate_limit_exceeded", code: "rate_limit_exceeded", resets_at: (NOW + 12).to_i })

    assert_equal [:temporary, 12.0], limit.to_a.values_at(0, 2)
  end

  def test_words_of_a_wait_give_the_reset_time
    limit = of(429, { type: "usage_limit_reached",
                      message: "You have hit your ChatGPT usage limit (plus plan). Try again in ~90 min." })

    assert_equal NOW + 5400, limit.resets_at
  end

  def test_a_usage_limit_without_a_time_has_none
    [of(429, { type: "usage_limit_reached" }), of(nil, text: "429 quota exceeded"),
     of(nil, text: "Error Code subscription_sharing_usage_limit_exceeded: no"),
     of(nil, text: "Monthly usage limit reached")].each do |limit|
      assert_equal [:usage, nil], [limit.kind, limit.resets_at]
    end
  end

  def test_money_is_billing
    [of(429, { type: "insufficient_quota", code: "insufficient_quota",
               message: "You exceeded your current quota, please check your plan and billing details." }),
     of(402, { type: "billing_error", message: "payment" }),
     spent("Your credit balance is too low to access the Anthropic API."),
     of(429, { code: "usage_not_included" }),
     of(nil, text: "out of budget")].each { |limit| assert_equal :billing, limit.kind }
  end

  def test_what_no_retry_mends_is_fatal
    [spent("max_tokens is too large"), of(401, { type: "authentication_error", message: "invalid x-api-key" }),
     of(nil, text: "The operation was aborted")].each { |limit| assert_equal :fatal, limit.kind }
  end

  def test_times_that_are_no_numbers_or_absurdly_far_are_not_taken
    far = (NOW + (36 * 86_400)).to_i
    ["tomorrow", nil, true, [1], 1e300, far, 99_999_999_999].each do |value|
      assert_nil resets(value).resets_at, value.inspect
    end
    assert_equal NOW + (35 * 86_400), resets((NOW + (35 * 86_400)).to_i).resets_at
    ["99999999999", "Infinity", "NaN", "soon", "1e400"].each do |value|
      assert_nil rate({ "retry-after" => value }).wait, value
    end
    assert_nil spent("You have reached your specified API usage limits. You will regain access on " \
                     "2099-01-01 at 00:00 UTC.").resets_at
    assert_nil spent("You have reached your specified API usage limits. You will regain access on " \
                     "2026-13-45 at 00:00 UTC.").resets_at
  end

  def test_a_time_in_the_past_means_now
    assert_equal NOW, resets((NOW - 3600).to_i).resets_at
    assert_in_delta 0.0, rate({ "retry-after" => "-5" }).wait
    assert_in_delta 0.0, rate({ "retry-after" => (NOW - 60).httpdate }).wait
  end

  def test_the_body_inside_the_words_of_an_error_is_read_when_nothing_else_came_with_it
    text = "429 #{JSON.generate({ error: { type: "usage_limit_reached", resets_at: (NOW + 60).to_i } })}"

    assert_equal [:usage, NOW + 60], TLRuby::LLM::Limit.of(text, now: NOW).to_a.values_at(0, 1)
  end

  def test_bytes_that_are_no_utf8_and_an_error_that_is_no_object_do_no_harm
    assert_equal :temporary, of(500, body: "\xff\xfe".b).kind
    assert_equal :temporary, of(500, body: '{"error":"busy"}').kind
    assert_equal :fatal, of(400, body: '{"error":{"message":"x","details":"y"}}').kind
    assert_equal :fatal, of(400, body: "[1]").kind
  end
end

class PauseNoticeTest < Minitest::Test
  NOW = Time.local(2026, 12, 25, 18, 47, 0)

  def pause(why, resets_at = nil, message: "429 slow")
    TLRuby::LLM::Pause.new(why: why, message: message, resets_at: resets_at)
  end

  def test_the_reset_time_is_local_with_the_time_left
    assert_equal "Usage limit reached. Resumes at 21:00 (in 2h 13m)",
                 pause("usage_limit", Time.local(2026, 12, 25, 21, 0)).notice(now: NOW)
    assert_equal "Usage limit reached. Resumes at Jan 1 09:00 (in 6d 14h)",
                 pause("usage_limit", Time.local(2027, 1, 1, 9, 0)).notice(now: NOW)
    assert_equal "Usage limit reached. Resumes at 18:47 (in 30s)",
                 pause("usage_limit", NOW + 30).notice(now: NOW)
    assert_equal "Usage limit reached. Resumes at 18:59 (in 12m)",
                 pause("usage_limit", NOW + 720).notice(now: NOW)
  end

  def test_the_other_reasons_are_said
    assert_equal "Usage limit reached. The reset time is unknown", pause("usage_limit").notice(now: NOW)
    assert_equal "Usage limit reached. The limit has lifted", pause("usage_limit", NOW - 1).notice(now: NOW)
    assert_equal "The provider reports a billing problem", pause("billing").notice(now: NOW)
    assert_equal "The request kept failing after every retry", pause("retries").notice(now: NOW)
    assert_equal "The request failed", pause("error").notice(now: NOW)
  end

  def test_control_characters_are_stripped_from_what_is_shown
    said = pause("error", message: "bad\e[31m red\e[0m\e]0;title\a\x00\r\nnext\tone#{"x" * 600}").message

    assert_equal "bad red next one#{"x" * 484}", said
  end

  def test_a_retry_says_which_it_is_and_how_long_it_waits
    assert_equal "Rate limited. Retry 3/10 in 24s", TLRuby::LLM::Limit.retry_notice(3, 10, 23_400, "429 slow down")
    assert_equal "Request failed. Retry 1/10 in 2s", TLRuby::LLM::Limit.retry_notice(1, 10, 2000, "503 busy")
  end
end

class GateTest < Minitest::Test
  Signal = Struct.new(:aborted?)

  def setup
    @now = Time.utc(2026, 1, 1)
    @during = nil
    @polls = 0
    @gate = TLRuby::LLM::Limit::Gate.new(now: -> { @now }, pause: lambda do |_seconds|
      @polls += 1
      @during&.call(@polls)
      @now += 10
    end)
  end

  def test_it_opens_when_the_wall_clock_passes_the_time_and_not_before
    assert_equal :open, @gate.wait(@now + 30, nil)
    assert_equal 3, @polls
    assert_nil @gate.resets_at
  end

  def test_a_clock_that_jumps_as_after_sleep_opens_it_at_once
    @during = ->(_) { @now += 86_400 }

    assert_equal :open, @gate.wait(@now + 3600, nil)
    assert_equal 1, @polls
  end

  def test_the_signal_and_the_waiter_end_a_wait
    signal = Signal.new(false)
    @during = ->(polls) { signal[:aborted?] = true if polls == 2 }

    assert_equal :cancelled, @gate.wait(@now + 3600, signal)
    assert_equal :woken, @gate.wait(@now + 3600, nil) { true }
    assert_nil @gate.resets_at, "a waiter that left holds nobody"
  end

  def test_those_waiting_together_wait_for_the_latest_of_their_times
    opened = []
    first = @now + 20
    later = @now + 50
    shared = TLRuby::LLM::Limit::Gate.new(now: -> { @now }, pause: ->(_seconds) { Fiber.yield })
    one = Fiber.new { opened << [shared.wait(first, nil), @now] }
    second = Fiber.new { opened << [shared.wait(later, nil), @now] }
    one.resume
    second.resume

    assert_equal later, shared.resets_at
    @now += 30
    one.resume

    assert_empty opened, "the earlier one waits for the later one's time"
    @now += 30
    one.resume
    second.resume

    assert_equal [%i[open open], 2], [opened.map(&:first), opened.size]
  end
end

class FailureTravelTest < Minitest::Test
  def ask(client, model)
    request = TLRuby::LLM::Request.new(model: model, messages: [TLRuby::LLM::UserMessage.new(content: "hi")],
                                       retries: TLRuby::LLM::Retry.new)
    Sync { client.stream(request) { |_event| nil } }
  end

  def test_status_headers_and_body_travel_with_the_error_and_stay_out_of_the_session_record
    { TLRuby::LLM::Anthropic => "claude-opus-5-5", TLRuby::LLM::OpenAIResponses => "gpt-6.2" }.each do |client, model|
      refused = FakeLLM.raw('{"error":{"message":"slow"}}', status: 429, headers: { "Retry-After" => "7" })
      FakeLLM.run(refused) do |url, _server|
        reply = ask(client.new(api_key: "test-key", http: TLRuby::LLM::HTTP.new, base_url: url), model)

        assert_equal [429, "7", '{"error":{"message":"slow"}}'],
                     [reply.failure.status, reply.failure.headers["retry-after"], reply.failure.body], client.name
        refute_includes reply.to_h.keys, :failure
        refute_match(/retry-after/i, JSON.generate(reply.to_h))
      end
    end
  end

  def test_a_reply_that_was_not_refused_has_no_failure
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, _server|
      client = TLRuby::LLM::Anthropic.new(api_key: "test-key", http: TLRuby::LLM::HTTP.new, base_url: url)

      assert_nil ask(client, "claude-opus-5-5").failure
    end
  end
end
