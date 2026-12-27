# frozen_string_literal: true

module TLRuby
  module Mods
    # Watches prompt cache read tokens across turns and raises a non-blocking
    # Cache Cold alert when a previously warm cache drops sharply or hits zero.
    class CacheWatch
      NAME = "cache-watch"
      DEFAULT_DROP_RATIO = 0.5
      MIN_WARM_TOKENS = 200

      # @dynamic cold_count, last_alert, last_cache_read
      attr_reader :cold_count, :last_alert, :last_cache_read

      def initialize(enabled: true, drop_ratio: DEFAULT_DROP_RATIO, min_warm: MIN_WARM_TOKENS, on_cold: nil)
        @enabled = enabled
        @drop_ratio = drop_ratio
        @min_warm = min_warm
        @on_cold = on_cold
        @last_cache_read = nil #: Integer?
        @last_model = nil #: String?
        @last_alert = nil #: String?
        @cold_count = 0
      end

      def name = NAME

      def enabled? = @enabled

      def reset!
        @last_cache_read = nil
        @last_alert = nil
      end

      def apply(context)
        return unless @enabled

        context.service("cache_watch", self)
        context.hook("after_provider_response") { |payload| observe_response(payload) }
        context.hook("compaction") { |_payload| reset! }
        context.on_dispose { reset! }
      end

      def observe_response(payload)
        return nil unless payload.is_a?(Hash)

        model = payload[:model] || payload["model"]
        if model && @last_model && model != @last_model
          @last_model = model.to_s
          reset!
        elsif model
          @last_model = model.to_s
        end

        read_tokens = extract_cache_read(payload)
        return nil if read_tokens.nil?

        prev = @last_cache_read
        @last_cache_read = read_tokens
        return nil if prev.nil? || prev < @min_warm

        threshold = (prev * @drop_ratio).to_i
        if read_tokens.zero? || read_tokens < threshold
          reason = extract_reason(payload, read_tokens)
          alert = "Cache cold: cache_read dropped #{prev} -> #{read_tokens} (#{reason})"
          @last_alert = alert
          @cold_count += 1
          @on_cold&.call(alert)
          return alert
        end

        @last_alert = nil
        nil
      end

      private

      def extract_cache_read(payload)
        usage = payload[:usage] || payload["usage"]
        if usage.respond_to?(:cache_read)
          val = usage.cache_read
          return val.is_a?(Integer) ? val : nil
        elsif usage.is_a?(Hash)
          val = usage[:cache_read] || usage["cache_read"] || usage[:cacheRead] || usage["cacheRead"]
          return val.is_a?(Integer) ? val : nil
        end

        direct = payload[:cache_read] || payload["cache_read"]
        direct.is_a?(Integer) ? direct : nil
      end

      def extract_reason(payload, read_tokens)
        given = payload[:prefix_reason] || payload["prefix_reason"] || payload[:reason] || payload["reason"]
        return given.to_s unless given.nil? || given.to_s.empty?

        read_tokens.zero? ? "cache expired or prefix invalidated" : "partial prefix drift"
      end
    end
  end
end
