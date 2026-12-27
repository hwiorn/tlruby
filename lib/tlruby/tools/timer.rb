# frozen_string_literal: true

require_relative "pipeline"
require_relative "../session/timers"

module TLRuby
  module Tools
    class Timer
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "seconds" => { "type" => "number", "description" => "Positive delay in seconds" },
          "task" => { "type" => "string", "description" => "What to do when the timer fires" }
        },
        "required" => %w[seconds task], "additionalProperties" => false
      }.freeze #: Hash[String, LLM::json]

      class Plugin
        def name = "timer"

        def apply(context)
          require_relative "../tasks"
          tasks = Tasks.new
          context.service("tasks", tasks)
          context.on_dispose { tasks.close }
          context.tool(Timer.new(tasks))
        end
      end

      def initialize(tasks)
        @tasks = tasks
      end

      def name = "timer"
      def description = "Wake this conversation once after a delay, with the task to continue."
      def parameters = PARAMETERS
      def changed_path(_arguments) = nil

      # Reject strings, booleans and null extras before generic tool coercion.
      def prepare_arguments(arguments)
        validate(arguments)
        arguments
      end

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        seconds, task = validate(arguments)
        number = @tasks.schedule(seconds, task)
        Result.text("Task ##{number}: timer due in #{seconds} seconds.")
      rescue Session::Error => error
        Result.text("Could not save timer: #{error.message}", is_error: true)
      end

      private

      def validate(arguments)
        seconds = arguments["seconds"]
        task = arguments["task"]
        unless (seconds.is_a?(Integer) || seconds.is_a?(Float)) && seconds.finite? &&
               seconds >= 0.000000001 && seconds <= 253402300799 - Time.now.to_i
          raise Arguments::Invalid, "Timer seconds must be positive and fit a UTC deadline."
        end
        unless task.is_a?(String) && task.match?(/[^[:space:]]/)
          raise Arguments::Invalid, "Timer task must be nonempty text."
        end
        raise Arguments::Invalid, "Unexpected timer argument; recurrence is not supported." unless arguments.size == 2

        [seconds, task]
      end
    end
  end
end
