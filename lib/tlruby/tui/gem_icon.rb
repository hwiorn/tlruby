# frozen_string_literal: true

require "ratatui"
require_relative "theme"

module TLRuby
  module TUI
    # The rubies of the screen: the large one of the status row and the small
    # one of a tool line. Their grids, shades and timing are data, and drawing
    # takes them as an argument.
    module GemIcon
      # A stone of half blocks. +rows+ holds the light each facet takes, the
      # upper halves and then the lower ones, nil where there is none. A glint
      # begins at cell +first+ and goes +travel+ cells in +period+ seconds.
      Cut = Data.define(:rows, :shades, :plain, :plain_colors, :period, :travel, :first, :rest, :depth, :ripple,
                        :twist, :shine, :reach, :slope, :still_light)
      # A stone of one cell. It breathes from +dim+ to +bright+ in +period+
      # seconds and is +spark+ for the seconds of +sparkle+. +scatter+ turns
      # the time a call began into its place in that cycle.
      Stone = Data.define(:symbol, :spark, :period, :sparkle, :dim, :bright, :flare, :still, :colors,
                          :plain_colors, :scatter)

      # Five cells: the crown is five wide and the point three.
      RUBY = Cut.new(
        rows: [[0.72, 0.92, 0.66, 0.46, 0.30].freeze, [nil, 0.42, 0.60, 0.24, nil].freeze].freeze,
        shades: { working: Theme::WINE, done: Theme::GREEN, failed: Theme::ORANGE, waiting: Theme::STONE_GREY }.freeze,
        plain: "⬥",
        plain_colors: Theme::CUT_PLAIN,
        period: 1.6, travel: 11, first: -3, rest: 0.28, depth: 0.55, ripple: 0.07, twist: 0.9, shine: 0.6,
        reach: 0.8, slope: 0.6,
        # More light loses the brightest facet on a light background.
        still_light: 0.82
      )

      SMALL = Stone.new(
        symbol: "◆", spark: "✦", period: 2.4, sparkle: (1.2...1.38), **Theme::STONE.fetch(nil),
        colors: { done: Theme::SUCCESS.fetch(nil), failed: Theme::WARNING.fetch(nil) }.freeze,
        plain_colors: Theme::STONE_PLAIN,
        # The golden ratio of the microseconds, so that calls begun together
        # are still out of step.
        scatter: 618_033.9887
      )

      SPANS_STEPS = 48
      MAX_CACHED_SPANS = 256
      @spans_cache = {} #: Hash[[Integer, state, bool, Integer?], Array[Ratatui::Span]]

      def self.width(truecolor:, ruby: RUBY) = truecolor ? ruby.rows.fetch(0).size : 1

      # The icon of +state+ at +at+ seconds, still when +at+ is nil.
      def self.spans(state, at:, truecolor:, ruby: RUBY)
        step = (((at % ruby.period) / ruby.period * SPANS_STEPS).round % SPANS_STEPS) if at && state == :working
        key = [ruby.object_id, state, truecolor, step] #: [Integer, state, bool, Integer?]
        cached = @spans_cache[key]
        return cached if cached

        @spans_cache.clear if @spans_cache.size >= MAX_CACHED_SPANS
        quantized_at = step && (step * ruby.period / SPANS_STEPS)
        built = if truecolor
                  crown = ruby.rows.fetch(0)
                  point = ruby.rows.fetch(1)
                  Array.new(crown.size) do |x|
                    style = Ratatui::Style.new.fg(color(ruby, state, crown.fetch(x).to_f, x, 0, quantized_at))
                    under = point.fetch(x)
                    style = style.bg(color(ruby, state, under, x, 1, quantized_at)) if under
                    Ratatui::Span.styled("▀", style)
                  end
                else
                  [plain(ruby, state, quantized_at)]
                end
        @spans_cache[key] = built.freeze
      end

      # The small stone of a tool call that is +state+, +at+ seconds into its
      # own cycle or still when nil. +lift+ whitens it for a flash.
      def self.small(state, at:, truecolor:, lift: 0.0, stone: SMALL)
        unless truecolor
          style = Ratatui::Style.new.fg(stone.plain_colors.fetch(state))
          return Ratatui::Span.styled(stone.symbol, style)
        end

        phase = at && (at % stone.period)
        if state == :running && phase && stone.sparkle.cover?(phase)
          return Ratatui::Span.styled(stone.spark, Ratatui::Style.new.fg(rgb(stone.flare)).add_modifier(:bold))
        end

        colour = if state != :running then mix(stone.colors.fetch(state), Theme::FLASH_WHITE, lift)
                 elsif phase
                   mix(stone.dim, stone.bright, (1 - Math.cos(2 * Math::PI * phase / stone.period)) / 2)
                 else stone.still
                 end
        Ratatui::Span.styled(stone.symbol, Ratatui::Style.new.fg(rgb(colour)))
      end

      # One letter; while working it turns bold and back in the time of a glint.
      def self.plain(ruby, state, at)
        style = Ratatui::Style.new.fg(ruby.plain_colors.fetch(state))
        style = style.add_modifier(:bold) if state == :working && at && at % ruby.period < ruby.period / 2
        Ratatui::Span.styled(ruby.plain, style)
      end

      # Only the working stone has light moving on it.
      def self.color(ruby, state, facet, x, y, at)
        value = state == :working ? light(ruby, facet, x, y, at) : [facet, ruby.still_light].min.to_f
        rgb(ramp(ruby.shades.fetch(state), value))
      end

      def self.light(ruby, facet, x, y, at)
        value = ruby.rest + (facet * ruby.depth)
        return value unless at

        place = (at % ruby.period) / ruby.period
        off = x + (y * ruby.slope) - ((place * ruby.travel) + ruby.first)
        value + (ruby.ripple * Math.sin((2 * Math::PI * place) - (x * ruby.twist))) +
          (ruby.shine * Math.exp(-((off / ruby.reach)**2)))
      end

      def self.ramp(stops, value)
        value = value.clamp(0.0, 1.0)
        upper = stops.index { |stop, _| stop >= value } || (stops.size - 1)
        upper = 1 if upper.zero?
        from, low = stops.fetch(upper - 1)
        to, high = stops.fetch(upper)
        mix(low, high, (value - from) / (to - from))
      end

      def self.mix(from, to, share)
        Array.new(3) { |part| (from.fetch(part) + ((to.fetch(part) - from.fetch(part)) * share)).round }
      end

      def self.rgb(parts) = Ratatui::Color.rgb(parts.fetch(0), parts.fetch(1), parts.fetch(2))
    end
  end
end
