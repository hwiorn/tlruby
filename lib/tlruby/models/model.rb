# frozen_string_literal: true

# One model, adapted from Pi (calculateCost, getSupportedThinkingLevels and
# clampThinkingLevel in packages/ai/src/models.ts, clampMaxTokensToContext in
# api/simple-options.ts and the effort mapping of api/anthropic-messages.ts and
# api/openai-responses.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil
# Inc. See NOTICE.

require_relative "../llm/effort"
require_relative "custom"

module TLRuby
  module Models
    class Model
      LEVELS = LLM::Effort::LEVELS
      # The levels a model has to name to have them.
      NAMED_ONLY = %w[xhigh max].freeze
      # Claude's efforts for the levels it has no effort of that name for.
      CLAUDE_EFFORTS = { "minimal" => "low", "xhigh" => "high", "max" => "high" }.freeze
      # Room left beside the input, which the server may count higher than
      # the program does.
      SAFETY_TOKENS = 4096
      SAFETY_RATIO = 0.15
      MIN_OUTPUT_WITH_RATIO = 32_768

      # +context_window+ is nil when it is not known, +base_url+ unless
      # models.json gives one, and +note+ unless the model is not listed.
      # @dynamic provider, id, name, api, base_url, context_window, max_tokens, input, compat, note
      attr_reader :provider, :id, :name, :api, :base_url, :context_window, :max_tokens, :input, :compat, :note

      def initialize(provider, definition, note: nil)
        @provider = provider
        @id = definition.fetch("id") #: String
        @name = definition.fetch("name") #: String
        @api = definition.fetch("api") #: String
        @base_url = definition["baseUrl"] #: String?
        @context_window = definition["contextWindow"] #: Integer?
        @max_tokens = definition.fetch("maxTokens") #: Integer
        @input = definition.fetch("input").freeze #: Array[String]
        @reasoning = definition.fetch("reasoning") #: bool
        @attachment = definition.key?("attachment") ? (definition["attachment"] == true) : nil #: bool?
        @tool_call = definition.key?("toolCall") ? (definition["toolCall"] == true) : nil #: bool?
        @efforts = definition.fetch("thinkingLevelMap", NONE) #: Hash[String, String?]
        @compat = definition.fetch("compat", NONE).freeze #: record
        @price = definition["cost"] #: record?
        @note = note
      end

      def reference = "#{provider}/#{id}"

      def images? = input.include?("image")

      def audio? = input.include?("audio")

      def pdf? = input.include?("pdf")

      def attachment?
        val = @attachment
        val.nil? ? images? : val
      end

      def tool_call?
        val = @tool_call
        val.nil? ? true : val
      end

      def reasoning? = @reasoning

      # Whether Claude is told an effort rather than given a token budget.
      def adaptive_thinking? = compat["forceAdaptiveThinking"] == true

      def can_stop_thinking? = !(@efforts.key?("off") && @efforts["off"].nil?)

      def thinking_levels
        return ["off"].freeze unless @reasoning

        LEVELS.select { |level| @efforts.key?(level) ? @efforts[level] : !NAMED_ONLY.include?(level) }.freeze
      end

      # +level+, or the nearest the model has, looking up before down.
      def clamp_thinking(level)
        levels = thinking_levels
        return level if levels.include?(level)

        at = LEVELS.index(level)
        near = at ? LEVELS.drop(at) + LEVELS.take(at).reverse : levels
        near.find { levels.include?(_1) } || "off"
      end

      # What the server is asked for at +level+, in the words of the model's
      # API; nil to ask for nothing. Claude is told to stop thinking by
      # another field, so "off" has no effort there.
      def effort(level)
        return unless @reasoning

        level = clamp_thinking(level) unless level == "off"
        return off_effort if level == "off"

        @efforts[level] || (api == "anthropic-messages" ? CLAUDE_EFFORTS.fetch(level, level) : level)
      end

      # The output limit to send: +asked+ or the model's, never more than the
      # model's, and with +input_tokens+ no more than the window leaves.
      def output_limit(asked = nil, input_tokens: nil)
        limit = asked && asked < max_tokens ? asked : max_tokens
        window = context_window
        return limit unless window && input_tokens

        margin = (input_tokens * SAFETY_RATIO).ceil
        margin = SAFETY_TOKENS if margin < SAFETY_TOKENS
        room = window - input_tokens - margin
        if room < MIN_OUTPUT_WITH_RATIO
          left = window - input_tokens - SAFETY_TOKENS
          room = left < MIN_OUTPUT_WITH_RATIO ? left : MIN_OUTPUT_WITH_RATIO
        end
        room.clamp(1, limit)
      end

      # What +usage+ cost in dollars, as a session records it; nil when the
      # price is not known.
      def cost_of(usage)
        price = @price or return
        rates = rates_for(price, usage.input + usage.cache_read + usage.cache_write)
        # An hour long cache write costs twice the input price.
        long = usage.cache_write_1h || 0
        input = rates.fetch("input") * usage.input / 1e6
        output = rates.fetch("output") * usage.output / 1e6
        cache_read = rates.fetch("cacheRead") * usage.cache_read / 1e6
        short = rates.fetch("cacheWrite") * (usage.cache_write - long)
        cache_write = (short + (rates.fetch("input") * 2 * long)) / 1e6
        { input:, output:, cacheRead: cache_read, cacheWrite: cache_write,
          total: input + output + cache_read + cache_write }
      end

      private

      def off_effort
        return if api == "anthropic-messages" || !can_stop_thinking?

        @efforts["off"] || "none"
      end

      # The prices of the highest tier the request is above, or the base ones.
      def rates_for(price, sent)
        tiers = price.fetch("tiers") { [] } #: Array[record]
        above = tiers.select { sent > _1.fetch("inputTokensAbove") }
        above.max_by { _1.fetch("inputTokensAbove") } || price
      end
    end
  end
end
