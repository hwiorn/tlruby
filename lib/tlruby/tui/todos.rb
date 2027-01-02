# frozen_string_literal: true

module TLRuby
  module TUI
    # The to-do list on the screen: the rows above the input box, the window
    # /todo opens and what the list told the model. Registered by App.
    class App
      TODO_ROWS = 8
      TOLD_OF_CHANGES = "To-do: the model was told of your changes"
      REMINDED = "To-do: the model was reminded of the open items"

      # The list of this run of the program; one that records nothing where
      # there is no program around the screen.
      def todo_board
        board = @live&.todo_board || @todo_board || TLRuby::Todo::Board.new
        @todo_board = board
      end

      def open_todos(editor)
        choose(editor) { nil }
      end

      private

      # A change of the list is shown at once.
      def watch_todo = todo_board.watch { changed }

      def toggle_todo
        @todo_folded = !@todo_folded
        @todo_expanded = false if @todo_folded
      end

      def toggle_todo_expanded
        @todo_folded = false
        @todo_expanded = !@todo_expanded
      end

      def handle_todo_mouse(row, action, button)
        return unless action == :down && button == :left
        return unless @todo_toggle_rows&.include?(row)

        toggle_todo_expanded
        changed(typed: true)
      end

      # A press while the list of /todo is open. Esc and Ctrl+C come by way of
      # close_menu.
      def todo_key(name, modifiers, typed)
        editor = @window&.picker
        return unless editor.is_a?(TodoEditor)

        found = @keys.actions(name, modifiers, :list)
        return unwatched { @screen&.suspend } if found.include?("app.suspend")

        # One action of the key's, the first the list takes.
        done = found.lazy.filter_map { |action| editor.perform(action) }.first || (typed && editor.type(typed))
        scroll_behind(name, modifiers) unless done || typed
        leave_window if done == :closed
        changed(typed: true)
      end

      # Whether Esc only left the line being written in the list of /todo.
      def todo_back?
        editor = @window&.picker
        return false unless editor && editor.is_a?(TodoEditor) && editor.back

        changed(typed: true)
        true
      end

      # Draws the open items right above +bottom+, the first row of the input
      # box, and returns how many rows that took.
      def draw_todo(frame, width, bottom, at)
        if @window || @live&.todo_panel? == false
          @todo_top = @todo_bottom = nil
          @todo_toggle_rows = []
          return 0
        end

        board = todo_board
        room = if @todo_expanded && !@todo_folded
                 Cells.at_least(bottom - 1, 0)
               else
                 capped = Cells.at_least(bottom / 2, 0)
                 capped < TODO_ROWS ? capped : TODO_ROWS
               end
        rows = TodoPanel.rows(board.list, width: width, room: room,
                                          collapsed: @todo_folded, stale: board.stale?,
                                          expanded: @todo_expanded)
        if rows.empty?
          @todo_top = @todo_bottom = nil
          @todo_toggle_rows = []
          return 0
        end

        # The gem of the item in progress turns while the run does.
        stone = @effects.stone(at: (at if @running && !@question), began: 0.0)
        lines = TodoPanel.lines(rows, stone: stone)
        top = bottom - lines.size
        @todo_top = top
        @todo_bottom = bottom
        @todo_toggle_rows = rows.each_index.filter_map { |y| top + y if TodoPanel.toggle_row?(rows.fetch(y)) }
        lines.each_with_index do |line, y|
          frame.render_widget(line, Ratatui::Rect.new(0, top + y, width, 1))
        end
        # Keep one blank spacer row between the transcript (and scrolled user
        # messages) and the top of the to-do panel so they stay visually distinct.
        gap = top.positive? ? 1 : 0
        lines.size + gap
      end

      # What the list told the model, which is no message of the user's.
      def todo_noted(content)
        notice(TOLD_OF_CHANGES) if content.include?("The user changed the to-do list:")
      end

      def todo_replayed(content)
        notice(content.include?("The user changed the to-do list:") ? TOLD_OF_CHANGES : REMINDED)
      end
    end
  end
end
