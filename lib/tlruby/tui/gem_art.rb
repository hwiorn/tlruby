# frozen_string_literal: true

module TLRuby
  module TUI
    # A gem as data, apart from what draws it: +grid+ says how bright each half
    # cell is (rows of 0.0 to 1.0, nil where there is no stone), +palette+ the
    # colours from dark to light as [level, [red, green, blue]], and
    # +highlight+ the colour of the full light, at level 1.0. It is checked
    # once, when it is made, and frozen.
    class GemArt
      # The largest grid: 32 cells across and 12 cell rows. A frame of a gem
      # this big is still drawn in under a millisecond.
      MAX_COLUMNS = 32
      MAX_ROWS = 24
      # How many steps of colour there are from level 0.0 to 1.0.
      SHADES = 64

      # @dynamic grid, palette, highlight, columns, rows
      attr_reader :grid, :palette, :highlight, :columns, :rows

      def initialize(grid:, palette:, highlight:)
        @grid = checked_grid(grid)
        # Kept as numbers: what asks the grid for its size may ask often.
        @columns = @grid.fetch(0).size
        @rows = @grid.size
        @palette = checked_palette(palette)
        @highlight = checked_color(highlight, "gem highlight")
        stops = [*@palette, [1.0, @highlight]] #: Array[[Float, Array[Integer]]]
        @shades = Array.new(SHADES) { |shade| mixed(stops, shade.fdiv(SHADES - 1)) }.freeze
        freeze
      end

      # The red, green and blue of +brightness+; more light than 1.0 is 1.0.
      def color(brightness) = @shades.fetch((brightness.clamp(0.0, 1.0) * (SHADES - 1)).round)

      # The colour of each of +values+, a row of half cells, nil where there is
      # no stone.
      def colors(values)
        values.map { |value| value && @shades.fetch((value.clamp(0.0, 1.0) * (SHADES - 1)).round) }
      end

      def ==(other) = other.is_a?(GemArt) && [grid, palette, highlight] == [other.grid, other.palette, other.highlight]

      def eql?(other) = self == other

      def hash = [grid, palette, highlight].hash

      private

      def checked_grid(grid)
        first = grid.first if grid.is_a?(Array)
        refuse("gem grid must be a list of rows with at least one value") unless first.is_a?(Array) && !first.empty?

        width = first.size
        grid.each.with_index(1) do |row, y|
          refuse("gem grid is not rectangular: row #{y} is not a list") unless row.is_a?(Array)
          refuse("gem grid is not rectangular: row #{y} is #{row.size} wide, row 1 is #{width}") if row.size != width
        end
        if width > MAX_COLUMNS || grid.size > MAX_ROWS
          refuse("gem grid is #{width} by #{grid.size}; the most is #{MAX_COLUMNS} columns by #{MAX_ROWS} rows")
        end
        grid.map.with_index(1) do |row, y|
          row.map.with_index(1) { |value, x| checked_level(value, x, y) }.freeze
        end.freeze
      end

      def checked_level(value, x, y)
        return if value.nil?
        return value.to_f if (value.is_a?(Float) || value.is_a?(Integer)) && value >= 0 && value <= 1

        refuse("gem grid value at row #{y}, column #{x} must be nil or a number from 0.0 to 1.0, " \
               "not #{value.inspect}")
      end

      def checked_palette(palette)
        unless palette.is_a?(Array) && palette.size >= 2 &&
               palette.all? { |pair| pair.is_a?(Array) && pair.size == 2 }
          refuse("gem palette must be a list of at least two [level, colour] pairs")
        end
        levels = palette.map(&:first)
        unless levels.all? { |level| level.is_a?(Float) || level.is_a?(Integer) } && levels.first == 0 &&
               levels.each_cons(2).all? { |one, two| one < two } && levels.last < 1
          refuse("gem palette levels must begin at 0.0 and rise to less than 1.0")
        end
        palette.map.with_index(1) do |(level, color), place|
          [level.to_f, checked_color(color, "gem palette colour #{place}")].freeze
        end.freeze
      end

      def checked_color(color, name)
        if color.is_a?(Array) && color.size == 3 &&
           color.all? { |part| part.is_a?(Integer) && part.between?(0, 255) }
          return color.dup.freeze
        end

        refuse("#{name} must be [red, green, blue], each a whole number from 0 to 255, not #{color.inspect}")
      end

      # The colour of +level+ between the two stops around it.
      def mixed(stops, level)
        upper = stops.index { |stop, _| stop >= level } || (stops.size - 1)
        upper = 1 if upper.zero?
        from, low = stops.fetch(upper - 1)
        to, high = stops.fetch(upper)
        share = (level - from) / (to - from)
        low.zip(high).map { |one, two| (one + ((two.to_i - one) * share)).round }.freeze
      end

      def refuse(message)
        raise ArgumentError, message
      end
    end
  end
end
