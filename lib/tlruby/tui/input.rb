# frozen_string_literal: true

# The keys are Pi's defaults (packages/tui/src/keybindings.ts and
# packages/coding-agent/src/core/keybindings.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "transcript"

module TLRuby
  module TUI
    # The line the user is writing: a simple editor. The full one (task 12)
    # takes its place and that of the key table.
    class Input
      NONE = Array.new.freeze #: Array[Symbol]
      SHIFT = %i[shift].freeze
      CTRL = %i[ctrl].freeze
      # What a key does, by its name and modifiers. A character that is not
      # here is typed.
      KEYS = {
        [:enter, NONE] => :submit,
        [:enter, SHIFT] => :newline,
        ["j", CTRL] => :newline,
        [:backspace, NONE] => :delete_left,
        [:backspace, SHIFT] => :delete_left,
        [:delete, NONE] => :delete_right,
        [:delete, SHIFT] => :delete_right,
        [:left, NONE] => :left,
        ["b", CTRL] => :left,
        [:right, NONE] => :right,
        ["f", CTRL] => :right,
        [:esc, NONE] => :interrupt,
        ["c", CTRL] => :clear,
        ["d", CTRL] => :exit,
        ["g", CTRL] => :external_editor,
        ["z", CTRL] => :suspend
      }.freeze

      def initialize
        @before = +""
        @after = +""
      end

      def text = @before + @after

      def empty? = @before.empty? && @after.empty?

      def insert(added)
        @before << added
      end

      def newline = insert("\n")

      def delete_left
        last = @before.grapheme_clusters.last
        @before = @before[0, @before.length - last.length].to_s if last
      end

      def delete_right
        first = @after.grapheme_clusters.first
        @after = @after[first.length..].to_s if first
      end

      def left
        last = @before.grapheme_clusters.last
        return unless last

        delete_left
        @after = last + @after
      end

      def right
        first = @after.grapheme_clusters.first
        return unless first

        delete_right
        @before << first
      end

      # Puts +text+ in place of everything, with the cursor at its end.
      def replace(text)
        @before = +text
        @after = +""
      end

      def clear = replace("")

      # The rows of the input box +width+ cells across, and the column and row
      # of the cursor among them. A column is left free for the cursor.
      def rows(width)
        lines = text.split("\n", -1)
        lines = [""] if lines.empty?
        written = @before.split("\n", -1)
        current = Cells.at_least(written.size - 1, 0)
        offset = written.last.to_s.grapheme_clusters.size
        rows = [] #: Array[String]
        cursor = [0, 0] #: [Integer, Integer]
        lines.each_with_index do |line, number|
          clusters = line.grapheme_clusters
          ranges = Cells.rows(clusters, Cells.at_least(width - 1, 1))
          ranges.each_with_index do |range, row|
            if number == current && offset >= range.begin && (offset < range.end || row == ranges.size - 1)
              cursor = [Cells.sum(clusters[range.begin...offset].to_a), rows.size]
            end
            rows << clusters[range].to_a.join
          end
        end
        [rows, cursor]
      end
    end
  end
end
