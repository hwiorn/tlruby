# frozen_string_literal: true

require_relative "popup"

module TLRuby
  module TUI
    class Popup
      # A question of the model: its options, then a row for typing another
      # answer. The block gets the answer, or nil when the question was closed.
      class ModelQuestion < Question
        TYPED = "Type an answer"
        MARK = "> "
        # Columns for the box of the search with a short query, and the borders.
        SEARCH_ROOM = 34

        def initialize(question, options, multiple, keys:, effects:, mouse: true, &answered)
          @options = options
          @multiple = multiple
          @marked = {} #: Hash[Integer, bool]
          @editor = nil #: Editor?
          @box = nil #: [Integer, Integer, Integer]?
          super("Question", question, items, safe: 0, keys: keys, effects: effects, mouse: mouse, &answered)
        end

        def draw(frame, height)
          super
          place_cursor(frame)
        end

        def key(name, modifiers, typed)
          return :handled unless @drawn

          editor = @editor
          return edit(editor, name, modifiers, typed) if editor
          return super if @conversation.searching?
          return mark if @multiple && typed == " "
          return choose if @keys.actions(name, modifiers, :list).include?("tui.select.confirm")

          super
        end

        def takes_paste? = !@editor.nil? || @conversation.searching?

        def paste(text)
          editor = @editor
          return super unless editor

          editor.insert_paste(Picker.safe(text))
        end

        private

        # The box of the search stands on the first row, beside the question.
        def wanted
          return super unless @conversation.searching?

          [super, @widest + SEARCH_ROOM].max.to_i
        end

        def items
          rows = @options.each_with_index.map do |option, index|
            lead = @multiple ? "[#{@marked[index] ? "x" : " "}] " : ""
            Picker::Item.new(value: index, title: option, lead: lead)
          end
          rows << Picker::Item.new(value: :typed, title: TYPED)
        end

        def marked = @options.each_index.select { @marked[_1] }.map { @options.fetch(_1) }

        def mark
          index = @choices.selected&.value
          return :handled unless index.is_a?(Integer)

          @marked[index] = !@marked[index]
          @choices = Picker.question("", items, selected: index)
          :handled
        end

        def choose
          chosen = @choices.selected
          return :handled unless chosen

          index = chosen.value
          unless index.is_a?(Integer)
            @editor = Editor.new("")
            return :handled
          end
          return :handled if @multiple && @marked.values.none?

          @value = @multiple ? marked : @options.fetch(index)
          :close
        end

        def edit(editor, name, modifiers, typed)
          found = @keys.actions(name, modifiers, :list)
          return :close if found.intersect?(CLOSING)
          return submit(editor.text.strip) if found.include?("tui.select.confirm")

          action = found.find do |one|
            one.start_with?("tui.editor.") && Editor::ACTIONS.key?(one) && !Field::BETWEEN_LINES.include?(one)
          end
          if action then editor.perform(action)
          elsif typed then typed.each_grapheme_cluster { |character| editor.type(character) }
          end
          :handled
        end

        def submit(line)
          return :handled if line.empty?

          @value = @multiple ? [*marked, line] : line
          :close
        end

        def lay(width, height)
          x, y, wide, tall, rows = super
          @box = [x, y, tall]
          [x, y, wide, tall, rows]
        end

        def below_rule(inner, room)
          editor = @editor
          return super unless editor

          [[[" ", :text], [MARK, :accent], [before_cursor(editor, inner) + after_cursor(editor), :text]]]
        end

        # What of the line is shown before the cursor: it reaches back as far as
        # there is room.
        def before_cursor(editor, inner)
          row, column = editor.cursor
          before = editor.text.split("\n", -1).fetch(row, "")[0, column].to_s.grapheme_clusters
          room = Cells.at_least(inner - MARK.size - 2, 1)
          before.shift while before.any? && Cells.sum(before) >= room
          before.join
        end

        def after_cursor(editor)
          row, column = editor.cursor
          editor.text.split("\n", -1).fetch(row, "")[column..].to_s
        end

        # The typed line is the row above the keys and the lower border.
        def place_cursor(frame)
          editor = @editor
          box = @box
          return unless editor && box

          x, y, tall = box
          before = before_cursor(editor, Cells.at_least(@body.fetch(2), 0))
          frame.set_cursor_position(x + 2 + Cells.sum("#{MARK}#{before}".grapheme_clusters), y + tall - 3)
        end

        def hints
          cancel = hint("cancel", key_names("tui.select.cancel"))
          confirm = hint("confirm", key_names("tui.select.confirm"))
          return forms([confirm, cancel], [cancel]) if @editor || !@multiple

          forms(["space mark", confirm, cancel], [confirm, cancel], [cancel])
        end
      end
    end

    class App
      # Waits for the user to answer a question of the model: the chosen option,
      # the chosen options when +multiple+, or typed text. Nil when the question
      # was closed or the run was cancelled.
      def ask_model(question, options, multiple)
        answer = Thread::Queue.new
        flush
        window = Popup::ModelQuestion.new(question, options, multiple, **popup_parts) { |value| answer << [value] }
        @question = window
        push_popup(window)
        forget = @cancel&.on_abort do
          @popups.delete(window)
          answer << [nil]
        end
        begin
          await_answer(answer)
        ensure
          forget&.call
          @popups.delete(window)
          @question = waiting_question
          changed
        end
      end
    end
  end
end
