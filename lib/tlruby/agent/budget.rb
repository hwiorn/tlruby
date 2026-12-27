# frozen_string_literal: true

module TLRuby
  module Agent
    # Family-wide atomic budget shared across parent, subagents, PTC, graph
    # nodes, independent verifiers, retries, summaries and reopened work.
    class Budget
      DEFAULT_MAX_ACTIVE = 4
      DEFAULT_MAX_DEPTH = 1

      class LimitExceeded < StandardError; end
      class WriterConflict < StandardError; end

      TokenReservation = Data.define(:input, :output_cap, :total)

      # @dynamic max_active, max_depth, max_tokens, max_seconds, max_submissions
      attr_reader :max_active, :max_depth, :max_tokens, :max_seconds, :max_submissions

      def initialize(max_active: DEFAULT_MAX_ACTIVE, max_depth: DEFAULT_MAX_DEPTH, max_tokens: nil,
                     max_seconds: nil, max_submissions: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        raise ArgumentError, "max_active must be positive" unless max_active.is_a?(Integer) && max_active.positive?
        raise ArgumentError, "max_depth must be positive" unless max_depth.is_a?(Integer) && max_depth.positive?

        @max_active = max_active
        @max_depth = max_depth
        @max_tokens = max_tokens
        @max_seconds = max_seconds&.to_f
        @max_submissions = max_submissions
        @clock = clock
        @started_at = clock.call
        @lock = Mutex.new
        @slot_cond = ConditionVariable.new
        @active = 0
        @submissions = 0
        @spent_tokens = 0
        @reserved_tokens = 0
        @writer_owner = nil #: String?
        @wait_until = nil #: Float?
      end

      def active_children = @lock.synchronize { @active }
      def submissions = @lock.synchronize { @submissions }
      def spent_tokens = @lock.synchronize { @spent_tokens }
      def reserved_tokens = @lock.synchronize { @reserved_tokens }

      def remaining_tokens
        max = @max_tokens
        return nil unless max

        @lock.synchronize do
          rem = max - @spent_tokens - @reserved_tokens
          rem.positive? ? rem : 0
        end
      end

      def elapsed = @clock.call - @started_at

      def limit_met?
        @lock.synchronize do
          mt = @max_tokens
          ms = @max_seconds
          msub = @max_submissions
          tokens_hit = !mt.nil? && (@spent_tokens + @reserved_tokens) >= mt
          time_hit = !ms.nil? && elapsed >= ms
          sub_hit = !msub.nil? && @submissions >= msub
          tokens_hit || time_hit || sub_hit
        end
      end

      def record_submission(depth:)
        @lock.synchronize do
          raise LimitExceeded, "child depth #{depth} exceeds max_depth #{@max_depth}" if depth > @max_depth

          check_limits_locked!
          @submissions += 1
        end
      end

      def acquire_slot
        @lock.synchronize do
          @slot_cond.wait(@lock) while @active >= @max_active
          @active += 1
        end
      end

      def release_slot
        @lock.synchronize do
          @active -= 1 if @active.positive?
          @slot_cond.signal
        end
      end

      # Yields a waiting ancestor's active slot while awaiting a descendant so
      # configured depth > 1 cannot deadlock when max_active is tight.
      def yield_slot
        release_slot
        yield
      ensure
        acquire_slot
      end

      def reserve_tokens(input:, requested_output:)
        @lock.synchronize do
          check_limits_locked!
          max = @max_tokens
          if max
            available = max - @spent_tokens - @reserved_tokens
            raise LimitExceeded, "token budget exhausted" if available <= 0 || input > available

            room = available - input
            output_cap = requested_output < room ? requested_output : room
          else
            output_cap = requested_output
          end
          total = input + output_cap
          @reserved_tokens += total
          TokenReservation.new(input: input, output_cap: output_cap, total: total)
        end
      end

      def reconcile_tokens(reservation, actual_input:, actual_output:)
        @lock.synchronize do
          left = @reserved_tokens - reservation.total
          @reserved_tokens = left.positive? ? left : 0
          @spent_tokens += actual_input + actual_output
        end
      end

      def release_tokens(reservation)
        @lock.synchronize do
          left = @reserved_tokens - reservation.total
          @reserved_tokens = left.positive? ? left : 0
        end
      end

      def add_spent_tokens(tokens)
        return unless tokens.positive?

        @lock.synchronize { @spent_tokens += tokens }
      end

      def pause_family_until(timestamp)
        @lock.synchronize do
          cur = @wait_until
          @wait_until = cur.nil? || timestamp > cur ? timestamp : cur
        end
      end

      def family_waiting?
        @lock.synchronize do
          until_at = @wait_until
          !until_at.nil? && @clock.call < until_at
        end
      end

      def wait_for_family_reset
        loop do
          remaining = @lock.synchronize do
            until_at = @wait_until
            break 0.0 unless until_at

            diff = until_at - @clock.call
            if diff <= 0.0
              @wait_until = nil
              0.0
            else
              diff
            end
          end
          break if remaining <= 0.0

          sleep(remaining < 0.02 ? remaining : 0.02)
        end
      end

      def writer_held? = @lock.synchronize { !@writer_owner.nil? }

      def with_writer(owner)
        @lock.synchronize do
          raise WriterConflict, "writer lease already held by #{@writer_owner}" if @writer_owner && @writer_owner != owner

          @writer_owner = owner
        end
        yield
      ensure
        @lock.synchronize { @writer_owner = nil if @writer_owner == owner }
      end

      private

      def check_limits_locked!
        max = @max_tokens
        raise LimitExceeded, "token budget exhausted" if max && (@spent_tokens + @reserved_tokens) >= max

        secs = @max_seconds
        raise LimitExceeded, "time budget exhausted" if secs && elapsed >= secs

        subs = @max_submissions
        raise LimitExceeded, "submission limit reached" if subs && @submissions >= subs
      end
    end
  end
end
