# frozen_string_literal: true

module TLRuby
  module Mods
    class StatusArea
      # The colours of the rows, each [red, green, blue] or nil for the
      # terminal's own. +bar+, the shades of the context bar, and +ribbon+ and
      # +ribbon_text+, the blocks of the second row and what is written on
      # them, run from left to right; +alert+ is the block of what runs low.
      Colors = Data.define(:text, :dim, :accent, :ruby, :added, :removed, :warn, :empty, :bar, :ribbon,
                           :ribbon_text, :alert, :alert_text)

      class Colors
        # @dynamic initialize, warn, with, text, dim, accent, ruby, added, removed, empty, bar, ribbon, ribbon_text
        # @dynamic alert, alert_text, self.members
        # For a dark background. Its ruby and grey are a little lighter than the
        # drawing's, to read at 4.5 to 1 on a dark grey as on black.
        DARK = new(
          text: [0xD8, 0xCC, 0xD0].freeze, dim: [0x8D, 0x83, 0x87].freeze, accent: [0xF8, 0xB8, 0xC0].freeze,
          ruby: [0xD3, 0x62, 0x75].freeze, added: [0x6C, 0xB8, 0x8C].freeze, removed: [0xD3, 0x62, 0x75].freeze,
          warn: [0xE8, 0xA8, 0x48].freeze, empty: [0x4A, 0x40, 0x44].freeze,
          bar: [[0x66, 0x08, 0x20].freeze, [0x92, 0x12, 0x30].freeze, [0xCC, 0x4A, 0x60].freeze,
                [0xF8, 0xB8, 0xC0].freeze].freeze,
          ribbon: [[0x92, 0x12, 0x30].freeze, [0x66, 0x08, 0x20].freeze, [0x3E, 0x04, 0x14].freeze,
                   [0x26, 0x04, 0x10].freeze].freeze,
          ribbon_text: [[0xFF, 0xE8, 0xEC].freeze, [0xF8, 0xB8, 0xC0].freeze, [0xF8, 0xB8, 0xC0].freeze,
                        [0xF8, 0xB8, 0xC0].freeze].freeze,
          alert: [0xE8, 0xA8, 0x48].freeze, alert_text: [0x26, 0x10, 0x04].freeze
        )
        # For a light background.
        LIGHT = new(
          text: [0x2A, 0x1A, 0x1E].freeze, dim: [0x62, 0x55, 0x59].freeze, accent: [0x8A, 0x10, 0x30].freeze,
          ruby: [0xA8, 0x24, 0x3F].freeze, added: [0x00, 0x5F, 0x3A].freeze, removed: [0xA8, 0x24, 0x3F].freeze,
          warn: [0x87, 0x50, 0x00].freeze, empty: [0xD8, 0xCC, 0xD0].freeze,
          bar: [[0x66, 0x08, 0x20].freeze, [0x92, 0x12, 0x30].freeze, [0xB8, 0x34, 0x50].freeze,
                [0xCC, 0x4A, 0x60].freeze].freeze,
          ribbon: [[0xE8, 0xA0, 0xAC].freeze, [0xF0, 0xBC, 0xC4].freeze, [0xF6, 0xD4, 0xDA].freeze,
                   [0xFB, 0xE8, 0xEB].freeze].freeze,
          ribbon_text: Array.new(4, [0x3E, 0x04, 0x14].freeze).freeze,
          alert: [0xE8, 0xA8, 0x48].freeze, alert_text: [0x26, 0x10, 0x04].freeze
        )
        # For a background the terminal does not tell of: what reads on black
        # and on white, and the dark ribbon, which brings its own background.
        UNKNOWN = DARK.with(
          text: nil, dim: [0x76, 0x76, 0x76].freeze, accent: [0xAF, 0x5F, 0x5F].freeze,
          ruby: [0xAF, 0x5F, 0x5F].freeze, added: [0x00, 0x87, 0x5F].freeze, removed: [0xAF, 0x5F, 0x5F].freeze,
          warn: nil, empty: [0x80, 0x80, 0x80].freeze,
          bar: [[0xAF, 0x5F, 0x5F].freeze, [0xD7, 0x5F, 0x87].freeze].freeze
        )

        # The set for a background that is :dark, :light or not known.
        def self.of(background)
          case background
          when :dark then DARK
          when :light then LIGHT
          else UNKNOWN
          end
        end
      end
    end
  end
end
