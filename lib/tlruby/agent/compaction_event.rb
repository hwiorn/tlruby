# frozen_string_literal: true

# The event names and fields are Pi's (packages/coding-agent/src/core/
# agent-session.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc.
# See NOTICE.

require_relative "events"

module TLRuby
  module Agent
    # compaction_start and compaction_end. +reason+ is "manual", "threshold" or
    # "overflow", and +summary+ what the request for it came to.
    class CompactionEvent < Event
      FAILURES = { "manual" => "Compaction failed", "threshold" => "Auto-compaction failed",
                   "overflow" => "Context overflow recovery failed" }.freeze

      # @dynamic reason, summary, will_retry
      attr_reader :reason, :summary, :will_retry

      def initialize(type:, reason:, summary: nil, will_retry: false)
        said = case summary&.status
               when :failed then "#{FAILURES.fetch(reason)}: #{summary&.error}"
               # A limit is no failure of the summary, and is not told as one.
               when :limited then "Summary stopped by #{met(summary)}: #{summary&.reply&.error_message}"
               end
        super(type: type, error_message: said)
        @reason = reason
        @summary = summary
        @will_retry = will_retry
      end

      # What the user is told of how a summary ended, nil of its start.
      def line
        summary = @summary or return

        case summary.status
        when :compacted
          how = " automatically" unless reason == "manual"
          again = ", asking again" if will_retry
          "Summarized the conversation#{how}: about #{summary.tokens_before} → #{summary.tokens_after} tokens#{again}"
        when :cancelled then "Summary cancelled: the conversation is as it was"
        when :limited then "Summary stopped by #{met(summary)}: the conversation is as it was"
        else error_message
        end
      end

      def failed? = summary&.status == :failed

      # As a line of JSON mode.
      def record
        return { type: type, source: "compaction", reason: reason } if type == "summarization_retry_attempt_start"

        head = { type: type, reason: reason } #: Hash[Symbol, untyped] # untyped: a line of JSON
        summary = @summary or return head

        entry = summary.entry
        made = entry && { summary: entry["summary"], firstKeptEntryId: entry["firstKeptEntryId"],
                          tokensBefore: entry["tokensBefore"], estimatedTokensAfter: summary.tokens_after,
                          usage: summary.usage.to_h, details: entry["details"] }
        head.merge({ result: made, errorMessage: error_message }.compact,
                   { aborted: summary.status == :cancelled, willRetry: will_retry })
      end

      private

      def met(summary) = summary&.limit&.kind == :billing ? "a billing error" : "a usage limit"
    end
  end
end
