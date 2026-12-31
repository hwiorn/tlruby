# frozen_string_literal: true

require_relative "popup"

module TLRuby
  module TUI
    class Popup
      # A question of the model: full wrapped options (never truncated to one
      # line with ellipsis), multi-select toggling via Space, an optional
      # inline note (`n` or "Add note"), and a row for typing a custom answer.
      class ModelQuestion < Question
        TYPED = "Type an answer"
        NOTE = "Add note"
        MARK = "> "
        # Columns for the box of the search with a short query, and the borders.
        SEARCH_ROOM = 34

        def initialize(question, options, multiple, keys:, effects:, mouse: true, &answered)
          @options = options
          @multiple = multiple
          @marked = {} #: Hash[Integer, bool]
          @note = ""
          @editor = nil #: Editor?
          @editor_mode = nil #: Symbol? (:typed or :note)
          @option_row_map = [] #: Array[Integer | Symbol | nil]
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
          return mark if typed == " "
          return open_note_editor if typed == "n"
          if typed && modifiers.empty? && typed.match?(/\A[1-9]\z/)
            idx = typed.to_i - 1
            if idx < @options.size
              @choices = Picker.question("", items, selected: idx)
              return mark if multi_active?

              @value = format_single(@options.fetch(idx))
              return :close
            end
          end
          return choose if @keys.actions(name, modifiers, :list).include?("tui.select.confirm")

          super
        end

        def mouse(event, now)
          row = event[:row]
          action = event[:action]
          if !@editor && row && @foot_top && @foot_height&.positive? && row >= @foot_top && row < @foot_top + @foot_height
            if action == :scroll_up
              @choices.perform("tui.select.up")
              return Conversation::REDRAW
            elsif action == :scroll_down
              @choices.perform("tui.select.down")
              return Conversation::REDRAW
            elsif action == :down && event[:button] == :left
              mapped = @option_row_map[row - @foot_top]
              if mapped.is_a?(Integer)
                @choices = Picker.question("", items, selected: mapped)
                if @multiple || @marked.values.any?
                  @marked[mapped] = !@marked[mapped]
                  @choices = Picker.question("", items, selected: mapped)
                  return Conversation::REDRAW
                end
                @value = format_single(@options.fetch(mapped))
                return :close
              elsif mapped == :note
                open_note_editor
                return Conversation::REDRAW
              elsif mapped == :typed
                open_typed_editor
                return Conversation::REDRAW
              end
            end
            return nil
          end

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

        def multi_active? = @multiple || @marked.values.any?

        def items
          rows = @options.each_with_index.map do |option, index|
            lead = multi_active? ? "[#{@marked[index] ? "x" : " "}] " : ""
            Picker::Item.new(value: index, title: option, lead: lead)
          end
          note_title = @note.empty? ? NOTE : "Note: #{@note}"
          rows << Picker::Item.new(value: :note, title: note_title)
          rows << Picker::Item.new(value: :typed, title: TYPED)
        end

        def marked = @options.each_index.select { @marked[_1] }.map { @options.fetch(_1) }

        def format_single(option)
          @note.empty? ? option : "#{option}\nNote: #{@note}"
        end

        def format_multi(chosen_list)
          @note.empty? ? chosen_list : [*chosen_list, "Note: #{@note}"]
        end

        def mark
          index = @choices.selected&.value
          return :handled unless index.is_a?(Integer)

          @marked[index] = !@marked[index]
          @choices = Picker.question("", items, selected: index)
          :handled
        end

        def open_note_editor
          @editor_mode = :note
          @editor = Editor.new(@note)
          :handled
        end

        def open_typed_editor
          @editor_mode = :typed
          @editor = Editor.new("")
          :handled
        end

        def choose
          chosen = @choices.selected
          return :handled unless chosen

          value = chosen.value
          if value == :note
            return open_note_editor
          elsif value == :typed
            return open_typed_editor
          end
          return :handled unless value.is_a?(Integer)

          if multi_active?
            return :handled if @marked.values.none?

            @value = format_multi(marked)
          else
            @value = format_single(@options.fetch(value))
          end
          :close
        end

        def edit(editor, name, modifiers, typed)
          found = @keys.actions(name, modifiers, :list)
          if found.intersect?(CLOSING)
            if @editor_mode == :note
              @editor = nil
              @editor_mode = nil
              return :handled
            end
            return :close
          end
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
          if @editor_mode == :note
            @note = line
            @editor = nil
            @editor_mode = nil
            selected_value = @choices.selected&.value
            @choices = Picker.question("", items, selected: selected_value.is_a?(Integer) ? selected_value : 0)
            return :handled
          end
          return :handled if line.empty?

          @value = multi_active? ? [*marked, line] : line
          :close
        end

        def lay(width, height)
          x, y, wide, tall, rows = super
          @box = [x, y, tall]
          [x, y, wide, tall, rows]
        end

        # Renders every option wrapped cleanly across multiple lines (no 1-line
        # ellipsis truncation) and records the visual-row -> item mapping.
        def below_rule(inner, room)
          editor = @editor
          if editor
            prompt = @editor_mode == :note ? "Note> " : MARK
            return [[[" ", :text], [prompt, :accent], [before_cursor(editor, inner, prompt) + after_cursor(editor), :text]]]
          end

          selected_val = @choices.selected&.value
          all_items = items
          rendered = [] #: Array[Array[Cells::run]]
          map = [] #: Array[Integer | Symbol | nil]
          selected_range = (0...0)

          all_items.each do |item|
            is_selected = item.value == selected_val
            role = is_selected ? :selected : :text
            prefix = is_selected ? "→ " : "  "
            lead = item.lead.to_s
            head = "#{prefix}#{lead}"
            hang = " " * Cells.of(head)
            body_width = Cells.at_least(inner - Cells.of(head) - 1, 8)
            wrapped = Cells.wrap([[item.title, role]], body_width)
            start_idx = rendered.size
            wrapped.each_with_index do |row_runs, row_i|
              gutter = row_i.zero? ? head : hang
              rendered << [[" ", :text], [gutter, row_i.zero? ? role : :dim], *row_runs]
              map << item.value
            end
            selected_range = (start_idx...rendered.size) if is_selected
          end

          if rendered.size > room && room.positive?
            first = if selected_range.end > room
                      [selected_range.end - room, 0].max || 0
                    else
                      0
                    end
            first = [first, rendered.size - room].min || 0
            rendered = rendered[first, room] || []
            map = map[first, room] || []
          end

          @option_row_map = map
          rendered
        end

        def before_cursor(editor, inner, prompt = MARK)
          row, column = editor.cursor
          before = editor.text.split("\n", -1).fetch(row, "")[0, column].to_s.grapheme_clusters
          room = Cells.at_least(inner - Cells.of(prompt.to_s) - 2, 1)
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
          prompt = @editor_mode == :note ? "Note> " : MARK
          before = before_cursor(editor, Cells.at_least(@body.fetch(2), 0), prompt)
          Inline.cursor(frame, x + 2 + Cells.sum("#{prompt}#{before}".grapheme_clusters), y + tall - 3)
        end

        def hints
          cancel = hint("cancel", key_names("tui.select.cancel"))
          confirm = hint("confirm", key_names("tui.select.confirm"))
          return forms([confirm, cancel], [cancel]) if @editor

          forms(["space mark", "n note", confirm, cancel], ["space mark", confirm, cancel], [confirm, cancel], [cancel])
        end
      end
    end

    class App
      # Waits for the user to answer a question of the model: the chosen option,
      # the chosen options when +multiple+ (or marked via Space), optional note,
      # or typed text. Nil when the question was closed or the run was cancelled.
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
