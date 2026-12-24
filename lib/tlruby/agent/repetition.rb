# frozen_string_literal: true

module TLRuby
  module Agent
    # Notices a run that goes round in circles: the same tool calls giving the
    # same results turn after turn, or two such turns taking turns. Pi has no
    # such guard.
    class Repetition
      MAX_PERIOD = 2

      # How the latest turns repeat: every +period+ turns, for +length+ turns.
      class Streak
        # @dynamic period, length
        attr_reader :period, :length

        def initialize(period, length)
          @period = period
          @length = length
        end

        def cycles = length / period
      end

      # What a turn asked and was told. Calls run side by side, so their order
      # does not count.
      def self.signature(calls) = calls.map { |call| [call.name, call.arguments, call.error, call.output] }.tally

      def initialize(repeats)
        @repeats = repeats
        @turns = [] #: Array[turn_signature]
      end

      # Takes in the turn +signature+ and says how it repeats.
      def observe(signature)
        @turns << signature
        @turns.shift while @turns.size > @repeats * MAX_PERIOD
        streak(@turns)
      end

      # What #observe would say, changing nothing. +fresh+ is for a turn that
      # starts the count again.
      def peek(signature, fresh:) = streak(fresh ? [signature] : [*@turns, signature])

      def clear = @turns.clear

      private

      def streak(turns)
        found = (1..MAX_PERIOD).filter_map do |period|
          next if turns.size < period

          matches = (period...turns.size).reverse_each.take_while { |i| turns[i] == turns[i - period] }.size
          Streak.new(period, matches + period)
        end
        # The first of equals, so the shorter period wins a tie.
        found.max_by(&:cycles) || Streak.new(1, 0)
      end
    end
  end
end
