# frozen_string_literal: true

# Adapted from Pi's prepareCompaction (packages/coding-agent/src/core/
# compaction/compaction.ts at 9d2e941), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.

require_relative "../llm/message"
require_relative "../session/entry"
require_relative "cut"
require_relative "files"
require_relative "projection"
require_relative "tokens"

module TLRuby
  module Compaction
    # What a compaction would summarize and keep. +history+ are the messages of
    # whole turns, +turn_prefix+ the start of a turn whose end is +kept+, and
    # +context+ all that the model is told now.
    class Plan < Data.define(:first_kept_id, :history, :turn_prefix, :kept, :previous_summary, :read_files,
                             :modified_files, :latest_request, :context, :overhead, :tokens_before, :window, :settings)
      # @dynamic initialize, first_kept_id, history, turn_prefix, kept, previous_summary, read_files, modified_files
      # @dynamic latest_request, context, overhead, tokens_before, window, settings

      # Whether the cut falls inside a turn.
      def split? = !turn_prefix.empty?

      def self.of(branch, window:, settings:, overhead:)
        return nil if branch.empty? || branch.fetch(-1)["type"] == "compaction"

        items = Projection.of(branch)
        previous = items.find { |item| item.compaction? && !item.messages.empty? }
        build(branch, items, previous, window: window, settings: settings, overhead: overhead)
      end

      def self.build(branch, items, previous, window:, settings:, overhead:)
        from = previous ? items.index(previous).to_i + 1 : 0
        return nil if from >= items.size

        cut = Cut.find(items, from, settings.keep_recent(window))
        history = items[from...(cut.turn_start || cut.first)].to_a.flat_map(&:messages)
        split = cut.turn_start
        prefix = split ? items[split...cut.first].to_a.flat_map(&:messages) : [] #: Array[LLM::message]
        return nil if history.empty? && prefix.empty?

        read, modified = Files.of(items[from...cut.first].to_a, previous&.entry)
        new(first_kept_id: items.fetch(cut.first).entry["id"], history: history, turn_prefix: prefix,
            kept: items.drop(cut.first).flat_map(&:messages), previous_summary: previous&.entry&.fetch("summary", nil),
            read_files: read, modified_files: modified, latest_request: latest_request(items),
            context: Session::Entry.answered(Session::Entry.context(branch).first, branch), overhead: overhead,
            tokens_before: Tokens.context(items, branch, overhead), window: window, settings: settings)
      end

      # The text of the last message the user wrote that is still in the context.
      def self.latest_request(items)
        item = items.reverse_each.find do |one|
          one.entry["type"] == "message" && one.entry.dig("message", "role") == "user" && !one.messages.empty?
        end
        content = item&.messages&.first&.content
        return content if content.is_a?(String)

        content&.filter_map { |block| block.text if block.is_a?(LLM::Text) }&.join("\n")
      end

      private_class_method :build, :latest_request
    end
  end
end
