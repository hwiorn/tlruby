# frozen_string_literal: true

require_relative "../todo"
require_relative "editor"
require_relative "picker"

module TLRuby
  module TUI
    # The state of the list the user edits after /todo: a Picker over the items
    # and, while one is written or rewritten, an Editor for its line. A change
    # takes effect at once. The list may change under it, the model writing
    # too, so the Picker is rebuilt when it did and keeps its item by id.
    class TodoEditor
      HEADING = "◆ To-do"
      HINT = "space cycle · a add · e edit · d delete · K/J move · esc close"
      EMPTY = "No stones yet — press a to add one"
      KEYS = { " " => :cycle, "a" => :add, "e" => :edit, "d" => :remove, "K" => :up, "J" => :down }.freeze

      # :list, :add or :edit.
      # @dynamic mode
      attr_reader :mode

      def initialize(board)
        @board = board
        @mode = :list
        @input = nil #: Editor?
        @editing = nil #: Integer?
        @note = ""
        @width = 80
        @height = 24
        @built = -1
        @picker = Picker.new
        build
      end

      def resize(width, height)
        @width = width
        @height = height
        build
      end

      # Leaves the line being written, as Esc does there. False in the list.
      def back
        return false if @mode == :list

        leave
        true
      end

      # Whether a line is being written, which takes what is typed: in the list
      # itself a letter is a command.
      def takes_text? = !@input.nil?

      # A typed character.
      def type(text)
        @note = ""
        input = @input
        if input
          input.type(text)
        else
          command = KEYS[text]
          command(command) if command
        end
        :handled
      end

      def paste(text)
        @note = ""
        @input&.insert_paste(text)
        :handled
      end

      # What the key named +action+ does: :closed, :handled, or nil when it is
      # not the list's.
      def perform(action)
        @note = ""
        input = @input
        return written(input, action) if input

        case action
        when "tui.select.cancel" then :closed
        when "tui.select.confirm"
          command(:edit)
          :handled
        else picker.perform(action) && :handled
        end
      end

      # The rows of the window, each an Array of [text, style].
      def rows
        input = @input
        body = input ? input_rows(input) : picker.rows
        hint = input ? "enter save · esc back" : HINT
        foot = [[Cells.fit(hint, @width), :dim]] #: Array[Cells::run]
        [*body, foot].first(@height)
      end

      # Where the cursor is while a line is written.
      def cursor
        input = @input
        return unless input

        [2 + Cells.sum(typed(input).first.grapheme_clusters), 1]
      end

      private

      def current
        id = picker.selected&.value
        id.is_a?(Integer) ? @board.list.find(id) : nil
      end

      def picker = @built == @board.revision ? @picker : build

      # Keeps the item that was chosen, or the place when it is gone.
      def build
        chosen = @picker.selected
        items = @board.list.items
        place = items.index { |item| item.id == chosen&.value } ||
                @picker.items.index { |item| item.equal?(chosen) } || 0
        shown = items.map do |item|
          Picker::Item.new(value: item.id, title: "#{TodoPanel::MARKS.fetch(item.status)} #{TodoPanel.display_text(item.text)}")
        end
        @built = @board.revision
        @picker = Picker.new(shown, heading: HEADING, search: false, empty: EMPTY, selected: place, note: @note,
                                    most: Cells.at_least(@height - 4, 1))
        @picker.resize(@width, Cells.at_least(@height - 1, 1))
        @picker
      end

      def command(command)
        return enter(:add) if command == :add

        item = current
        return unless item

        case command
        when :edit then enter(:edit, item)
        when :cycle
          statuses = TLRuby::Todo::STATUSES
          attempt { @board.mark(item.id, statuses.rotate(statuses.index(item.status).to_i + 1).fetch(0)) }
        when :remove then attempt { @board.remove(item.id) }
        else attempt { @board.move(item.id, command == :up ? -1 : 1) }
        end
      end

      def enter(mode, item = nil)
        @mode = mode
        @editing = item&.id
        @input = Editor.new(item ? item.text : "")
      end

      def leave
        @mode = :list
        @input = nil
        @editing = nil
      end

      def written(input, action)
        case action
        when "tui.select.cancel" then leave
        when "tui.select.confirm", "tui.input.submit" then commit(input)
        else
          return unless action.start_with?("tui.editor.") && Editor::ACTIONS.key?(action)

          input.perform(action)
        end
        :handled
      end

      def commit(input)
        id = @editing
        saved = attempt { id ? @board.edit(id, input.text) : @board.add(input.text) }
        leave if saved
      end

      # Runs a change and says under the list why it did not happen.
      def attempt
        yield
        true
      rescue TLRuby::Todo::Error, TLRuby::Session::Error => error
        @note = TUI.clean(error.message).tr("\n", " ")
        @built = -1
        false
      end

      def input_rows(input)
        heading = @editing ? "Edit ##{@editing}" : "New item"
        before, after = typed(input)
        line = [["> ", :dim], ["#{before}#{after}", :text]] #: Array[Cells::run]
        note = [] #: Array[Array[Cells::run]]
        note = Cells.wrap([[@note, :note]], Cells.at_least(@width, 1)) unless @note.empty?
        title = [[heading, :note]] #: Array[Cells::run]
        [title, line, *note]
      end

      # What is shown of the line before and after the cursor, which stays in
      # sight.
      def typed(input)
        row, column = input.cursor
        lines = input.text.split("\n", -1)
        current = lines[row].to_s
        head = [*lines.take(row), current[0, column].to_s].join(" ")
        tail = [current[column..].to_s, *lines.drop(row + 1)].join(" ")
        wide = Cells.at_least(@width - 3, 0)
        clusters = head.grapheme_clusters
        used = Cells.sum(clusters)
        used -= Cells.width(clusters.shift.to_s) while used > wide
        [clusters.join, Cells.fit(tail, wide - used)]
      end
    end
  end
end
