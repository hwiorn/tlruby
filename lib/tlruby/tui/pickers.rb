# frozen_string_literal: true

# What the lists show of sessions, models, thinking levels and messages follows
# Pi's selectors (packages/coding-agent/src/modes/interactive/components at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../on_demand"
require_relative "../skill_call"
require_relative "../theme_name"
require_relative "picker"

module TLRuby
  module TUI
    # The lists the user chooses from, each a Picker whose items' values are
    # what is then taken up.
    module Pickers
      # What each theme is, in the list of them.
      THEMES = {
        "system" => "Match terminal",
        "light" => "Light ground",
        "dark" => "Dark ground",
        "dracula" => "Dracula dark",
        "one-dark" => "One Dark",
        "one-light" => "One Light",
        "solarized" => "Solarized Dark",
        "solarized-light" => "Solarized Light",
        "tsdh-dark" => "TSDH Dark",
        "tsdh-light" => "TSDH Light",
        "doom-one" => "Doom One",
        "doom-one-light" => "Doom One Light"
      }.freeze

      # A model that can be chosen.
      class Model
        # @dynamic provider, id
        attr_reader :provider, :id

        def initialize(provider, id)
          @provider = provider
          @id = id
        end
      end

      # +current+ comes first and is marked. +query+ is searched for at once.
      def self.models(models, current: nil, query: "")
        first, rest = models.partition { |model| same?(model, current) }
        items = (first + rest).map do |model|
          Picker::Item.new(value: model, title: model.id, description: model.provider,
                           search: "#{model.provider}/#{model.id} #{model.id}",
                           marks: same?(model, current) ? ["◆"] : [])
        end
        picker = Picker.new(items, heading: "Select model", empty: "No models")
        picker.type(query) unless query.empty?
        picker
      end

      # What each thinking level means.
      THINKING = {
        "off" => "Direct response, no reasoning",
        "minimal" => "Lightest touch, fastest response",
        "low" => "Brief reasoning for clear tasks",
        "medium" => "Balanced pace and depth",
        "high" => "Deeper reasoning for harder cuts",
        "xhigh" => "Extended reasoning for complex work",
        "max" => "Full reasoning depth"
      }.freeze

      def self.thinking(levels, current: nil)
        items = levels.map do |level|
          Picker::Item.new(value: level, title: level, description: THINKING.fetch(level, ""),
                           marks: level == current ? ["◆"] : [])
        end
        Picker.new(items, heading: "Reasoning depth", search: false, selected: levels.index(current) || 0)
      end

      # The themes of /theme, +current+ marked and chosen at first.
      def self.themes(current)
        Picker.new(theme_items(current), heading: "Theme", search: false, selected: ThemeName::ALL.index(current) || 0)
      end

      def self.theme_items(current)
        ThemeName::ALL.map do |name|
          Picker::Item.new(value: name, title: name, description: THEMES.fetch(name),
                           marks: name == current ? ["◆"] : [])
        end
      end

      # +rows+ are those of Session::Branches; the one in use is chosen at
      # first. The value of an item is an entry's id.
      def self.branches(rows)
        items = rows.map do |row|
          Picker::Item.new(value: row.id, title: row.text, lead: "#{row.lead}#{"◆ " if row.on_path}")
        end
        at = rows.rindex(&:on_path) || 0
        Picker.new(items, heading: "Session tree", empty: "No branches yet", selected: at)
      end

      # The user's +messages+, as [id, text] pairs, to fork from; the newest is
      # chosen at first.
      def self.forks(messages)
        items = messages.map.with_index(1) do |(id, text), number|
          shown = SkillCall.read(text)&.line || text
          Picker::Item.new(value: id, title: shown, search: shown,
                           description: "Turn #{number} of #{messages.size}")
        end
        Picker.new(items, heading: "Branch from turn", side: :right, empty: "No turns to branch from",
                          selected: Cells.at_least(items.size - 1, 0))
      end

      # The user's messages to go back to, +messages+ the newest first.
      def self.rewind(messages)
        items = messages.map do |id, text|
          shown = SkillCall.read(text)&.line || text
          Picker::Item.new(value: id, title: Picker.line(shown), search: shown)
        end
        Picker.new(items, heading: "Rewind turn", empty: "No turns to rewind",
                          note: "Files on disk remain untouched.")
      end

      # How much of an earlier input its row shows: more than any screen is wide,
      # so that a long one costs no more to draw than a short one.
      SHOWN_OF_INPUT = 1000

      # Earlier input, +entries+ the latest first: each on one row with its breaks
      # marked, searched as it reads and given back as it was. The block says how
      # an entry that holds pasted things reads.
      def self.history(entries)
        items = entries.map do |entry|
          text = block_given? ? yield(entry) : entry
          row = text[0, SHOWN_OF_INPUT].to_s.gsub("\n", " ⏎ ")
          Picker::Item.new(value: entry, title: Picker.line(row), search: text)
        end
        Picker.new(items, heading: "Search history", empty: "No history yet")
      end

      # The model +by+ places from +current+, around the ends.
      def self.cycle(models, current, by)
        return if models.empty?

        at = models.index { |model| same?(model, current) }
        models[at ? (at + by) % models.size : 0]
      end

      def self.same?(one, other) = !other.nil? && one.provider == other.provider && one.id == other.id
    end
  end
end
