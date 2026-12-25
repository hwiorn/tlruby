# frozen_string_literal: true

require "ratatui"

module TLRuby
  module Mods
    class StatusArea
      # How the rows are drawn on this terminal: the colours, how many of them
      # it shows, and whether words stand for the marks.
      class Paint
        # @dynamic colors
        # The levels of red, green and blue in the cube of the 256 colours.
        LEVELS = [0, 95, 135, 175, 215, 255].freeze

        # How many colours the terminal shows: :truecolor, :indexed for 256 of
        # them, else :basic. Motion decides about 24 bit colour.
        def self.depth(motion, env)
          return :truecolor if motion.truecolor?

          env["NO_COLOR"].to_s.empty? && env["TERM"].to_s.b.include?("256color") ? :indexed : :basic
        end

        # The number among the 256 colours that is nearest to +rgb+. The first
        # sixteen are left out: each terminal has its own.
        def self.nearest(rgb)
          cube = rgb.map do |part|
            LEVELS.each_index.min_by { (LEVELS.fetch(it) - part).abs }.to_i
          end
          # The grey ramp goes from 8 in steps of 10, against the mean of three.
          total = rgb.sum #: Integer
          step = (total - 9).div(30).clamp(0, 23).to_i
          grey = Array.new(3, 8 + (10 * step)) #: Colors::rgb
          near = cube.map { LEVELS.fetch(it) } #: Colors::rgb
          return 232 + step if distance(rgb, grey) < distance(rgb, near)

          16 + (36 * cube.fetch(0)) + (6 * cube.fetch(1)) + cube.fetch(2)
        end

        def self.distance(one, two) = one.zip(two).sum { |a, b| (a - b.to_i)**2 }

        private_class_method :distance

        attr_reader :colors

        def initialize(colors:, depth:, words:)
          @colors = colors
          @depth = depth
          @words = words
        end

        def coloured? = @depth != :basic

        def words? = @words

        # The style of +front+ on +back+, each a colour of the set or nil.
        def style(front, back = nil, bold: false)
          made = Ratatui::Style.new
          made = made.add_modifier(:bold) if bold
          return made unless coloured?

          made = made.fg(color(front)) if front
          made = made.bg(color(back)) if back
          made
        end

        # The colour of the cell +at+ of a bar of +size+ cells.
        def shade(at, size)
          shades = colors.bar
          place = at.fdiv(size - 1) * (shades.size - 1)
          low = place.floor.clamp(0, shades.size - 2).to_i
          part = place - low
          shades.fetch(low).zip(shades.fetch(low + 1)).map { |from, to| (from + ((to.to_i - from) * part)).round }
        end

        private

        def color(rgb)
          return Ratatui::Color.indexed(Paint.nearest(rgb)) if @depth == :indexed

          Ratatui::Color.rgb(rgb.fetch(0), rgb.fetch(1), rgb.fetch(2))
        end
      end
    end
  end
end
