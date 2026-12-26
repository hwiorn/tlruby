# frozen_string_literal: true

# Earlier input as Pi keeps it (packages/tui/src/components/editor.ts and the
# interactive mode of packages/coding-agent at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../skill_call"

module TLRuby
  module TUI
    # What the user sent before, newest first and no entry twice.
    class History
      LIMIT = 100

      # Without the space around it, as JavaScript trims it.
      def self.trim(text) = text.sub(/\A[[:space:]]+/, "").sub(/(?<![[:space:]])[[:space:]]+\z/, "")

      # +taken+ says whether "/name" is not the skill's of that name.
      def initialize(taken = CommandNames::CORE)
        @taken = taken
        @entries = [] #: Array[String]
      end

      def add(text)
        entry = History.trim(text)
        return if entry.empty?

        @entries.delete(entry)
        @entries.unshift(entry)
        @entries.pop if @entries.size > LIMIT
      end

      # Forgets everything, for another conversation.
      def clear = @entries.clear

      def size = @entries.size

      def [](place) = @entries[place]

      # Every entry, the latest first.
      def entries = @entries.dup

      # Takes up what the user said on the branch of a session, as Pi does when
      # it shows one: only the user's messages, from where the last compaction
      # kept them. A called skill is taken up as the line that was typed.
      def load(branch)
        at = branch.rindex { |entry| entry["type"] == "compaction" }
        if at
          first = branch.fetch(at)["firstKeptEntryId"]
          branch = branch.take(at).drop_while { |entry| entry["id"] != first } + branch.drop(at + 1)
        end
        branch.each do |entry|
          text = said(entry["message"]) if entry["type"] == "message"
          add(SkillCall.read(text)&.typed(@taken) || text) if text
        end
      end

      private

      def said(message)
        return unless message.is_a?(Hash) && message["role"] == "user"

        content = message["content"]
        return content if content.is_a?(String)
        return unless content.is_a?(Array)

        content.filter_map do |block|
          text = block["text"] if block.is_a?(Hash) && block["type"] == "text"
          text if text.is_a?(String)
        end.join
      end
    end
  end
end
