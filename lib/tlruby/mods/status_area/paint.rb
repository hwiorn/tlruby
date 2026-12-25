# frozen_string_literal: true

module TLRuby
  module Mods
    class StatusArea
      # How the rows are drawn on this terminal: whether it shows enough colours
      # for blocks, and whether words stand for the marks.
      class Paint
        def initialize(coloured:, words:)
          @coloured = coloured
          @words = words
        end

        def coloured? = @coloured

        def words? = @words
      end
    end
  end
end
