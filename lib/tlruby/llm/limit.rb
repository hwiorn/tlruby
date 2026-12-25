# frozen_string_literal: true

# What a failed request says about trying again. The error texts that mean a
# limit, a bill or a passing fault are Pi's (packages/ai/src/utils/retry.ts,
# 9d2e941, MIT License). See NOTICE.

require "json"
require "time"

module TLRuby
  module LLM
    # What a server answered with when it refused a request. It travels with the
    # failed reply for the run to decide by, and is not part of the session.
    class Failure
      # @dynamic status, headers, body
      attr_reader :status, :headers, :body

      # +headers+ are keyed in lower case.
      def initialize(status:, headers: {}, body: "")
        @status = status
        @headers = headers
        @body = body.to_s.dup.force_encoding(Encoding::UTF_8).scrub("")
      end
    end

    # The reading of a failed request: whether it is worth another try, and when.
    class Limit
      # No window a provider counts is longer than a calendar month, so a time
      # further off than this is a broken one and is not believed.
      MAX_AHEAD = 35 * 86_400

      USAGE_CODES = %w[usage_limit_reached enforced_spend_limit_reached
                       subscription_sharing_usage_limit_exceeded
                       subscription_sharing_workplace_individual_usage_limit_exceeded].freeze
      BILLING_CODES = %w[insufficient_quota billing_error usage_not_included].freeze

      USAGE = Regexp.new([
        "GoUsageLimitError", "FreeUsageLimitError", "Monthly usage limit reached", "quota exceeded",
        "subscription_sharing_usage_limit_exceeded",
        "subscription_sharing_workplace_individual_usage_limit_exceeded",
        '"code"\s*:\s*"?1308(?![0-9])', "reached (?:your monthly|today's) .*?(?:allowance|limit)",
        "Monthly Google AI Ultra allowance reached", "reached your specified (?:workspace )?API usage limits",
        "hit your (?:ChatGPT )?usage limit", *USAGE_CODES
      ].join("|"), Regexp::IGNORECASE)

      BILLING = /available balance|insufficient_quota|out of budget|billing|credit balance is too low/i

      FATAL = /is not available on the Google AI Ultra plan/i

      TEMPORARY = Regexp.new([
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

      # Stated dates follow words that say what happens then, so that another
      # date in a message is not taken for one.
      DATED = Regexp.new(
        '(?:regain access|resets?|resumes?|available again)(?: (?:on|at))? +(\d{4}-\d{2}-\d{2})' \
        '(?:(?: at |[T ])(\d{2}:\d{2}(?::\d{2})?))?(?:\.\d+)?(?: ?(Z|UTC|GMT|[+-]\d{2}:?\d{2}))?',
        Regexp::IGNORECASE
      )
      RELATIVE = /try again in ~?(\d+(?:\.\d+)?) ?(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?)\b/i
      UNITS = { "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.freeze

      # What a terminal would act on, rather than show.
      CONTROL = /\e\[[0-?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|[[:cntrl:]&&[^\n\t]]/

      SHOWN_CHARACTERS = 500

      # +text+ as one line that is safe to show.
      def self.clean(text) = text.to_s.scrub("").gsub(CONTROL, "").tr("\n\t", "  ")[0, SHOWN_CHARACTERS].to_s

      # What the error +text+, and the server's answer when there was one, say at
      # +now+.
      def self.of(text, failure = nil, now: Time.now)
        said = text.to_s
        error = error_of(failure&.body) || error_of(said[/\{.*\}/m]) || {} #: Hash[String, untyped] # JSON
        headers = failure&.headers || {} #: Hash[String, String]
        case kind_of(said, failure&.status, error)
        when :usage then new(:usage, resets_at: reset_time(said, error, headers, now))
        when :temporary then new(:temporary, wait: wait_of(error, headers, now))
        when :billing then new(:billing)
        else new(:fatal)
        end
      end

      # What the server asks to be left alone for, in milliseconds, as its
      # retry-after headers say it, or nil.
      def self.asked_ms(headers, now)
        after_ms = number(headers["retry-after-ms"])
        return after_ms if after_ms

        said = headers["retry-after"]
        return unless said

        seconds = number(said)
        seconds ? seconds * 1000 : until_date(said, now)
      end

      # The time +seconds+ after 1970, or nil when it is no number or too far off
      # to believe. A time already past means now.
      def self.time_at(seconds, now)
        believed(Time.at(seconds), now) if seconds.is_a?(Numeric) && seconds.to_f.finite?
      end

      def self.retry_notice(attempt, max_attempts, delay_ms, error_message)
        what = error_message.to_s.match?(/429|rate.?limit|too many requests/i) ? "Rate limited" : "Request failed"
        "#{what}. Retry #{attempt}/#{max_attempts} in #{(delay_ms / 1000.0).ceil}s"
      end

      def self.error_of(raw)
        return unless raw

        parsed = JSON.parse(raw)
        found = parsed["error"] if parsed.is_a?(Hash)
        found if found.is_a?(Hash)
      rescue JSON::ParserError
        # A page or plain words: the text is then all there is to go by.
        nil
      end

      def self.kind_of(text, status, error)
        details = error["details"]
        codes = [error["code"], error["type"], (details["error_code"] if details.is_a?(Hash))]
        said = "#{text}\n#{error["message"]}"
        return :billing if codes.intersect?(BILLING_CODES)
        return :usage if codes.intersect?(USAGE_CODES) || said.match?(USAGE)
        # OpenAI's rate limits point at the billing page for more.
        return :temporary if codes.include?("rate_limit_exceeded")
        return :billing if said.match?(BILLING)
        return :fatal if said.match?(FATAL)

        status == 429 || status.to_i >= 500 || text.match?(TEMPORARY) ? :temporary : :fatal
      end

      # The later of what the error states and what its headers ask, so that
      # nothing is sent before either.
      def self.reset_time(text, error, headers, now)
        words = "#{text}\n#{error["message"]}"
        stated = time_at(error["resets_at"], now) || dated(words, now) || relative(words, now)
        asked = asked_ms(headers, now)
        header = asked ? believed(now + (asked / 1000.0), now) : exhausted(headers, now)
        [stated, header].compact.max
      end

      def self.wait_of(error, headers, now)
        asked = asked_ms(headers, now)
        seconds = if asked then asked / 1000.0
                  elsif (reset = exhausted(headers, now) || time_at(error["resets_at"], now)) then reset - now
                  end
        seconds.clamp(0.0, nil) if seconds && seconds.finite? && seconds <= MAX_AHEAD
      end

      # When the limits Anthropic says are used up fill again.
      def self.exhausted(headers, now)
        times = %w[requests tokens input-tokens output-tokens].filter_map do |what|
          next unless headers["anthropic-ratelimit-#{what}-remaining"] == "0"

          stamp(headers["anthropic-ratelimit-#{what}-reset"])
        end
        latest = times.max
        believed(latest, now) if latest
      end

      def self.stamp(text)
        Time.iso8601(text) if text
      rescue ArgumentError
        nil
      end

      def self.dated(words, now)
        found = DATED.match(words)
        return unless found

        date, time, zone = found.captures
        clock = time.to_s.length == 5 ? "#{time}:00" : time || "00:00:00"
        offset = zone.to_s.match?(/\A[+-]/) ? zone : "Z"
        stated = stamp("#{date}T#{clock}#{offset}")
        believed(stated, now) if stated
      end

      def self.relative(words, now)
        found = RELATIVE.match(words)
        return unless found

        amount, unit = found.captures
        believed(now + (amount.to_f * UNITS.fetch(unit.to_s[0].to_s.downcase)), now)
      end

      def self.believed(time, now)
        [time, now].max if time - now <= MAX_AHEAD
      end

      # The number a header starts with, as JavaScript's parseFloat reads it.
      def self.number(text)
        digits = text.to_s[/\A\s*[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?/]
        return unless digits

        value = digits.to_f
        value if value.finite?
      end

      def self.until_date(text, now)
        (Time.httpdate(text) - now) * 1000
      rescue ArgumentError
        nil
      end

      private_class_method :error_of, :kind_of, :reset_time, :wait_of, :exhausted, :stamp, :dated, :relative,
                           :believed, :number, :until_date

      # :temporary, :usage, :billing or :fatal.
      # @dynamic kind, resets_at, wait
      attr_reader :kind, :resets_at, :wait

      # +resets_at+ is when a usage limit lifts, +wait+ the seconds a passing
      # fault asks for; nil when not said.
      def initialize(kind, resets_at: nil, wait: nil)
        @kind = kind
        @resets_at = resets_at
        @wait = wait
      end

      def to_a = [kind, resets_at, wait]

      # Where loops wait for a usage limit to lift. Several may wait on one, and
      # they go on together when the latest of their times has passed. The wall
      # clock is asked at every step, so a machine that slept wakes on time.
      class Gate
        POLL_SECONDS = 0.05

        def initialize(now: -> { Time.now }, pause: ->(seconds) { sleep(seconds) })
          @now = now
          @pause = pause
          @waiting = {} #: Hash[Object, Time]
        end

        # When those waiting now go on, or nil when nobody waits.
        def resets_at = @waiting.values.max

        # Returns :open once +resets_at+ has passed, :woken when the block says
        # so and :cancelled when +signal+ does.
        def wait(resets_at, signal)
          ticket = Object.new
          @waiting[ticket] = resets_at
          begin
            loop do
              return :cancelled if signal&.aborted?
              return :woken if block_given? && yield
              return :open if @now.call >= (@waiting.values.max || resets_at)

              @pause.call(POLL_SECONDS)
            end
          ensure
            @waiting.delete(ticket)
          end
        end
      end
    end

    # Why a run stopped, or waits, for its provider.
    class Pause
      WHYS = %w[usage_limit billing retries error].freeze

      # @dynamic why, message, resets_at
      attr_reader :why, :message, :resets_at

      def initialize(why:, message:, resets_at: nil)
        @why = why
        @message = Limit.clean(message)
        @resets_at = resets_at
      end

      # Whether another request would only meet the same answer.
      def limit? = why == "usage_limit" || why == "billing"

      # The reason in one line, with the reset time on the local clock.
      def notice(now: Time.now)
        case why
        when "usage_limit" then "Usage limit reached. #{reset_words(now)}"
        when "billing" then "The provider reports a billing problem"
        when "retries" then "The request kept failing after every retry"
        else "The request failed"
        end
      end

      # What a user who reopens the session is asked.
      def question(now: Time.now) = "#{notice(now: now)}.\n#{message}\nGo on from where it stopped?"

      private

      def reset_words(now)
        time = resets_at
        return "The reset time is unknown" unless time
        return "The limit has lifted" if time <= now

        at = time.getlocal
        today = at.strftime("%F") == now.getlocal.strftime("%F")
        "Resumes at #{at.strftime(today ? "%H:%M" : "%b %-d %H:%M")} (in #{span(time - now)})"
      end

      def span(seconds)
        return "#{seconds.ceil}s" if seconds < 60

        hours, minutes = (seconds / 60.0).ceil.divmod(60)
        days, hours = hours.divmod(24)
        return "#{days}d #{hours}h" if days.positive?

        hours.positive? ? "#{hours}h #{minutes}m" : "#{minutes}m"
      end
    end
  end
end
