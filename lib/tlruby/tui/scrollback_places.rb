# frozen_string_literal: true

require_relative "scrollback"

module TLRuby
  module TUI
    # What the pointer needs to know about the lines on the screen.
    class Scrollback
      # A drawn row with the block its line is in and the place of the line in
      # that block, which stay the same while blocks before it grow.
      Place = Data.define(:block, :offset, :shown)

      def places(shown)
        shown.map do |row|
          block, offset = locate(row.line)
          Place.new(block: block, offset: offset, shown: row)
        end
      end

      def lines_of(block) = lines_in(block)

      # The line +offset+ lines into +block+, held inside the block, or nil for a
      # block with no lines.
      def line_of(block, offset)
        lines = lines_in(block)
        first_line(block) + offset.clamp(0, lines - 1) if lines.positive?
      end

      # The offset of the first line of +block+ after its blank line.
      def head(block)
        first = line_of(block, 0) or return
        return 0 unless line(first).kind == :blank

        1 if lines_in(block) > 1
      end

      # Whether +block+ is still being written.
      def open?(block)
        index = block - sealed_blocks
        !index.negative? && @pending[index]&.open == true
      end

      # Holds the view with the row of +place+ at the top, even at the end.
      def pin(place)
        shown = place.shown
        @anchor = Anchor.new(block: place.block, line: place.offset, at: shown.at, row: shown.row, width: @width)
      end

      # Whether there are rows under that of +place+.
      def more_below?(place)
        index = line_of(place.block, place.offset) or return false
        index < size - 1 || place.shown.row < laid(index).size - 1
      end
    end
  end
end
