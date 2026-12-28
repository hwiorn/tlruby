# frozen_string_literal: true

# The list of suggestions under the input box behaves as Pi's autocomplete
# (packages/tui/src/autocomplete.ts and components/editor.ts at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "commands"
require_relative "explanation"

module TLRuby
  module TUI
    # The suggestions while a command is typed: the names after "/", then what
    # the command offers for its argument. It reads and writes the editor and
    # does not draw.
    class Completion
      # As many as Pi shows at once.
      MOST = 5

      # The list that is open, or nil.
      # @dynamic picker
      attr_reader :picker

      def initialize(commands)
        @commands = commands
        @picker = nil #: Picker?
        # What is replaced by a choice, and whether it is an argument.
        @typed = ""
        @argument = false
        # The text and cursor the list was made for, and those it was closed at.
        @at = @dismissed = nil #: [String, [Integer, Integer]]?
        @width = 80
        @height = 24
        # The most rows there were since the list opened.
        @tallest = 0
      end

      def resize(width, height)
        @tallest = 0 unless width == @width && height == @height
        @width = width
        @height = height
        @picker&.resize(width, height)
      end

      # To be called when text has been typed, pasted or erased.
      def update(editor)
        return close if state(editor) == @dismissed

        @dismissed = nil
        @at = state(editor)
        @picker = list(before_cursor(editor))
        @tallest = 0 unless @picker
      end

      def close
        @tallest = 0
        @picker = nil
      end

      # The rows of the list and, where +room+ has them to spare, of what is
      # told about the chosen item. There are as many as the most there were
      # since the list opened, so that the input box stays where it is.
      def rows(width, room)
        picker = @picker or return []
        resize(width, room)
        listed = picker.rows
        about = picker.selected&.about
        extra_room = room - listed.size
        told = about && extra_room >= 2
        explained = if told && about
                      all_about = Explanation.rows(about, width, said: picker.said?(about.text))
                      all_about.size <= extra_room ? all_about : all_about.first(extra_room)
                    else
                      [] #: Array[Array[Cells::run]]
                    end
        shown = listed + explained
        cap = Explanation::ROWS < extra_room ? Explanation::ROWS : extra_room
        target = told ? listed.size + cap : listed.size
        @tallest = Cells.at_least(@tallest, target)
        shown + Array.new(Cells.at_least(@tallest.clamp(0, room) - shown.size, 0)) { [] }
      end

      # What the key named +action+ does to the list: :handled, :submit when the
      # line is now a command to send, or nil when the key is not the list's.
      def perform(action, editor)
        picker = @picker
        unless picker && state(editor) == @at
          close
          return (:handled if action == "tui.input.tab" && reopen(editor))
        end

        case action
        when "tui.select.cancel" then dismiss(editor)
        when "tui.input.tab" then apply(editor, picker)
        when "tui.select.confirm" then confirm(editor, picker)
        when "tui.select.up", "tui.select.down", "tui.select.pageUp", "tui.select.pageDown"
          picker.perform(action)
          :handled
        end
      end

      private

      def state(editor) = [editor.text, editor.cursor]

      def reopen(editor)
        @dismissed = nil
        update(editor)
        @picker
      end

      def dismiss(editor)
        close
        @dismissed = state(editor)
        :handled
      end

      def confirm(editor, picker)
        sends = !@argument || typed_in_full?(editor, picker)
        apply(editor, picker)
        sends ? :submit : :handled
      end

      # Whether what is typed is the chosen value and nothing follows it, so
      # that Enter has nothing to complete and sends the line.
      def typed_in_full?(editor, picker)
        picker.selected&.value.to_s == @typed && editor.text == before_cursor(editor)
      end

      def apply(editor, picker)
        item = picker.selected
        return :handled unless item

        @typed.grapheme_clusters.size.times { editor.perform("tui.editor.deleteCharBackward") }
        editor.insert_paste(@argument ? item.value.to_s : "/#{item.value} ")
        close
        :handled
      end

      # The text of the first line up to the cursor, or nil on a later line.
      def before_cursor(editor)
        row, col = editor.cursor
        editor.text.split("\n", -1).fetch(0, "")[0, col] if row.zero?
      end

      def list(before)
        typed = before.to_s.lstrip
        return unless typed.start_with?("/")

        name, argument = typed.delete_prefix("/").split(/ /, 2)
        @argument = !argument.nil?
        @typed = argument || typed
        items = argument ? @commands.arguments(name.to_s, argument) : @commands.suggest(name.to_s).map(&:item)
        shown(items, argument || name.to_s) unless items.empty?
      end

      def shown(items, wanted)
        # As in Pi, the value that is typed in full is the chosen one.
        exact = items.index { |item| item.value.to_s == wanted }
        picker = Picker.new(items, search: false, highlight: wanted, selected: exact || 0, most: MOST)
        picker.resize(@width, @height)
        picker
      end
    end
  end
end
