# frozen_string_literal: true

require_relative "../todo"
require_relative "commands"
require_relative "todo_editor"
require_relative "todo_panel"

module TLRuby
  module TUI
    # /todo <text> adds an item; /todo alone opens the list to edit it. Both
    # work while the model does, which is told with its next request.
    module TodoCommand
      DESCRIPTION = "Add a to-do item, or edit the list"
      EMPTY = "The to-do list is empty. Add an item with /todo <text>."

      # Registers it for +host+, the screen. Returns what takes it away again.
      def self.register(commands, host)
        commands.add("todo", description: DESCRIPTION, argument_hint: "[text]", source: :builtin) do |argument|
          run(argument, host)
        end
      end

      def self.run(argument, host)
        board = host.todo_board
        if argument.empty?
          return host.notice(EMPTY) if board.list.items.empty?

          return host.open_todos(TodoEditor.new(board))
        end
        item = board.add(argument)
        host.notice("Added ##{item.id}: #{item.text}")
      rescue TLRuby::Todo::Error, TLRuby::Session::Error => error
        host.notice(error.message, :error)
      end
    end
  end
end
