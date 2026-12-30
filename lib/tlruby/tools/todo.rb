# frozen_string_literal: true

require_relative "../todo"
require_relative "pipeline"

module TLRuby
  module Tools
    # The model's to-do list. Its text never changes with the list, which keeps
    # the start of a request the same for the provider's cache.
    class Todo
      DESCRIPTION = <<~TEXT.gsub("\n", " ").strip
        Keep the to-do list of this task, which the user sees. Use it for work of three or more steps, not for a
        single edit, a question or other small work. Every call sends the whole list and replaces the old one. Keep
        an item's id to keep the item; a new item has none. Mark one item in_progress before you start it and
        completed as soon as it is done, not all at the end. Send such an update in the same reply as your next
        calls, not alone. Mark an item you will not do as cancelled. If you
        cannot go on without the user, ask and stop. When the user tells you to stop or wait, send the list with
        paused saying why; leave paused out once the user has you go on.
      TEXT

      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "items" => {
            "type" => "array",
            "description" => "The whole list, in order",
            "items" => {
              "type" => "object",
              "properties" => {
                "id" => { "type" => "integer", "description" => "The item's id; leave out for a new item" },
                "text" => { "type" => "string",
                            "description" => "What is to be done, in one line; may be left out with an id" },
                "status" => { "type" => "string", "enum" => TLRuby::Todo::STATUSES },
                "depends_on" => { "type" => "array", "items" => { "type" => "string" },
                                  "description" => "Optional prerequisite item IDs" },
                "verify" => { "type" => "string", "description" => "Optional independent verification condition" }
              },
              "required" => ["status"]
            }
          },
          "paused" => {
            "type" => "string",
            "description" => "Why the work stands still, only while the user has you stop or wait"
          }
        },
        "required" => ["items"],
        "additionalProperties" => false
      }.freeze

      # For the system prompt, where the other tools have theirs.
      SNIPPET = "Keep a to-do list for work of three or more steps"
      GUIDELINES = [
        "Use todo for work of three or more steps, not for small requests",
        "Send the first todo list and each todo progress update in the same reply as your next independent, " \
        "permitted call, if there is one",
        "Mark a todo item completed only after the results it depends on are back; the final todo update may go alone",
        "Never pair a todo update with work past a user's pause, question or refusal: stop, then answer or wait"
      ].freeze

      # Names that models trained on other agents send.
      LIST_NAMES = %w[todos plan].freeze
      TEXT_NAMES = %w[content step].freeze
      STATUS_NAMES = { "done" => "completed", "in-progress" => "in_progress", "canceled" => "cancelled" }.freeze

      class Plugin
        # @dynamic board
        attr_reader :board

        def initialize(board: TLRuby::Todo::Board.new)
          @board = board
        end

        def name = "todo"

        def apply(context)
          context.service("todo", board)
          context.tool(Tools::Todo.new(board))
        end
      end

      def initialize(board)
        @board = board
      end

      def name = "todo"
      def description = DESCRIPTION
      def parameters = PARAMETERS
      def changed_path(_arguments) = nil

      def prepare_arguments(arguments)
        other = LIST_NAMES.find { |name| arguments.key?(name) }
        items = arguments.fetch("items") { other && arguments[other] }
        return arguments unless items.is_a?(Array)

        asked = items.map { |item| mended(item) }
        mend_paused(arguments.except(*LIST_NAMES).merge("items" => asked))
      end

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        entries = arguments["items"] #: Array[Hash[String, LLM::json]]
        paused = arguments["paused"] #: String?
        if entries.any? { |e| e["depends_on"].is_a?(Array) && !e["depends_on"].empty? }
          nodes = entries.map.with_index do |e, idx|
            deps_raw = e["depends_on"]
            empty_deps = [] #: Array[String]
            deps = deps_raw.is_a?(Array) ? deps_raw.map(&:to_s) : empty_deps
            TLRuby::Todo::Graph::Node.new(id: (e["id"] || (idx + 1)).to_s, title: e["text"].to_s,
                                          depends_on: deps, verify: e["verify"]&.to_s)
          end
          TLRuby::Todo::Graph.validate(nodes)
        end
        notes = @board.write(entries, paused: paused)
        list = @board.list
        said = [summary(list), *notes]
        said.push("It is now:", *TLRuby::Todo.lines(list.items)) unless notes.empty? || list.items.empty?
        said << "The list is paused: do not go on until the user says so." if list.paused
        Result.text(said.join("\n"))
      rescue TLRuby::Todo::Error, TLRuby::Todo::Graph::InvalidGraph => error
        Result.text(error.message, is_error: true)
      end

      private

      # Some models answer a field that asks why with yes or no.
      def mend_paused(arguments)
        paused = arguments["paused"]
        return arguments.except("paused") unless paused
        return arguments unless paused == true

        arguments.merge("paused" => "the user asked to stop")
      end

      def mended(item)
        return item unless item.is_a?(Hash)

        other = TEXT_NAMES.find { |name| item.key?(name) }
        item = item.merge("text" => item[other]) if other && !item.key?("text")
        status = item["status"]
        status.is_a?(String) && STATUS_NAMES.key?(status) ? item.merge("status" => STATUS_NAMES.fetch(status)) : item
      end

      def summary(list)
        return "The to-do list is empty now." if list.items.empty?
        return "Saved: all items are finished." if list.finished?

        started = list.items.find { |item| item.status == "in_progress" }
        doing = started ? "in progress ##{started.id}" : "none in progress"
        "Saved: #{list.done} of #{list.total} done, #{doing}. Ids in list order: #{list.items.map(&:id).join(', ')}."
      end
    end
  end
end
