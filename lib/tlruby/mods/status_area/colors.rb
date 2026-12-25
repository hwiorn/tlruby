# frozen_string_literal: true

module TLRuby
  module Mods
    class StatusArea
      # Which roles of the theme the rows take where one is not enough: a
      # plugin names them in its runs, as any role, and the theme on the screen
      # says what colour they are.
      module Colors
        # The blocks of the second row, from left to right; the last stands
        # for all beyond.
        BLOCKS = %i[ribbon_1 ribbon_2 ribbon_3 ribbon_4].freeze

        def self.block(place) = BLOCKS.fetch(place.clamp(0, BLOCKS.size - 1).to_i)

        # The shade of cell +at+ of a bar of +size+ cells.
        def self.shade(at, size) = :"ramp_#{at}_of_#{size - 1}"
      end
    end
  end
end
