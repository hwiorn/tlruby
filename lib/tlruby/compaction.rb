# frozen_string_literal: true

# Adapted from Pi's compaction (packages/coding-agent/src/core/compaction/ and
# the checks around it in agent-session.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "agent/cancel"
require_relative "llm/message"
require_relative "llm/retry"
require_relative "compaction/cut"
require_relative "compaction/files"
require_relative "compaction/plan"
require_relative "compaction/policy"
require_relative "compaction/projection"
require_relative "compaction/prompts"
require_relative "compaction/run"
require_relative "compaction/tokens"

module TLRuby
  # Summarizes the older part of a conversation so that the rest fits the
  # model's context window. .plan says what to summarize and .run asks the
  # model and gives the entry to append; neither writes anything.
  module Compaction
    # Pi's reserveTokens and keepRecentTokens, for a window nothing is known of.
    RESERVE = 16_384
    KEEP_RECENT = 20_000

    # Pi's compaction settings. Unlike Pi, a value that is not set follows the
    # size of the window, and no value takes more than its part of the window.
    class Settings
      # Why the "compaction" setting +found+ cannot be used, or nil.
      def self.problem(found)
        return if found.nil?
        return "compaction must be an object" unless found.is_a?(Hash)
        return "compaction.enabled must be true or false" unless [nil, true, false].include?(found["enabled"])

        key = %w[reserveTokens keepRecentTokens].find do |name|
          value = found[name]
          value && !(value.is_a?(Integer) && value.positive?)
        end
        "compaction.#{key} must be a positive whole number" if key
      end

      # What the settings say, a later one of +layers+ over an earlier one.
      def self.read(*layers)
        found = {} #: Hash[String, untyped] # untyped: parsed JSON
        layers.each { |layer| found.merge!(layer) if layer }
        new(enabled: found["enabled"] != false, reserve_tokens: found["reserveTokens"],
            keep_recent_tokens: found["keepRecentTokens"])
      end

      # @dynamic enabled, reserve_tokens, keep_recent_tokens
      attr_reader :enabled, :reserve_tokens, :keep_recent_tokens

      def initialize(enabled: true, reserve_tokens: nil, keep_recent_tokens: nil)
        @enabled = enabled
        @reserve_tokens = reserve_tokens
        @keep_recent_tokens = keep_recent_tokens
      end

      # The room below which a context is compacted: an eighth of the window,
      # never more than half of it.
      def reserve(window)
        return reserve_tokens || RESERVE unless window&.positive?

        [reserve_tokens || (window / 8), window / 2].min.to_i
      end

      # What stays as it is: never more than a quarter of the window.
      def keep_recent(window)
        wanted = keep_recent_tokens || KEEP_RECENT
        window&.positive? ? [wanted, window / 4].min.to_i : wanted
      end
    end

    # Whether a context of +tokens+ is to be compacted before the next request.
    # An unknown +window+ is only compacted on overflow or by hand.
    def self.due?(tokens, window:, settings: Settings.new)
      return false unless settings.enabled && window&.positive?

      tokens > window - settings.reserve(window)
    end

    # The size of the context of +branch+ with the +incoming+ messages.
    def self.context_tokens(branch, system_prompt: nil, tools: [], incoming: [])
      overhead = Tokens.overhead(system_prompt, tools)
      Tokens.context(Projection.of(branch), branch, overhead) + Tokens.sum(incoming)
    end

    # What to summarize of +branch+, the entries from the first to the current
    # one, or nil when there is nothing to.
    def self.plan(branch, window: nil, settings: Settings.new, system_prompt: nil, tools: [])
      Plan.of(branch, window: window, settings: settings, overhead: Tokens.overhead(system_prompt, tools))
    end

    # Asks +provider+ for the summary of +plan+. With +prefix+, the running
    # request, its start is repeated so that the provider's cache is read;
    # without it, or when that does not fit, the conversation is sent as text.
    # +queued+ are the messages still waiting to be sent, +open+ lists the open
    # to-do items and +spec+ is what the catalog says of the model. +on_retry+
    # is told the number, the wait and the error before a request is made again,
    # and the number alone when it starts. Cancelled by +signal+.
    def self.run(plan, provider:, model:, signal: Agent::Cancel.new, instructions: nil, prefix: nil, thinking: nil,
                 queued: [], retries: LLM::Retry.new, max_tokens: 64_000, spec: nil, open: "", on_retry: nil,
                 prompt_cache_key: nil)
      Run.new(plan, provider: provider, model: model, signal: signal, instructions: instructions, prefix: prefix,
                    thinking: thinking, queued: queued, retries: retries, max_tokens: max_tokens, spec: spec,
                    open: open, on_retry: on_retry, prompt_cache_key: prompt_cache_key).call
    end

    # Whether, after compacting, something is still to be answered: a message
    # that waits, or a user message or tool result without a reply.
    def self.work_left?(branch, queued: [])
      return true unless queued.empty?

      edits = Projection.edits(branch)
      last = branch.reverse_each.find do |entry|
        next false unless answerable?(entry)

        edit = edits[entry["id"]]
        !edit || !edit["replacement"].nil?
      end
      !last.nil? && last["message"]["role"] != "assistant"
    end

    # A command the user ran is told to the model but asks it for nothing.
    def self.answerable?(entry)
      entry["type"] == "message" && %w[user toolResult assistant].include?(entry.dig("message", "role"))
    end

    private_class_method :answerable?
  end
end
