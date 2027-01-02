# frozen_string_literal: true

# The provider retries and the reading of retry settings are Pi's
# (packages/ai/src/utils/retry.ts and provider-retry.ts at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "socket"
require "time"
require "timeout"
require_relative "limit"
require_relative "network"
require_relative "overflow"

module TLRuby
  module LLM
    # Whether a failed request or reply is tried again, after how long, and how
    # many times. As Pi does it, a whole reply is asked for again by the agent
    # loop, and a request refused before any answer may be sent again by the
    # client, which the provider settings turn on.
    class Retry
      # How often a wait looks whether it was cancelled.
      POLL_SECONDS = 0.05

      # The most of a delay that jitter takes off, in whole seconds, so that
      # what is shown is what is waited.
      JITTER = 0.2

      # A request the server answered with something else than the reply.
      class Refused < RuntimeError
        # @dynamic failure
        attr_reader :failure

        def initialize(message, failure)
          super(message)
          @failure = failure
        end
      end

      # A server asked for a longer wait than the settings allow.
      class DelayTooLong < Refused
      end

      # Pi's retry settings. +provider_max_retries+ and +max_retry_delay_ms+
      # are its retry.provider.maxRetries and maxRetryDelayMs; a delay cap of 0
      # means none. +budget_ms+ is tlruby's own: how long the retries of one
      # request may take in all, unless the delays of the others add up to more.
      class Settings
        # @dynamic enabled, max_retries, base_delay_ms, max_agent_delay_ms, provider_max_retries, max_retry_delay_ms
        attr_reader :enabled, :max_retries, :base_delay_ms, :max_agent_delay_ms, :provider_max_retries,
                    :max_retry_delay_ms
        # @dynamic budget_ms
        attr_reader :budget_ms

        def initialize(enabled: true, max_retries: 10, base_delay_ms: 2000, max_agent_delay_ms: 120_000,
                       provider_max_retries: 0, max_retry_delay_ms: 60_000, budget_ms: 600_000)
          @enabled = enabled
          @max_retries = max_retries
          @base_delay_ms = base_delay_ms
          @max_agent_delay_ms = max_agent_delay_ms
          @provider_max_retries = provider_max_retries
          @max_retry_delay_ms = max_retry_delay_ms
          @budget_ms = budget_ms
        end
      end

      # What to do about a failed reply: +delay_ms+ to wait and ask again,
      # +limit+ for a limit or a bill that retrying does not lift, or neither.
      class Step
        # @dynamic delay_ms, limit
        attr_reader :delay_ms, :limit

        def initialize(delay_ms: nil, limit: nil)
          @delay_ms = delay_ms
          @limit = limit
        end
      end

      # +resent+ counts the requests the client sent again.
      # @dynamic settings, resent
      attr_reader :settings, :resent
      # @dynamic listener=, rewriter=
      # Who is told of each response of #post, refused ones too, or nil.
      attr_writer :listener
      # What changes the headers #post sends, or nil.
      attr_writer :rewriter

      def self.retryable?(message)
        text = message.error_message
        return false unless message.stop_reason == "error" && text

        Limit.of(text, message.failure).kind == :temporary
      end

      # +resends+ bounds the client's resends below what the settings allow.
      def initialize(settings = Settings.new, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                     pause: ->(seconds) { sleep(seconds) }, random: -> { rand }, now: -> { Time.now }, resends: nil)
        @settings = settings
        @listener = nil
        @rewriter = nil
        @clock = clock
        @pause = pause
        @random = random
        @now = now
        @resends = resends
        @resent = 0
      end

      # This policy for one request of a run that has +resends+ tries left, so
      # that the client's resends are among them and not on top of them.
      def allowing(resends)
        copy = Retry.new(settings, clock: @clock, pause: @pause, random: @random, now: @now, resends: resends)
        copy.listener = @listener
        copy.rewriter = @rewriter
        copy
      end

      # The clock +since+ is read on.
      def time = @clock.call

      # The wall clock that reset times are told by.
      def now = @now.call

      # What to do about +message+, the reply to the request that would be asked
      # for the +attempt+th time again. +since+ is when its first failure was.
      def step(message, attempt, context_window: nil, since: nil)
        text = message.error_message
        return Step.new unless message.stop_reason == "error" && text
        return Step.new if Overflow.context_overflow?(message, context_window: context_window)

        limit = Limit.of(text, message.failure, now: @now.call)
        case limit.kind
        when :usage, :billing then Step.new(limit: limit)
        when :temporary then again(limit.wait, attempt, since)
        else Step.new
        end
      end

      # How long to wait before asking for the reply +message+ again, as its
      # +attempt+, or nil when it is not to be asked for.
      def delay_ms(message, attempt, context_window: nil, since: nil)
        step(message, attempt, context_window: context_window, since: since).delay_ms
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
        allowed = [settings.provider_max_retries, @resends].compact.min.to_i
        retries_made = 0
        rewriter = @rewriter
        headers = rewriter.call(headers) if rewriter
        # What is rescued below is named there, loaded or not.
        LLM.load_network
        loop do
          response = nil #: Net::HTTPResponse?
          accepted = false
          failure = nil #: StandardError?
          begin
            http.post(uri, headers, body, resend: -> { resend? }) do |received|
              response = received
              @listener&.call(received)
              if received.code == "200"
                accepted = true
                yield received
              else
                # Raised after the block, so the body is read and the connection kept.
                failure = refused(received, refusal.call(received))
              end
            end
          # No server was reached, or it was lost.
          rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => error
            # Part of the answer may have arrived: asking again is the loop's to decide.
            raise if accepted

            failure = error
          end
          return unless failure

          delay = request_delay_ms(response, failure, retries_made) if retries_made < allowed && resends_left?
          raise failure unless delay && wait(delay, signal)

          retries_made += 1
          @resent += 1
        end
      end

      private

      def resends_left?
        most = @resends
        most.nil? || @resent < most
      end

      # Whether the transport may send a request again, which counts as a try.
      def resend?
        return false unless resends_left?

        @resent += 1
        true
      end

      def refused(response, message)
        failure = Failure.new(status: response.code.to_i, headers: response.each_header.to_h, body: response.body)
        Refused.new(message, failure)
      end

      def again(wait, attempt, since)
        spent = since ? (time - since) * 1000 : 0.0
        left = (budget_ms - spent).round
        asked = (wait * 1000).ceil if wait
        # A wait that does not fit is waited as a usage limit is. Once the tries
        # are used up, only one longer than the whole budget is.
        if asked && asked > left && asked.positive? && (attempt <= settings.max_retries || asked > budget_ms)
          return Step.new(limit: Limit.new(:usage, resets_at: @now.call + wait.to_f))
        end
        return Step.new unless settings.enabled && attempt <= settings.max_retries && left.positive?

        delay = backoff_ms(attempt)
        delay = asked if asked && asked > delay
        Step.new(delay_ms: delay > left ? left : delay)
      end

      def backoff_ms(attempt)
        full = settings.base_delay_ms << (attempt - 1)
        full = settings.max_agent_delay_ms if full > settings.max_agent_delay_ms
        full - (((full * JITTER * @random.call) / 1000).floor * 1000)
      end

      # The budget, or what the delays of all the retries add up to when that is
      # longer, so that as many retries as the user asked for are made.
      def budget_ms
        cap = settings.max_agent_delay_ms
        delay = settings.base_delay_ms
        total = 0
        settings.max_retries.times do |made|
          break total += cap * (settings.max_retries - made) if delay >= cap || delay.zero?

          total += delay
          delay *= 2
        end
        total > settings.budget_ms ? total : settings.budget_ms
      end

      def request_delay_ms(response, failure, retries_made)
        return unless retried_by_status?(response)

        asked = response && Limit.asked_ms(response.each_header.to_h, @now.call)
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

      def within_cap(delay, failure)
        cap = settings.max_retry_delay_ms
        return delay unless cap.positive? && delay > cap

        answered = failure.failure if failure.is_a?(Refused)
        raise DelayTooLong.new("Server requested #{(delay / 1000.0).ceil}s retry delay " \
                               "(max: #{(cap / 1000.0).ceil}s). #{failure.message}", answered)
      end
    end
  end
end
