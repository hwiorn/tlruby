# frozen_string_literal: true

module TLRuby
  module Mods
    class StatusArea
      # What the setting +statusArea+ asks for. It is apart from the mod, so
      # that reading the settings draws in nothing of the screen.
      ITEMS = %i[profile model branch context cost limits cache].freeze
      # +look+ is :gem for the marks, :words for words in their place, or nil
      # for what the locale of the terminal can show.
      Options = Data.define(:enabled, :items, :look)
      DEFAULTS = Options.new(enabled: true, items: ITEMS, look: nil)
      LOOKS = { "gem" => :gem, "words" => :words }.freeze

      # The options the setting +statusArea+ asks for, and what is wrong in it.
      def self.options(value)
        return [DEFAULTS, []] if value.nil?
        return [DEFAULTS, ["statusArea must be an object"]] unless value.is_a?(Hash)

        problems = [] #: Array[String]
        enabled = value.fetch("enabled", true)
        problems << "statusArea.enabled must be true or false" unless [true, false].include?(enabled)
        items = items_of(value.fetch("items", nil), problems)
        look = value["look"]
        problems << "statusArea.look must be gem or words" unless look.nil? || LOOKS.key?(look)
        [Options.new(enabled: enabled != false, items: items, look: LOOKS[look]), problems]
      end

      def self.items_of(value, problems)
        return ITEMS if value.nil?

        names = ITEMS.map(&:to_s)
        unless value.is_a?(Array) && value.all? { names.include?(it) }
          problems << "statusArea.items must list some of #{names.join(", ")}"
        end
        value.is_a?(Array) ? ITEMS.select { value.include?(it.to_s) } : ITEMS
      end
      private_class_method :items_of
    end
  end
end
