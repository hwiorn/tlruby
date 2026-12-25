# frozen_string_literal: true

# Earlier input as Pi keeps it (packages/tui/src/components/editor.ts and the
# interactive mode of packages/coding-agent at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE. The search of it is tlruby's.

module TLRuby
  module TUI
    # What the user sent before, newest first and no entry twice.
    class History
      LIMIT = 100

      # A search of the history, as it is being typed.
      class Search
        # @dynamic query
        attr_reader :query

        def initialize(history)
          @history = history
          @query = +""
          # How many matches back the search has gone.
          @place = 0
        end

        def type(text)
          @query += text
          @place = 0
        end

        def erase
          @query = @query.grapheme_clusters[0...-1].to_a.join
          @place = 0
        end

        def older
          @place += 1 if @place + 1 < @history.matching(@query).size
        end

        def found = @history.matching(@query)[@place]
      end

      # Without the space around it, as JavaScript trims it.
      def self.trim(text) = text.sub(/\A[[:space:]]+/, "").sub(/(?<![[:space:]])[[:space:]]+\z/, "")

      def initialize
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

      # The entries that hold +query+, in any case of its letters.
      def matching(query)
        wanted = query.downcase
        @entries.select { |entry| entry.downcase.include?(wanted) }
      end

      # Takes up what the user said on the branch of a session, as Pi does when
      # it shows one: only the user's messages, from where the last compaction
      # kept them.
      def load(branch)
        at = branch.rindex { |entry| entry["type"] == "compaction" }
        if at
          first = branch.fetch(at)["firstKeptEntryId"]
          branch = branch.take(at).drop_while { |entry| entry["id"] != first } + branch.drop(at + 1)
        end
        branch.each do |entry|
          text = said(entry["message"]) if entry["type"] == "message"
          add(text) if text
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
