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
        split = cut.turn_start
        history_items = items[from...(split || cut.first)].to_a.reject { |item| Session::Entry.doom_loop?(item.entry) }
        empty_items = [] #: Array[Item]
        prefix_items = split ? items[split...cut.first].to_a.reject { |item| Session::Entry.doom_loop?(item.entry) } : empty_items
        kept_items = items.drop(cut.first).reject { |item| Session::Entry.doom_loop?(item.entry) }
        history = history_items.flat_map(&:messages)
        prefix = prefix_items.flat_map(&:messages) #: Array[LLM::message]
        return nil if history.empty? && prefix.empty?

        first_kept = kept_items.first || items.fetch(cut.first)
        read, modified = Files.of(items[from...cut.first].to_a, previous&.entry)
        new(first_kept_id: first_kept.entry["id"], history: history, turn_prefix: prefix,
            kept: kept_items.flat_map(&:messages), previous_summary: previous&.entry&.fetch("summary", nil),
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
