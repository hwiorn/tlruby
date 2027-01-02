# frozen_string_literal: true

# The classification, overflow and provider retry cases are Pi's
# (packages/ai/test/retry.test.ts, overflow.test.ts and provider-retry.test.ts),
# and the agent retry cases follow packages/coding-agent/test/agent-session-retry
# and suite/agent-session-retry-events (9d2e941, MIT License). See NOTICE.

require "test_helper"
require "async"
require "tlruby/llm/anthropic"
require "tlruby/llm/openai_responses"
require "tlruby/agent/loop"
require "tlruby/tools/pipeline"
require_relative "../support/fake_llm"

module RetryFixtures
  NoTools = Struct.new(:tools) do
    def hooks(_event) = []
  end

  # A clock that only moves when something waits on it.
  class FakeTime
    attr_reader :now

    def initialize
      @now = 0.0
    end

    def clock = -> { @now }

    def pause = ->(seconds) { @now += seconds }
  end

  # What a run of the loop did: the loop, the server, its events and how long it
  # waited.
  Ran = Struct.new(:agent, :server, :events, :waited, :records, keyword_init: true) do
    def requests = server.requests.size

    def retry_events = events.select { |event| event.type.start_with?("auto_retry") }

    def delays = retry_events.filter_map(&:delay_ms)
  end

  def failed(text, stop_reason: "error", **usage)
    message = TLRuby::LLM::AssistantMessage.new(model: "claude-opus-5-5", provider: "anthropic",
                                                api: "anthropic-messages")
    message.stop_reason = stop_reason
    message.error_message = text
    usage.each { |name, value| message.usage.public_send("#{name}=", value) }
    message
  end

  def policy(time = FakeTime.new, random: -> { 0.0 }, now: -> { Time.now }, **settings)
    TLRuby::LLM::Retry.new(TLRuby::LLM::Retry::Settings.new(**settings), clock: time.clock, pause: time.pause,
                                                                       random: random, now: now)
  end

  def anthropic(url, **options)
    TLRuby::LLM::Anthropic.new(api_key: "test-key", http: TLRuby::LLM::HTTP.new(**options), base_url: url)
  end

  def pipeline = TLRuby::Tools::Pipeline.new(NoTools.new([]))

  def user(text) = TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new(text)])

  def busy(headers = {}, status: 429)
    FakeLLM.raw('{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}', status: status,
                                                                                               headers: headers)
  end

  def answer(text = "done") = FakeLLM.reply(FakeLLM.text_events(text))

  # Half an answer, then the connection is gone.
  def cut_off(text = "half")
    start = [FakeLLM.message_start, *FakeLLM.text_block(0, text).take(2)]
    FakeLLM.reply(start, finish: :truncate)
  end

  def said(message) = message.content.grep(TLRuby::LLM::Text).map(&:text).join

  # The ten waits of a request that never gets through, with no jitter: they
  # double up to two minutes, which is a little over ten minutes in all.
  SCHEDULE = [2000, 4000, 8000, 16_000, 32_000, 64_000, 120_000, 120_000, 120_000, 120_000].freeze

  # Runs one prompt against +replies+ on a fake clock. +settings+ are the retry
  # settings, +limits+ the run's, the rest goes to the loop.
  def run_agent(*replies, settings: {}, limits: {}, url: nil, http: {}, **options)
    time = FakeTime.new
    FakeLLM.run(*replies) do |fake_url, server|
      records = []
      agent = TLRuby::Agent::Loop.new(client: anthropic(url || fake_url, **http), pipeline: pipeline,
                                      model: "claude-opus-5-5", retries: policy(time, **settings), clock: time.clock,
                                      controller: TLRuby::Agent::Controller.new(limits: TLRuby::Agent::Limits.new(**limits)),
                                      record: ->(data) { records << data }, **options)
      events = []
      agent.run([user("go")]) { |event| events << event }
      Ran.new(agent: agent, server: server, events: events, waited: time.now, records: records)
    end
  end
end

class RetryClassificationTest < Minitest::Test
  include RetryFixtures

  TRANSIENT = [
    "Codex error: Responses websocket connection limit reached (60 minutes).",
    "Codex error: websocket_connection_limit_reached",
    "An error occurred while processing your request. You can retry your request, or contact us.",
    '{"message":"The system encountered an unexpected error during processing. Try your request again."}',
    "ResourceExhausted: Worker local total request limit reached (288/48)",
    "The socket connection was closed unexpectedly. For more information, pass `verbose: true`",
    "Error: exceeded request buffer limit while retrying upstream",
    "The pending stream has been canceled (caused by: getaddrinfo ENOTFOUND bedrock-runtime.example.com)",
    "connect ENOTFOUND api.example.com", "EAI_AGAIN api.example.com", "getaddrinfo failed for api.example.com",
    "read ECONNRESET", "connect ETIMEDOUT 140.82.113.3:443", "write EPIPE", "connect ECONNREFUSED 127.0.0.1:443",
    "ECONNABORTED", "Connection reset by peer",
    "The pending stream has been canceled", "The pending stream has been canceled (caused by: socket closed)",
    "The service is temporarily unavailable. Please retry later.",
    "request to https://oauth2.googleapis.com/token failed, reason:",
    "unknown: Unable to forward upstream stream", "upstream_error: Upstream request failed",
    "upstream_stream_read_error: Upstream response stream was interrupted", "Upstream HTTP/2 stream failed",
    "upstream_error: upstream SSE stream failed",
    "Claude Code's stream from Anthropic was cut short after the reply had begun",
    "The provider is temporarily unavailable. Retry shortly.",
    "The upstream provider is temporarily unavailable. Try again shortly.",
    "The provider ended the response before it was complete.",
    "The connection to the provider was reset. Retry shortly.",
    "The provider reported a failure while generating the response.",
    '{"type":"error","error":{"type":"api_error","message":"Connection closed."}}',
    "Your request rate increased too quickly",
    "OpenAI Responses stream ended before a terminal response event",
    "The system is currently experiencing high demand and cannot process your request.",
    "subscription_sharing_usage_unavailable: Usage cannot be checked.",
    "subscription_sharing_user_unavailable: User cannot be loaded.",
    "overloaded_error", "520 status code (no body)", "524 status code (no body)",
    "525 <!DOCTYPE html><title>SSL handshake failed</title>",
    "Unable to process request. Repeat the request later.",
    "waited 73.4s in queue, reaching this model's admission ceiling of 60s; retry after the hinted delay",
    "Provider finish_reason: error", "Provider stopped with: MALFORMED_RESPONSE",
    "Provider returned an empty response",
    "Upstream error from Relace: The model stopped before completing the response.",
    "Throttling error: Too many tokens, please wait before trying again.",
    "429: slow down", "OpenAI API error (503): status code (no body)",
    "Server requested 86400s retry delay (max: 60s). 429 slow down"
  ].freeze

  # What Ruby says where Node says what Pi looks for.
  RUBY_TRANSPORT = [
    "end of file reached", "Broken pipe", "SSL_read: unexpected eof while reading",
    "Failed to open TCP connection to host:443 (execution expired)", "Net::ReadTimeout with #<TCPSocket:(closed)>",
    "No route to host - connect(2)", "Network is unreachable - connect(2)", "Connection refused - connect(2)",
    "getaddrinfo: Name or service not known"
  ].freeze

  LASTING = [
    "connection limit reached", "Invalid value EXECONNRESET", "Unknown field ETIMEDOUTX",
    "Invalid key ERR_EPIPE_ID", "Provider unavailable for this model", "The provider is unavailable in your region",
    "429 quota exceeded",
    'OpenAI API error (429): {"code":"subscription_sharing_usage_limit_exceeded","message":"Usage limit reached."}',
    'OpenAI API error (429): {"code":"subscription_sharing_workplace_individual_usage_limit_exceeded"}',
    '401 {"type":"error","error":{"type":"authentication_error"},"request_id":"req_011CU503xyz"}',
    "400 image exceeds 5 MB maximum: 5316784 bytes > 5242880 bytes",
    "Validation error: unexpected Throttling error: prefix", "The operation was aborted",
    '{"type":"error","error":{"type":"invalid_request_error","message":"messages: at least one message is required"}}',
    "Provider finish_reason: content_filter", "Provider stopped with: MALFORMED_FUNCTION_CALL",
    "Provider stopped with: SAFETY", '{"type":"error","error":{"type":"api_error","message":"Monthly quota exceeded"}}',
    "SSL_connect returned=1 errno=0 state=error: certificate verify failed", "No API key for provider: anthropic"
  ].freeze

  def test_transient_provider_failures_are_retryable
    (TRANSIENT + RUBY_TRANSPORT).each do |text|
      assert TLRuby::LLM::Retry.retryable?(failed(text)), "not retried: #{text}"
    end
  end

  def test_account_limits_and_bad_requests_are_not_retryable
    LASTING.each { |text| refute TLRuby::LLM::Retry.retryable?(failed(text)), "retried: #{text}" }
  end

  def test_only_a_failed_reply_is_retryable
    refute TLRuby::LLM::Retry.retryable?(failed("overloaded_error", stop_reason: "stop"))
    refute TLRuby::LLM::Retry.retryable?(failed("overloaded_error", stop_reason: "aborted"))
    refute TLRuby::LLM::Retry.retryable?(failed(nil))
  end

  def test_the_delay_doubles_from_two_seconds_and_ten_attempts_are_made
    retries = policy
    delays = (1..11).map { |attempt| retries.delay_ms(failed("503"), attempt) }

    assert_equal [2000, 4000, 8000, 16_000, 32_000, 64_000, 120_000, 120_000, 120_000, 120_000, nil], delays
  end

  def test_jitter_shortens_the_longer_waits_by_whole_seconds_and_at_most_a_fifth
    retries = policy(random: -> { 0.999 })

    assert_equal [2000, 4000, 7000, 13_000, 26_000, 52_000, 97_000],
                 (1..7).map { |attempt| retries.delay_ms(failed("503"), attempt) }
    assert_equal 108_000, policy(random: -> { 0.5 }).delay_ms(failed("503"), 7)
  end

  def test_the_delay_is_capped_and_retrying_can_be_turned_off
    assert_equal 120_000, policy.delay_ms(failed("503"), 7)
    assert_equal 5000, policy(max_retries: 10, max_agent_delay_ms: 5000).delay_ms(failed("503"), 5)
    assert_equal 0, policy(max_agent_delay_ms: 0).delay_ms(failed("503"), 1)
    assert_nil policy(enabled: false).delay_ms(failed("503"), 1)
  end

  def test_an_overflow_is_never_retried_even_when_it_reads_as_transient
    text = "Error: 503 litellm.APIConnectionError: Requested token count exceeds the model's maximum " \
           "context length of 131072 tokens."

    assert TLRuby::LLM::Retry.retryable?(failed(text))
    assert_nil policy.delay_ms(failed(text), 1)
  end
end

class OverflowTest < Minitest::Test
  include RetryFixtures

  OVERFLOW = [
    'github-copilot API error (413): {"message":"failed to parse request","code":""}',
    "custom-provider API error (413): Payload Too Large",
    '413 {"error":{"message":"failed to parse request","code":""}}',
    '413: {"code":"plugin_request_too_large","message":"request too large"}', "413",
    '400: {"message":"Upstream request failed: [invalid_request_error] decoded body exceeds 50331648 bytes"}',
    "request_too_large", '400 {"error":{"type":"request_too_large","message":"Request exceeds the maximum size"}}',
    "Anthropic error: REQUEST_TOO_LARGE",
    "400 `prompt too long; exceeded max context length by 100918 tokens`",
    '400 {"code":"1261","message":"Prompt too long"}', '400 {"code":"1261","message":"Prompt exceeds max length"}',
    "400 The input (516368 tokens) is longer than the model's context length (262144 tokens).",
    "OpenAIException - Requested token count exceeds the model's maximum context length of 131072 tokens.",
    "litellm.ContextWindowExceededError: Context Window exceeded for given call.",
    "Error: 400 Input length (265330) exceeds model's maximum context length (262144).",
    "Provider returned error: Input length 131393 exceeds the maximum allowed input length of 131040 tokens.",
    "400 Prompt has 256468 tokens, but the configured context size is 256000 tokens",
    "Prompt has 5,958,968 tokens, but the configured context size is 256,000 tokens",
    "400 {\"type\":\"error\",\"error\":{\"message\":\"prompt is too long: 213462 tokens > 200000 maximum\"}}",
    "400: Your input exceeds the context window of this model."
  ].freeze

  NOT_OVERFLOW = [
    '400 {"code":"plugin_request_too_large","message":"plugin input rejected"}',
    "400 invalid_request_error: my_plugin_request_too_large_flag was set",
    "Unknown error code xrequest_too_large", "Unknown error code request_too_large2",
    'github-copilot API error (400): {"message":"failed to parse request","code":""}',
    "custom-provider API error (429): Too many requests",
    'github-copilot API error (400): {"message":"failed to parse request: invalid value 413"}',
    "custom-provider API error (400): upstream mentioned OpenAI API error (413): invalid input",
    "custom-provider API error (4130): invalid input", "4130 failed to parse request",
    "500 `model runner crashed unexpectedly`", "400 status code (no body)",
    "Throttling error: Too many tokens, please wait before trying again.",
    "Service unavailable: The service is temporarily unavailable.",
    "Rate limit exceeded, please retry after 30 seconds.", "Too many requests. Please slow down."
  ].freeze

  def overflow?(message, window = nil) = TLRuby::LLM::Overflow.context_overflow?(message, context_window: window)

  def test_errors_that_say_the_context_is_too_long_are_overflow
    OVERFLOW.each { |text| assert overflow?(failed(text)), "not seen as overflow: #{text}" }
  end

  def test_other_errors_are_not_overflow
    NOT_OVERFLOW.each { |text| refute overflow?(failed(text), 200_000), "seen as overflow: #{text}" }
    refute overflow?(failed("413", stop_reason: "stop"))
  end

  def test_an_answer_whose_input_was_over_the_window_is_a_silent_overflow
    assert overflow?(failed(nil, stop_reason: "stop", input: 900, cache_read: 101), 1000)
    refute overflow?(failed(nil, stop_reason: "stop", input: 900, cache_read: 100), 1000)
    refute overflow?(failed(nil, stop_reason: "stop", input: 5000), nil)
    refute overflow?(failed(nil, stop_reason: "toolUse", input: 5000), 1000)
    refute overflow?(failed(nil, stop_reason: "stop", input: 5000, estimated: true), 1000)
  end

  def test_an_answer_cut_off_before_it_began_with_a_full_window_is_overflow
    assert overflow?(failed(nil, stop_reason: "length", input: 58, cache_read: 1_048_512), 1_048_576)
    refute overflow?(failed(nil, stop_reason: "length", input: 1000, output: 4096), 200_000)
    refute overflow?(failed(nil, stop_reason: "length", input: 100), 200_000)
  end
end

# Pi's retry of the request itself, before any of the answer arrives. It is off
# unless the provider settings allow it, as in Pi.
class ProviderRetryTest < Minitest::Test
  include RetryFixtures

  def ask(*replies, time: FakeTime.new, signal: nil, client: :anthropic, **options)
    FakeLLM.run(*replies) do |url, server|
      retries = policy(time, **options)
      request = TLRuby::LLM::Request.new(model: "claude-opus-5-5", messages: [user("go")], retries: retries,
                                         signal: signal)
      made = if client == :anthropic
               anthropic(url)
             else
               client.new(api_key: "test-key", http: TLRuby::LLM::HTTP.new, base_url: url)
             end
      [made.stream(request), server.requests.size, time.now]
    end
  end

  def test_a_429_with_retry_after_is_sent_again_after_that_long
    reply, requests, waited = ask(busy({ "Retry-After" => "7" }), answer, provider_max_retries: 2)

    assert_equal ["stop", "done", 2], [reply.stop_reason, said(reply), requests]
    assert_in_delta 7.0, waited, 0.001
  end

  def test_retry_after_ms_wins_over_retry_after
    _, _, waited = ask(busy({ "retry-after-ms" => "1500", "retry-after" => "30" }), answer, provider_max_retries: 1)

    assert_in_delta 1.5, waited, 0.001
  end

  def test_retry_after_given_as_a_date_is_waited_until
    now = -> { Time.utc(2026, 12, 25, 12, 0, 0) }
    _, requests, waited = ask(busy({ "retry-after" => "Fri, 25 Dec 2026 12:00:09 GMT" }), answer,
                              provider_max_retries: 1, now: now)

    assert_equal 2, requests
    assert_in_delta 9.0, waited, 0.001
  end

  def test_without_a_usable_header_the_backoff_doubles_from_half_a_second_with_jitter
    _, requests, waited = ask(busy({ "retry-after" => "soon" }, status: 503), busy(status: 503), busy(status: 503),
                              answer, provider_max_retries: 3, random: -> { 1.0 })

    assert_equal 4, requests
    assert_in_delta (0.5 + 1.0 + 2.0) * 0.75, waited, 0.001
  end

  def test_the_server_can_forbid_or_ask_for_another_try
    forbidden, once, = ask(busy({ "x-should-retry" => "false" }), answer, provider_max_retries: 2)
    asked, twice, = ask(busy({ "x-should-retry" => "true" }, status: 400), answer, provider_max_retries: 2)
    bad, single, = ask(busy(status: 400), answer, provider_max_retries: 2)

    assert_equal ["error", 1, "stop", 2, "error", 1],
                 [forbidden.stop_reason, once, asked.stop_reason, twice, bad.stop_reason, single]
  end

  def test_a_very_large_retry_after_fails_at_once_and_says_what_was_asked
    reply, requests, waited = ask(busy({ "retry-after" => "86400" }), answer, provider_max_retries: 2)

    assert_equal [1, 0.0, "error"], [requests, waited, reply.stop_reason]
    assert_match(/\AServer requested 86400s retry delay \(max: 60s\)\. 429 \{/, reply.error_message)
  end

  def test_a_cap_of_zero_waits_as_long_as_the_server_asks
    reply, _, waited = ask(busy({ "retry-after" => "3600" }), answer, provider_max_retries: 1, max_retry_delay_ms: 0)

    assert_equal "stop", reply.stop_reason
    assert_in_delta 3600.0, waited, 0.01
  end

  def test_the_provider_settings_are_off_by_default_so_retry_after_is_not_waited_for
    reply, requests, waited = ask(busy({ "retry-after" => "7" }), answer)

    assert_equal ["error", 1, 0.0], [reply.stop_reason, requests, waited]
  end

  def test_a_cancelled_request_is_not_waited_for_or_sent_again
    signal = Struct.new(:aborted?).new(true)
    reply, requests, waited = ask(busy, answer, signal: signal, provider_max_retries: 2)

    assert_equal ["error", 1, 0.0], [reply.stop_reason, requests, waited]
  end

  def test_the_openai_clients_send_a_refused_request_again_too
    ok = FakeLLM.response(FakeLLM.message_item(0, "done"))
    reply, requests, waited = ask(busy({ "retry-after" => "3" }), ok, client: TLRuby::LLM::OpenAIResponses,
                                                                      provider_max_retries: 1)

    assert_equal ["stop", "done", 2], [reply.stop_reason, said(reply), requests]
    assert_in_delta 3.0, waited, 0.001
  end
end

# Pi's retry of a whole reply, with the loop around it.
class RetryLoopTest < Minitest::Test
  include RetryFixtures

  def test_a_bad_request_is_not_retried_after_a_server_error_was
    ran = run_agent(FakeLLM.raw("busy", status: 503), FakeLLM.raw("malformed", status: 400), answer("late"))

    assert_equal 2, ran.requests, "bad request was retried, or the 503 before it was not"
    assert_equal "400 malformed", ran.agent.messages.last.error_message
    assert_equal :blocked, ran.agent.verdict.kind
  end

  def test_a_429_with_retry_after_is_not_sent_again_before_that_long
    ran = run_agent(busy({ "retry-after" => "7" }), answer)

    assert_equal [2, [7000], :done], [ran.requests, ran.delays, ran.agent.verdict.kind]
    assert_in_delta 7.0, ran.waited, 0.001
  end

  def test_a_429_without_retry_after_waits_the_growing_delay
    ran = run_agent(busy, busy, answer)

    assert_equal [3, [2000, 4000], :done], [ran.requests, ran.delays, ran.agent.verdict.kind]
  end

  def test_a_retry_after_within_the_ten_minutes_is_kept_to
    ran = run_agent(busy({ "retry-after" => "300" }), answer)

    assert_equal [2, [300_000], :done], [ran.requests, ran.delays, ran.agent.verdict.kind]
    assert_nil ran.agent.paused
  end

  def test_a_retry_after_longer_than_what_is_left_is_a_usage_limit
    ran = run_agent(busy(status: 503), busy({ "retry-after" => "605" }), answer)

    assert_equal [2, :blocked], [ran.requests, ran.agent.verdict.kind]
    assert_equal "usage_limit", ran.agent.paused.why
    assert_operator ran.agent.paused.resets_at, :>, Time.now + 595
    assert_match(/\AUsage limit reached\. Resumes at /, ran.agent.verdict.reason)
    assert_equal ["auto_retry_end", false, 1], ran.retry_events.last.then { |e| [e.type, e.success, e.attempt] }
  end

  def test_after_ten_failures_the_run_can_be_gone_on_with
    time = FakeTime.new
    FakeLLM.run(*Array.new(11) { busy(status: 503) }, answer) do |url, server|
      agent = TLRuby::Agent::Loop.new(client: anthropic(url), pipeline: pipeline, model: "claude-opus-5-5",
                                      retries: policy(time), clock: time.clock)
      agent.run([user("go")])

      assert_equal [11, :blocked, "retries"], [server.requests.size, agent.verdict.kind, agent.paused.why]
      agent.run([])

      assert_equal [12, :done], [server.requests.size, agent.verdict.kind]
      assert_equal server.requests.first.json.fetch("messages"), server.requests.last.json.fetch("messages")
      assert_nil agent.paused
    end
  end

  def test_a_network_that_is_gone_for_minutes_is_outlasted
    ran = run_agent(*Array.new(8) { FakeLLM.raw(finish: :drop) }, answer)

    assert_equal [9, :done], [ran.requests, ran.agent.verdict.kind]
    assert_operator ran.waited, :>, 240
  end

  def test_the_users_own_max_retries_is_respected_beyond_ten_minutes
    ran = run_agent(busy(status: 503), settings: { max_retries: 20 })

    assert_equal [21, 20], [ran.requests, ran.delays.size]
    assert_equal 3, run_agent(busy(status: 503), settings: { max_retries: 2 }).requests
  end

  def test_client_resends_are_part_of_the_ten_and_do_not_multiply_them
    ran = run_agent(busy(status: 503), settings: { provider_max_retries: 3 })

    assert_equal [11, :blocked], [ran.requests, ran.agent.verdict.kind]
  end

  def test_each_retry_says_which_it_is_and_how_long_it_waits
    ran = run_agent(busy, busy, busy({ "retry-after" => "24" }), answer)
    third = ran.retry_events.fetch(2)

    assert_equal "Rate limited. Retry 3/10 in 24s",
                 TLRuby::LLM::Limit.retry_notice(third.attempt, third.max_attempts, third.delay_ms,
                                                 third.error_message)
  end

  def test_a_503_is_waited_out_and_each_attempt_is_announced_with_its_wait
    ran = run_agent(busy(status: 503), busy(status: 503), answer)
    started, again, ended = ran.retry_events

    assert_equal ["auto_retry_start", 1, 10, 2000], [started.type, started.attempt, started.max_attempts, started.delay_ms]
    assert_match(/\A503 \{/, started.error_message)
    assert_equal [2, 4000], [again.attempt, again.delay_ms]
    assert_equal ["auto_retry_end", true, 2, nil], [ended.type, ended.success, ended.attempt, ended.final_error]
    assert_in_delta 6.0, ran.waited, 0.001
    assert_equal [TLRuby::LLM::UserMessage, TLRuby::LLM::AssistantMessage], ran.agent.messages.map(&:class)
    assert_equal :done, ran.agent.verdict.kind
  end

  def test_one_turn_and_one_verdict_cover_all_the_attempts
    ran = run_agent(busy, answer)
    types = ran.events.map(&:type) - %w[message_update]

    assert_equal %w[agent_start turn_start message_start message_end message_start message_end auto_retry_start
                    message_start message_end auto_retry_end turn_end agent_end], types
    assert_equal 1, ran.records.size
  end

  def test_no_more_than_the_most_attempts_are_made
    ran = run_agent(busy(status: 503))
    fewer = run_agent(busy(status: 503), settings: { max_retries: 1 })
    ended = ran.retry_events.last

    assert_equal [11, SCHEDULE, 2], [ran.requests, ran.delays, fewer.requests]
    assert_in_delta 606.0, ran.waited, 0.001
    assert_equal ["auto_retry_end", false, 10], [ended.type, ended.success, ended.attempt]
    assert_match(/\A503 /, ended.final_error)
    assert_equal :blocked, ran.agent.verdict.kind
  end

  # The transport replaces a connection that died while idle, and a request it
  # sends again to a server that may have read it is one of the eleven attempts.
  def test_the_transport_resend_does_not_multiply_with_the_retries
    { "a connection closed while idle" => [:close, busy(status: 503)],
      "a connection dropped unanswered" => [:keep, FakeLLM.raw(finish: :drop)] }.each do |name, (finish, then_reply)|
      first = FakeLLM.reply(FakeLLM.text_events("first"), finish: finish)
      FakeLLM.run(first, then_reply) do |url, server|
        time = FakeTime.new
        agent = TLRuby::Agent::Loop.new(client: anthropic(url), pipeline: pipeline, model: "claude-opus-5-5",
                                        retries: policy(time), clock: time.clock)
        Sync do
          agent.run([user("one")])
          sleep 0.1
          agent.run([user("two")])
        end

        assert_equal 1 + 11, server.requests.size, name
      end
    end
  end

  def test_an_answer_that_breaks_off_half_way_is_asked_for_again_and_not_kept
    ran = run_agent(cut_off("half"), answer("whole"))
    failed_end = ran.events.find do |event|
      event.type == "message_end" && event.message.is_a?(TLRuby::LLM::AssistantMessage)
    end

    assert_equal "half", said(failed_end.message)
    assert_equal ["whole"], ran.agent.messages.grep(TLRuby::LLM::AssistantMessage).map { |reply| said(reply) }
    refute_includes ran.server.requests.last.body, "half"
    assert_equal [2, :done], [ran.requests, ran.agent.verdict.kind]
  end

  def test_an_overloaded_error_after_the_answer_began_is_retried
    overloaded = { type: "error", error: { type: "overloaded_error", message: "Overloaded" } }
    broken = FakeLLM.reply([FakeLLM.message_start, *FakeLLM.text_block(0, "half"), overloaded])
    ran = run_agent(broken, answer("whole"))

    assert_equal [2, "whole"], [ran.requests, said(ran.agent.messages.last)]
  end

  def test_a_refused_connection_is_retried_and_then_reported
    ran = run_agent(answer, url: "http://127.0.0.1:1")

    assert_equal [SCHEDULE, :blocked], [ran.delays, ran.agent.verdict.kind]
    assert_match(/Connection refused/, ran.agent.verdict.reason)
  end

  def test_a_server_that_never_answers_is_retried_and_then_reported
    ran = run_agent(FakeLLM.raw(finish: :silent), http: { read_timeout: 0.1 })

    assert_equal [11, :blocked], [ran.requests, ran.agent.verdict.kind]
    assert_match(/ReadTimeout/, ran.agent.verdict.reason)
  end

  def test_a_very_large_retry_after_is_not_waited_for
    ran = run_agent(busy({ "retry-after" => "99999999999" }), settings: { provider_max_retries: 2 })

    assert_equal [11, SCHEDULE], [ran.requests, ran.delays]
    assert_in_delta 606.0, ran.waited, 0.001
    assert_match(/\AServer requested 99999999999s retry delay \(max: 60s\)\. 429 /, ran.retry_events.first.error_message)
    # The last try has no resend left, so its error stands as it came.
    assert_match(/\A429 /, ran.agent.verdict.reason)
  end

  def test_cancelling_ends_a_wait_at_once_without_holding_up_the_event_loop
    signal = Struct.new(:aborted?).new(false)
    retries = TLRuby::LLM::Retry.new(TLRuby::LLM::Retry::Settings.new(base_delay_ms: 60_000))
    FakeLLM.run(busy, answer) do |url, server|
      agent = TLRuby::Agent::Loop.new(client: anthropic(url), pipeline: pipeline, model: "claude-opus-5-5",
                                      retries: retries)
      events = []
      began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Sync do |task|
        task.async do
          sleep patient(0.3)
          signal[:aborted?] = true
        end
        agent.run([user("go")], signal: signal) { |event| events << event }
      end

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, patient(5)
      ended = events.find { |event| event.type == "auto_retry_end" }
      assert_equal [false, 1, "Retry cancelled"], [ended.success, ended.attempt, ended.final_error]
      assert_equal [1, :cancelled], [server.requests.size, agent.verdict.kind]
      assert_equal [TLRuby::LLM::UserMessage], agent.messages.map(&:class)
      assert_equal %w[turn_end agent_end], events.map(&:type).last(2)
    end
  end

  def test_the_time_limit_of_the_run_ends_a_wait
    ran = run_agent(busy, answer, limits: { seconds: 1 })

    assert_equal [1, :limit], [ran.requests, ran.agent.verdict.kind]
    assert_match(/\Atime limit of 1 s reached/, ran.agent.verdict.reason)
    assert_equal ran.agent.verdict.reason, ran.retry_events.last.final_error
    assert_in_delta 1.0, ran.waited, 0.001
  end

  def test_a_token_limit_already_reached_forbids_another_attempt
    overloaded = { type: "error", error: { type: "overloaded_error", message: "Overloaded" } }
    ran = run_agent(FakeLLM.reply([FakeLLM.message_start, overloaded]), answer, limits: { tokens: 5 })

    assert_equal [1, [], :limit], [ran.requests, ran.retry_events, ran.agent.verdict.kind]
    assert_match(/\Atoken limit of 5 reached/, ran.agent.verdict.reason)
  end

  def test_a_context_overflow_error_stops_the_run_and_reaches_the_compaction_hook
    seen = []
    body = '{"type":"error","error":{"message":"prompt is too long: 213462 tokens > 200000 maximum"}}'
    ran = run_agent(FakeLLM.raw(body, status: 400), answer, on_overflow: ->(reply) { seen << reply.error_message })

    assert_equal [1, [], :blocked], [ran.requests, ran.retry_events, ran.agent.verdict.kind]
    assert_match(/context window.*not summarized on its own.*400 \{.*prompt is too long/m, ran.agent.verdict.reason)
    assert_equal ["400 #{body}"], seen
  end

  def test_a_silent_overflow_keeps_the_answer_and_stops_the_run
    seen = []
    ran = run_agent(answer("kept"), context_window: 10, on_overflow: ->(reply) { seen << said(reply) })

    assert_equal [1, :blocked, ["kept"]], [ran.requests, ran.agent.verdict.kind, seen]
    assert_match(/context window.*12 tokens.*window of 10/m, ran.agent.verdict.reason)
    assert_equal "kept", said(ran.agent.messages.last)
    assert_equal %w[turn_end agent_end], ran.events.map(&:type).last(2)
  end
end
