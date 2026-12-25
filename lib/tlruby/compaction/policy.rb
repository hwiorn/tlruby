# frozen_string_literal: true

# Adapted from Pi's _checkCompaction (packages/coding-agent/src/core/
# agent-session.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc.
# See NOTICE.

require_relative "../llm/message"
require_relative "../llm/overflow"

module TLRuby
  module Compaction
    # Says after each reply whether to compact and what to do then:
    #
    #   :none    go on as before
    #   :compact compact, then go on if Compaction.work_left?
    #   :retry   omit the reply, compact, then ask again
    #   :give_up it ran out of room again: say so and stop
    class Policy
      def initialize(settings: Settings.new, window: nil)
        @settings = settings
        @window = window
        @retried = false
      end

      # +tokens+ is Compaction.context_tokens with the reply in it, +max_tokens+
      # the limit the reply was asked with.
      def check(reply, tokens:, max_tokens: nil)
        return :none unless @settings.enabled && reply.stop_reason != "aborted"

        if LLM::Overflow.context_overflow?(reply, context_window: @window) || out_of_room?(reply, max_tokens)
          # A finished reply is not asked for again.
          return :compact if reply.stop_reason == "stop"
          return :give_up if @retried

          @retried = true
          return :retry
        end
        reset unless reply.stop_reason == "error"
        Compaction.due?(tokens, window: @window, settings: @settings) ? :compact : :none
      end

      # For a new message from the user.
      def reset
        @retried = false
      end

      private

      # A reply cut short below the limit it was asked with.
      def out_of_room?(reply, max_tokens)
        reply.stop_reason == "length" && !max_tokens.nil? && reply.usage.output < max_tokens
      end
    end
  end
end
