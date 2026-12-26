# frozen_string_literal: true

require_relative "transcript"

module TLRuby
  module TUI
    # What stands under a list for its chosen item: the whole description on
    # at most three rows, and one dim row with what it is and how to call it.
    module Explanation
      # What an item has to say of itself.
      About = Data.define(:text, :place)

      # The rows of a description.
      LINES = 3
      # The most rows an explanation takes.
      ROWS = LINES + 1
      # As much of a description as is looked at: more than its rows can hold,
      # so that a huge one costs a frame no more than a long one.
      READ = 2_000
      NONE = "No description."

      # +about+ as rows +width+ cells across. With +said+ the list shows the
      # description already, and its row here is left blank.
      def self.rows(about, width, said: false)
        wide = Cells.at_least(width - 2, 1)
        above = said ? [[]] : described(about.text, wide) #: Array[Array[Cells::run]]
        [*above, [["  ", :dim], [Cells.fit(TUI.clean(about.place).tr("\n", " "), wide), :dim]]]
      end

      # The rows of +text+, cleaned of what a terminal would act on, and marked
      # where something is left out.
      def self.described(text, wide)
        words = TUI.clean(text[0, READ].to_s).split.join(" ")
        words = NONE if words.empty?
        rows = Cells.wrap([[words, :text]], wide)
        shown = rows.first(LINES).map { |row| row.map(&:first).join.rstrip }
        shown[-1] = Cells.fit("#{shown.last}…", wide) if rows.size > LINES || text.length > READ
        shown.map { |line| [["  ", :text], [line, :text]] }
      end
      private_class_method :described
    end
  end
end
