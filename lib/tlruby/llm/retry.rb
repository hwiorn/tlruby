# frozen_string_literal: true

# The classification and the delays are Pi's (packages/ai/src/utils/retry.ts and
# provider-retry.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc.
# See NOTICE.

require "openssl"
require "socket"
require "time"
require "timeout"
require_relative "overflow"

module TLRuby
  module LLM
    # Whether a failed request or reply is tried again, after how long, and how
    # many times. As Pi does it, a whole reply is asked for again by the agent
    # loop, and a request refused before any answer may be sent again by the
    # client, which the provider settings turn on.
    class Retry
      # Limits of a subscription or an account, which waiting does not lift.
      NON_RETRYABLE = Regexp.new([
        "GoUsageLimitError", "FreeUsageLimitError", "Monthly usage limit reached", "available balance",
        "insufficient_quota", "out of budget", "quota exceeded", "billing",
        "subscription_sharing_usage_limit_exceeded", "subscription_sharing_workplace_individual_usage_limit_exceeded",
        '"code"\s*:\s*"?1308(?![0-9])', "reached (?:your monthly|today's) .*?(?:allowance|limit)",
        "Monthly Google AI Ultra allowance reached", "is not available on the Google AI Ultra plan"
      ].join("|"), Regexp::IGNORECASE)

      RETRYABLE = Regexp.new([
        "overloaded", "server_busy", "servers are currently busy", "currently experiencing high demand",
        "model is at capacity", "admission ceiling", "rate.?limit", "too many requests", "^throttling error:",
        "rate increased too quickly", "(?<![a-z0-9])(?:429|500|502|503|504|520|524|525)(?![a-z0-9])",
        "service.?(?:is.?)?(?:temporarily.?)?unavailable", "provider.?(?:is.?)?temporarily.?unavailable",
        "server.?error", "internal.?error", "provider.?returned.?(?:an.?)?error", '"type"\s*:\s*"api_error"',
        "exceeded request buffer limit while retrying upstream", "unable to forward upstream",
        "upstream.?request.?failed", "upstream_stream_read_error", "stream was interrupted",
        "http/?2 stream failed", "upstream.?sse.?stream.?failed", "network.?error", "connection.?error",
        "connection.?refused", "connection.?lost", "connection.?closed", "other side closed", "fetch failed",
        'request to \S+ failed, reason:', "getaddrinfo",
        "(?<![a-z0-9_])(?:ECONNRESET|ECONNABORTED|ECONNREFUSED|ETIMEDOUT|EPIPE)(?![a-z0-9_])",
        "connection reset by peer", "ENOTFOUND", "EAI_AGAIN", "upstream.?connect", "reset before headers",
        "socket hang up", "socket connection was closed", "timed? out", "timeout", "terminated",
        "schema_enforcement_failed", "websocket.?closed", "websocket.?error",
        "websocket.?connection.?limit.?reached", "ended without", "stream ended before message_stop",
        "stream ended before a terminal response event", "http2 request did not get a response",
        "provider finish_reason: error", "provider stopped with: error",
        "provider stopped with: malformed_response", "returned an empty response",
        "stopped before completing the response", "stream disconnected before completion",
        "cut short after the reply had begun", "ended the response before it was complete",
        "connection to the provider was reset", "reported a failure while generating the response",
        "pending stream has been canceled", "retry delay", "you can retry your request", "try your request again",
        "please retry your request", "repeat the request later", "ResourceExhausted",
        "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable",
        # Ruby's words for transport failures Pi knows by Node's.
        "end of file reached", "broken pipe", "unexpected eof", "no route to host", "network is unreachable",
        "failed to open tcp connection"
      ].join("|"), Regexp::IGNORECASE)

      # How often a wait looks whether it was cancelled.
      POLL_SECONDS = 0.05

      # A server asked for a longer wait than the settings allow.
      class DelayTooLong < StandardError
      end

      # Pi's retry settings and their defaults. +provider_max_retries+ and
      # +max_retry_delay_ms+ are its retry.provider.maxRetries and
      # maxRetryDelayMs; a delay cap of 0 means none.
      class Settings
        # @dynamic enabled, max_retries, base_delay_ms, max_agent_delay_ms, provider_max_retries, max_retry_delay_ms
        attr_reader :enabled, :max_retries, :base_delay_ms, :max_agent_delay_ms, :provider_max_retries,
                    :max_retry_delay_ms

        def initialize(enabled: true, max_retries: 3, base_delay_ms: 2000, max_agent_delay_ms: 60_000,
                       provider_max_retries: 0, max_retry_delay_ms: 60_000)
          @enabled = enabled
          @max_retries = max_retries
          @base_delay_ms = base_delay_ms
          @max_agent_delay_ms = max_agent_delay_ms
          @provider_max_retries = provider_max_retries
          @max_retry_delay_ms = max_retry_delay_ms
        end
      end

      # @dynamic settings
      attr_reader :settings

      def self.retryable?(message)
        text = message.error_message
        return false unless message.stop_reason == "error" && text

        !NON_RETRYABLE.match?(text) && RETRYABLE.match?(text)
      end

      def initialize(settings = Settings.new, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                     pause: ->(seconds) { sleep(seconds) }, random: -> { rand }, now: -> { Time.now })
        @settings = settings
        @clock = clock
        @pause = pause
        @random = random
        @now = now
      end

      # How long to wait before asking for the reply +message+ again, as its
      # +attempt+, or nil when it is not to be asked for.
      def delay_ms(message, attempt, context_window: nil)
        return unless settings.enabled && attempt <= settings.max_retries && Retry.retryable?(message)
        return if Overflow.context_overflow?(message, context_window: context_window)

        [settings.base_delay_ms << (attempt - 1), settings.max_agent_delay_ms].min
      end

      # Waits, without holding up other fibers. Returns false as soon as
      # +signal+ is aborted.
      def wait(milliseconds, signal)
        deadline = @clock.call + (milliseconds.to_f / 1000.0)
        loop do
          return false if signal&.aborted?

          left = deadline - @clock.call
          return true unless left.positive?

          @pause.call(left < POLL_SECONDS ? left : POLL_SECONDS)
        end
      end

      # Pi's retryProviderRequest: sends the request and yields an accepted
      # response. A refusal is waited out and sent again as far as the provider
      # settings allow. +refusal+ words a response that is not a 200.
      def post(http, uri, headers, body, signal:, refusal:)
        retries_made = 0
        loop do
          response = nil #: Net::HTTPResponse?
          accepted = false
          failure = nil #: StandardError?
          begin
            http.post(uri, headers, body) do |received|
              response = received
              if received.code == "200"
                accepted = true
                yield received
              else
                # Raised after the block, so the body is read and the connection kept.
                failure = RuntimeError.new(refusal.call(received))
              end
            end
          # No server was reached, or it was lost.
          rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => error
            # Part of the answer may have arrived: asking again is the loop's to decide.
            raise if accepted

            failure = error
          end
          return unless failure

          delay = request_delay_ms(response, failure.message, retries_made)
          raise failure unless delay && wait(delay, signal)

          retries_made += 1
        end
      end

      private

      def request_delay_ms(response, failure, retries_made)
        return unless retries_made < settings.provider_max_retries && retried_by_status?(response)

        asked = response && asked_delay_ms(response)
        return within_cap(asked, failure) if asked

        [0.5 * (1 << retries_made), 8.0].min.to_f * 1000 * (1 - (@random.call * 0.25))
      end

      # As the OpenAI and Anthropic SDKs decide, which Pi follows. A request
      # that got no response at all is sent again.
      def retried_by_status?(response)
        return true unless response

        case response["x-should-retry"]
        when "true" then true
        when "false" then false
        else
          status = response.code.to_i
          [408, 409, 429].include?(status) || status >= 500
        end
      end

      def asked_delay_ms(response)
        milliseconds = number(response["retry-after-ms"])
        return milliseconds if milliseconds

        after = response["retry-after"]
        return unless after

        seconds = number(after)
        seconds ? seconds * 1000 : until_date(after)
      end

      # The number a header starts with, as JavaScript's parseFloat reads it.
      def number(text)
        digits = text.to_s[/\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?/]
        return unless digits

        value = digits.to_f
        value if value.finite?
      end

      def until_date(text)
        (Time.httpdate(text) - @now.call) * 1000
      rescue ArgumentError
        # Neither a number nor a date: the backoff is used.
        nil
      end

      def within_cap(delay, failure)
        cap = settings.max_retry_delay_ms
        return delay unless cap.positive? && delay > cap

        raise DelayTooLong, "Server requested #{(delay / 1000.0).ceil}s retry delay " \
                            "(max: #{(cap / 1000.0).ceil}s). #{failure}"
      end
    end
  end
end
