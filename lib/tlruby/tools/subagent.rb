# frozen_string_literal: true

require_relative "pipeline"
require_relative "../agent/children"

module TLRuby
  module Tools
    # Delegates a bounded assignment to a child agent through root-owned Agent::Children.
    # Model arguments can only name assignment, optional model, thinking and read_only;
    # ancestry, cwd, limits and privileges always come from the trusted host.
    class Subagent
      DESCRIPTION = "Delegate an independent task to a subagent under the shared family budget."
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "assignment" => { "type" => "string", "description" => "Task for the subagent to complete" },
          "model" => { "type" => "string", "description" => "Optional requested provider/model" },
          "thinking" => { "type" => "string", "description" => "Optional requested thinking level" },
          "read_only" => { "type" => "boolean", "description" => "Restrict the subagent to read-only tools" }
        },
        "required" => %w[assignment]
      }.freeze

      class Plugin
        def initialize(children:, cwd:, parent_session_id:, generation:, runner:, read_only: false)
          @children = children
          @cwd = cwd
          @parent_session_id = parent_session_id
          @generation = generation
          @runner = runner
          @read_only = read_only
        end

        def name = "subagent"

        def apply(context)
          context.service("budget", @children.budget)
          context.service("children", @children)
          context.tool(Subagent.new(children: @children, cwd: @cwd, parent_session_id: @parent_session_id,
                                    generation: @generation, runner: @runner, read_only: @read_only))
        end
      end

      def initialize(children:, cwd:, parent_session_id:, generation:, runner:, read_only: false)
        @children = children
        @cwd = cwd
        @parent_session_id = parent_session_id
        @generation = generation
        @runner = runner
        @read_only = read_only
        @ordinal = 0
      end

      def name = "subagent"
      def description = DESCRIPTION
      def parameters = PARAMETERS
      def changed_path(_arguments) = nil

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        assignment = arguments["assignment"].to_s
        requested_model = arguments["model"].is_a?(String) ? arguments["model"] : nil
        requested_thinking = arguments["thinking"].is_a?(String) ? arguments["thinking"] : nil
        child_read_only = @read_only || arguments["read_only"] == true

        ordinal = @ordinal
        @ordinal += 1
        ticket = @children.submit(
          assignment: assignment,
          parent_session_id: @parent_session_id,
          generation: @generation,
          turn: 1,
          call_ordinal: ordinal,
          caller_id: "subagent-#{ordinal}",
          cwd: @cwd,
          requested_model: requested_model,
          requested_thinking: requested_thinking,
          read_only: child_read_only,
          runner: @runner
        )
        outcome = @children.await(ticket)
        Result.text(outcome.text, is_error: !outcome.success?)
      rescue StandardError => error
        Result.text(error.message, is_error: true)
      end
    end
  end
end
