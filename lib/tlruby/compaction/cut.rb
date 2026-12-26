# frozen_string_literal: true

# Adapted from Pi's findProjectedCutPoint (packages/coding-agent/src/core/
# compaction/compaction.ts at 9d2e941), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.

require_relative "../llm/message"
require_relative "../note"
require_relative "projection"
require_relative "tokens"

module TLRuby
  module Compaction
    # Chooses the first entry to keep: about +keep+ tokens from the end, never
    # a tool result, and never between a call and its result.
    module Cut
      # +first+ is the index of the first item kept, +turn_start+ that of the
      # user message of its turn when the cut falls inside one.
      Found = Data.define(:first, :turn_start)

      def self.find(items, from, keep)
        points = points(items, from)
        return Found.new(first: from, turn_start: nil) if points.empty?

        total = 0
        cut = points.fetch(0)
        (items.size - 1).downto(from) do |index|
          tokens = Tokens.sum(items.fetch(index).messages)
          next if tokens.zero?

          total += tokens
          next if total < keep

          cut = points.bsearch { |point| point >= index } || points.fetch(-1)
          # A failed attempt and what omitted it are not part of the context:
          # the cut moves past what they answered.
          cut += 1 if omitted_attempt_after?(items, cut)
          break
        end
        # Entries that say nothing, such as a model change, stay with what follows.
        cut -= 1 while cut > from && items.fetch(cut - 1).messages.empty? && !items.fetch(cut - 1).compaction?
        placed(items, from, cut)
      end

      # The program's notes start no turn. Those just before a user's message,
      # such as the facts of the session, belong to its turn.
      def self.placed(items, from, cut)
        cut += 1 while noted?(items.fetch(cut)) && cut + 1 < items.size && starts_turn?(items.fetch(cut + 1))
        start = cut.downto(from).find { |index| starts_turn?(items.fetch(index)) }
        return Found.new(first: with_notes(items, from, cut), turn_start: nil) if start == cut

        Found.new(first: cut, turn_start: start && with_notes(items, from, start))
      end

      def self.with_notes(items, from, at)
        at -= 1 while at > from && noted?(items.fetch(at - 1))
        at
      end

      def self.points(items, from)
        blocked = between_call_and_result(items)
        (from...items.size).select do |index|
          item = items.fetch(index)
          !blocked[index] && !item.compaction? && item.messages.any? { |one| !one.is_a?(LLM::ToolResultMessage) }
        end
      end

      # The items after a call, up to the one with its result.
      def self.between_call_and_result(items)
        called = {} #: Hash[String, Integer]
        blocked = {} #: Hash[Integer, bool]
        items.each_with_index do |item, index|
          item.messages.each do |message|
            case message
            when LLM::AssistantMessage
              message.content.each { |block| called[block.id] = index if block.is_a?(LLM::ToolCall) }
            when LLM::ToolResultMessage
              asked = called[message.tool_call_id]
              ((asked + 1)..index).each { |one| blocked[one] = true } if asked
            end
          end
        end
        blocked
      end

      # Whether all that follows +cut+ was omitted, a reply among it, and no
      # edit replaced anything that is still there.
      def self.omitted_attempt_after?(items, cut)
        suffix = items.drop(cut + 1)
        gone = suffix.select { |item| omitted?(item) }
        return false unless gone.any? { |item| item.entry.dig("message", "role") == "assistant" }

        suffix.all? do |item|
          if item.entry["type"] == "context_edit"
            item.entry["replacement"].nil? || gone.any? { |one| one.entry["id"] == item.entry["targetId"] }
          else
            !item.compaction? && (omitted?(item) || !Projection.visible?(item.entry))
          end
        end
      end

      def self.omitted?(item) = item.messages.empty? && Projection.visible?(item.entry)

      def self.starts_turn?(item) = !item.compaction? && item.messages.any?(LLM::UserMessage) && !noted?(item)

      def self.noted?(item)
        item.messages.any? do |message|
          message.is_a?(LLM::UserMessage) && message.content.to_s.start_with?("<#{Note::TAG}>\n")
        end
      end

      private_class_method :points, :between_call_and_result, :omitted_attempt_after?, :omitted?, :starts_turn?,
                           :noted?, :placed, :with_notes
    end
  end
end
