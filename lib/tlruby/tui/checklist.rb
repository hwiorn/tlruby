# frozen_string_literal: true

require_relative "picker"

module TLRuby
  module TUI
    # A list in which several things are marked with space, and enter takes the
    # marked ones. A window like Picker, on which it is built.
    class Checklist
      # +choices+ are [title, value, whether it starts marked].
      def initialize(heading, choices)
        @heading = heading
        @choices = choices
        @marked = choices.to_h { |_, value, marked| [value, marked] }
        @width = 80
        @height = 24
        build(0)
      end

      # The values that are marked, in the order shown.
      def marked = @choices.map { |_, value, _| value }.select { @marked[_1] }

      def type(text)
        item = @picker.selected
        return :handled unless text == " " && item

        @marked[item.value] = !@marked[item.value]
        build(@picker.items.index(item).to_i)
        :handled
      end

      def perform(action) = @picker.perform(action)

      def resize(width, height)
        @width = width
        @height = height
        @picker.resize(width, height)
      end

      def rows = @picker.rows

      private

      # Picker keeps its items as given, so a changed mark makes a new list.
      def build(selected)
        items = @choices.map do |title, value, _|
          Picker::Item.new(value: value, title: title, lead: @marked[value] ? "[x] " : "[ ] ")
        end
        @picker = Picker.question(@heading, items, selected: selected)
        @picker.resize(@width, @height)
      end
    end
  end
end
