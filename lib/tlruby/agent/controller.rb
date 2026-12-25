# frozen_string_literal: true

require_relative "../usage"
require_relative "repetition"

module TLRuby
  module Agent
    # When a run stops of its own accord. No token or time limit unless one is
    # set; repetition is watched unless +repeats+ is nil.
    class Limits
      # Five identical results in a row: a command that is retried, or a build
      # polled with an unchanged log, gets a warning and one more try, and a
      # sleep of another length counts as a new call.
      DEFAULT_REPEATS = 5

      # @dynamic tokens, seconds, repeats
      attr_reader :tokens, :seconds, :repeats

      # +tokens+ and +seconds+ are what one run may spend. Zero and less are
      # mistakes, not "unlimited".
      def initialize(tokens: nil, seconds: nil, repeats: DEFAULT_REPEATS)
        unless tokens.nil? || (tokens.is_a?(Integer) && tokens.positive?)
          raise ArgumentError, "token limit must be a positive whole number, got #{tokens}; leave it unset for no limit"
        end
        unless seconds.nil? || seconds.positive?
          raise ArgumentError, "time limit must be a positive number of seconds, got #{seconds}; " \
                               "leave it unset for no limit"
        end
        unless repeats.nil? || (repeats.is_a?(Integer) && repeats >= 2)
          raise ArgumentError, "repetition limit must be a whole number of at least 2, got #{repeats}"
        end

        @tokens = tokens
        @seconds = seconds
        @repeats = repeats
      end

      def to_h = { "tokens" => tokens, "seconds" => seconds, "repeats" => repeats }.compact
    end

    # Whether the run goes on, and why. +kind+ is :continue, :done, :blocked,
    # :limit or :cancelled.
    class Verdict
      # @dynamic kind, reason
      attr_reader :kind, :reason

      def initialize(kind, reason)
        @kind = kind
        @reason = reason
      end

      # Whether the loop must end although it has more to do. A cancelled run
      # ends by itself, with the reply that says it was aborted.
      def stops? = kind == :limit || kind == :blocked

      def to_h = { "verdict" => kind.to_s, "reason" => reason }
    end

    # What a turn did, as plain data.
    class Turn
      # One tool call with what came of it.
      class Call
        # @dynamic name, arguments, output, error
        attr_reader :name, :arguments, :output, :error

        def initialize(name:, arguments:, output:, error:)
          @name = name
          @arguments = arguments
          @output = output
          @error = error
        end
      end

      # @dynamic stop_reason, error_message, calls, queued, cancelled, prompted, spent, seconds
      attr_reader :stop_reason, :error_message, :calls, :queued, :cancelled, :prompted, :spent, :seconds

      # +queued+: a message waits to be sent. +prompted+: the user said
      # something since the turn before. +spent+ and +seconds+: the whole run so
      # far.
      def initialize(stop_reason: "stop", error_message: nil, calls: [], queued: false, cancelled: false,
                     prompted: false, spent: Usage::Tally.new, seconds: 0.0)
        @stop_reason = stop_reason
        @error_message = error_message
        @calls = calls
        @queued = queued
        @cancelled = cancelled
        @prompted = prompted
        @spent = spent
        @seconds = seconds
      end
    end

    # Decides after every turn. It reads no clock and writes nothing: everything
    # comes in with the turn, and recording the verdict is the caller's. All it
    # keeps is what the latest turns called, and how many of them were cut.
    class Controller
      TRUNCATED = "Response was truncated: the model reached its output token limit."
      # What to do about calls that keep being cut.
      SMALLER = "do the work in smaller pieces, such as a short first write and edits that add to it"

      # @dynamic limits
      attr_reader :limits

      def initialize(limits: Limits.new)
        @limits = limits
        repeats = limits.repeats
        @repetition = Repetition.new(repeats) if repeats
        # The latest turns in a row whose calls were refused as cut short.
        @cut = 0
      end

      # The verdict that forbids another request, if a limit is used up.
      def admit(spent:, seconds:)
        tokens = limits.tokens
        if tokens && spent.total >= tokens
          Verdict.new(:limit, "token limit of #{tokens} reached: #{spent}")
        elsif overdue?(seconds)
          Verdict.new(:limit, "time limit of #{limits.seconds} s reached after #{seconds.round(1)} s: #{spent}")
        end
      end

      def overdue?(seconds)
        limit = limits.seconds
        !!limit && seconds >= limit
      end

      # What to tell the model, beside the results of +turn+, when one more like
      # it will end the run. Nothing changes.
      def warning(turn)
        repetition = @repetition
        repeats = limits.repeats
        return unless repetition && repeats && repeats > 2 && !turn.calls.empty?
        return cut_warning(repeats) if cut?(turn) && cut_count(turn) == repeats - 1

        streak = repetition.peek(Repetition.signature(turn.calls), fresh: turn.prompted)
        # Exactly this length, so it is said once.
        return unless streak.length == streak.period * (repeats - 1)

        "[tlruby: #{repeated(turn, streak)}. The run stops if it happens once more. " \
          "Try something else, or answer with what you have.]"
      end

      # The verdict on +turn+. Called once for every turn, in order.
      def decide(turn)
        streak = remember(turn)
        if turn.cancelled || turn.stop_reason == "aborted"
          Verdict.new(:cancelled, "the run was cancelled")
        elsif turn.stop_reason == "error"
          Verdict.new(:blocked, turn.error_message || "the request failed")
        elsif turn.calls.empty? && !turn.queued
          finished(turn)
        else
          admit(spent: turn.spent, seconds: turn.seconds) || cut_off(turn) || circling(turn, streak) || going_on(turn)
        end
      end

      private

      def remember(turn)
        @cut = cut?(turn) ? cut_count(turn) : 0
        repetition = @repetition
        return unless repetition

        repetition.clear if turn.prompted || turn.calls.empty?
        repetition.observe(Repetition.signature(turn.calls)) unless turn.calls.empty?
      end

      def cut?(turn) = turn.stop_reason == "length" && !turn.calls.empty?

      # The cut turns in a row, +turn+ among them. A message starts them again.
      def cut_count(turn) = (turn.prompted ? 0 : @cut) + 1

      # Changed arguments are no progress when no call of them ever runs.
      def cut_off(turn)
        repeats = limits.repeats
        return unless repeats && @cut >= repeats

        Verdict.new(:blocked, "#{@cut} replies in a row were cut at the output limit, so their tool calls never " \
                              "ran. Ask to #{SMALLER}: #{turn.spent}")
      end

      def cut_warning(repeats)
        "[tlruby: #{repeats - 1} replies in a row were cut at the output limit. The run stops if it happens " \
          "once more. Now #{SMALLER}.]"
      end

      def finished(turn)
        return Verdict.new(:blocked, TRUNCATED) if turn.stop_reason == "length"

        Verdict.new(:done, "the model answered without asking for a tool")
      end

      def going_on(turn)
        Verdict.new(:continue, turn.calls.empty? ? "a queued message is waiting" : "the model asked for tools")
      end

      def circling(turn, streak)
        repeats = limits.repeats
        return unless streak && repeats && streak.cycles >= repeats

        Verdict.new(:limit, "#{repeated(turn, streak)}: #{turn.spent}")
      end

      def repeated(turn, streak)
        names = turn.calls.map(&:name).uniq.join(", ")
        if streak.period > 1
          "two sets of tool calls have alternated with the same results #{streak.cycles} times (#{names})"
        elsif turn.calls.size > 1
          "the same tool calls gave the same results #{streak.cycles} times in a row (#{names})"
        else
          "the same tool call gave the same result #{streak.cycles} times in a row (#{names})"
        end
      end
    end
  end
end
