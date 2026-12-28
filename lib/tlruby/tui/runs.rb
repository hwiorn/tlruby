# frozen_string_literal: true

require "ratatui"
require_relative "transcript"

module TLRuby
  module TUI
    # Runs of text with a style, which is what a plugin draws: a row is a list
    # of [text, style], the style a name of the screen's theme or a
    # Ratatui::Style.
    module Runs
      EMPTY = [] #: Array[bot]
      EMPTY.freeze

      def self.cells(row) = row.sum { |text, _| Ratatui::Span.raw(Cells.terminal_text(text)).width }

      # What is wrong with +rows+ for a place of +width+ by +room+, or nil.
      def self.problem(rows, width, room)
        return "answered #{rows.class}, not rows" unless rows.is_a?(Array)
        return "gave #{rows.size} rows, at most #{room}" if rows.size > room

        rows.each do |row|
          return "gave a row that is not a list of [text, style]" unless row?(row)
          return "gave a row of #{cells(row)} cells, at most #{width}" if cells(row) > width
        end
        nil
      end

      def self.row?(row)
        row.is_a?(Array) && row.all? do |run|
          run.is_a?(Array) && run.size == 2 && run.first.is_a?(String) &&
            (run.last.is_a?(Ratatui::Style) || STYLES.key?(run.last))
        end
      end

      # +row+ with nothing in its text that a terminal obeys, frozen.
      def self.clean(row)
        row.map do |text, style|
          run = [TUI.clean(text).tr("\n", " ").freeze, style] #: run
          run.freeze
        end.freeze
      end

      # +row+ without 24 bit colour, which the terminal does not have: what else
      # the style says stays.
      def self.plain(row)
        row.map do |text, style|
          shown = style
          if style.is_a?(Ratatui::Style) && (rgb?(style.fg) || rgb?(style.bg))
            kept = %i[bold dim italic underlined reversed].select { |modifier| style.has_modifier?(modifier) }
            shown = kept.reduce(Ratatui::Style.new) { |made, modifier| made.add_modifier(modifier) }
          end
          run = [text, shown] #: run
          run.freeze
        end.freeze
      end

      def self.rgb?(color) = color ? color.to_s.start_with?("#") : false

      # The row as ratatui draws it.
      def self.line(row)
        Ratatui::Line.new(row.map do |text, style|
          Ratatui::Span.styled(Cells.terminal_text(text), style.is_a?(Ratatui::Style) ? style : STYLES.fetch(style))
        end)
      end
    end
  end
end
