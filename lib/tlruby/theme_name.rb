# frozen_string_literal: true

# The setting's names and the "light/dark" form are those of Pi's theme
# setting (packages/coding-agent/src/modes/interactive/theme/theme.ts),
# MIT License, Copyright (c) 2025 Mario Zechner. See NOTICE.

module TLRuby
  # The names the theme of the screen is asked for by. They are read where no
  # screen is drawn too, so nothing of the screen is needed here.
  module ThemeName
    ALL = %w[system light dark].freeze
    DEFAULT = "system"

    # The theme +value+ names, or nil. A pair as Pi writes it, "light
    # theme/dark theme", follows the terminal.
    def self.read(value)
      return nil unless value.is_a?(String)
      return value if ALL.include?(value)

      pair = value.split("/", -1).map(&:strip)
      DEFAULT if pair.size == 2 && pair.none?(&:empty?)
    end
  end
end
