# frozen_string_literal: true

require "ratatui"
require_relative "compat"

module TLRuby
  module TUI
    # Thin spinner wrapper that uses `ratatui-spinner` (`Ratatui::Spinner`) when
    # installed (ratatui-rb 0.6.0+), falling back to identical local frame glyphs
    # and `set_cell` rendering when unavailable.
    class Spinner
      FRAMES = {
        dots: %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏].freeze,
        line: %w[| / - \\].freeze,
        bounce: %w[⠁ ⠂ ⠄ ⠂].freeze
      }.freeze

      # @dynamic name, style
      attr_reader :name, :style

      def initialize(name: :dots, style: nil, tick: 0)
        @name = FRAMES.key?(name) ? name : :dots
        @style = style
        @tick = tick
        @native = if Compat.available_extensions[:spinner]
                    Object.const_get("Ratatui::Spinner").new(name: @name, style: style, tick: tick)
                  end
      end

      def tick
        @native ? @native.tick : @tick
      end

      def symbol
        return @native.symbol if @native

        seq = FRAMES.fetch(@name)
        seq.fetch(@tick % seq.length)
      end

      def tick!
        if @native
          @native.tick!
        else
          @tick += 1
        end
        self
      end

      def render(target, area)
        if @native
          @native.render(target, area)
          return true
        end
        return true if area.width <= 0 || area.height <= 0
        return false unless target&.respond_to?(:set_cell)

        cell = Ratatui::Cell.new(symbol)
        style = @style
        cell = cell.set_style(style) if style
        target.set_cell(area.x, area.y, cell)
        true
      end
    end
  end
end
