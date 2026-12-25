# frozen_string_literal: true

require "time"

module TLRuby
  module LLM
    # One limit of an account: the share of it used, from 0 to 1, and when it
    # starts over. Limits of the same +name+ are of one kind, and whoever shows
    # them shows the fullest of each.
    Window = Data.define(:name, :used, :resets_at)

    class Window
      # @dynamic initialize, name, used, resets_at, self.members
      # What the headers of an Anthropic reply count.
      COUNTED = %w[requests tokens input-tokens output-tokens].freeze
      # A reset further off than this is no reset.
      MAX_AHEAD = 35 * 86_400
      NUMBER = /\A\d{1,15}\z/
      STAMP = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,9})?(Z|[+-]\d\d:\d\d)\z/

      # The windows the +headers+ of a reply tell of. One that is incomplete or
      # makes no sense is left out.
      def self.of_headers(headers, now:)
        COUNTED.filter_map do |counted|
          limit, remaining, reset = %w[limit remaining reset].map do |part|
            headers["anthropic-ratelimit-#{counted}-#{part}"]
          end
          read(limit, remaining, reset, now)
        end
      end

      def self.read(limit, remaining, reset, now)
        most = number(limit)
        left = number(remaining)
        at = stamp(reset)
        return unless most && left && at && most.positive? && left <= most && at > now && at - now <= MAX_AHEAD

        new(name: "rate", used: (most - left).fdiv(most), resets_at: at)
      end

      def self.number(value)
        Integer(value, 10) if value.is_a?(String) && value.valid_encoding? && value.match?(NUMBER)
      end

      def self.stamp(value)
        return unless value.is_a?(String) && value.valid_encoding? && value.bytesize <= 40 && value.match?(STAMP)

        Time.iso8601(value)
      rescue ArgumentError
        # A date or an hour there is none of.
        nil
      end

      private_class_method :read, :number, :stamp
    end
  end
end
