# frozen_string_literal: true

require "time"
require_relative "../agent/goal"
require_relative "pipeline"

module TLRuby
  module Tools
    # Lets the agent inspect or stop the active /goal loop checkpoint when
    # the objective is verified, genuinely blocked, or should pause.
    class Goal
      DESCRIPTION = "Inspect or stop the active session /goal loop checkpoint (stop, pause, done, blocked, status)."
      SNIPPET = "Inspect or stop the active session /goal loop"
      GUIDELINES = [
        "When executing a /goal loop and the objective is verified, genuinely blocked, or needs to stop, " \
        "call goal with action \"done\", \"blocked\", or \"stop\" and a concise reason."
      ].freeze
      ACTIONS = {
        "stop" => "paused",
        "pause" => "paused",
        "done" => "done",
        "complete" => "done",
        "blocked" => "blocked"
      }.freeze
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "action" => {
            "type" => "string",
            "enum" => %w[status stop pause done complete blocked],
            "description" => "Goal checkpoint action: done/complete when verified, blocked when unable to proceed, stop/pause to halt the loop, or status to inspect."
          },
          "reason" => {
            "type" => "string",
            "description" => "Concise summary of verification evidence, blocker, or stop reason."
          }
        },
        "required" => ["action"],
        "additionalProperties" => false
      }.freeze

      class Plugin
        # @dynamic session
        attr_reader :session

        def initialize(session)
          @session = session
        end

        def name = "goal"

        def apply(context)
          context.tool(Tools::Goal.new(session))
        end
      end

      def initialize(session)
        @session = session
      end

      def name = "goal"
      def description = DESCRIPTION
      def parameters = PARAMETERS
      def changed_path(_arguments) = nil

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        action = arguments["action"].to_s.strip.downcase
        reason = arguments["reason"].to_s.strip
        path = checkpoint_path
        record = Agent::Goal.last_record(path)
        return Result.text("No active goal in this session.") unless record

        if action == "status"
          return Result.text(format_status(record, path))
        end

        next_state = ACTIONS[action]
        unless next_state
          return Result.text("Invalid goal action: #{action.inspect}. Use one of: status, stop, pause, done, complete, blocked.", is_error: true)
        end

        note = reason.empty? ? "#{next_state} by agent" : reason
        Agent::Goal.append_record(path, {
                                    "id" => record["id"].to_s,
                                    "objective" => record["objective"].to_s,
                                    "state" => next_state,
                                    "iteration" => record["iteration"].to_i,
                                    "spent_tokens" => record["spent_tokens"].to_i,
                                    "reason" => note,
                                    "max_iterations" => record["max_iterations"],
                                    "verify" => record["verify"],
                                    "at" => Time.now.utc.iso8601
                                  })
        Result.text("Goal #{record["id"]} marked #{next_state}: #{note}")
      rescue SystemCallError => error
        Result.text("Goal checkpoint error: #{error.message}", is_error: true)
      end

      private

      def checkpoint_path
        session = @session
        Agent::Goal.checkpoint_path_for(
          session_id: session ? session.id : "default",
          session_path: session&.path
        )
      end

      def format_status(record, path)
        lines = [
          "Goal ID: #{record["id"]}",
          "Objective: #{record["objective"]}",
          "State: #{record["state"]}",
          "Iteration: #{record["iteration"].to_i}/#{record["max_iterations"] || "?"}"
        ]
        reason = record["reason"].to_s
        lines << "Last reason: #{reason}" unless reason.empty?
        lines << "Checkpoint: #{path}"
        lines.join("\n")
      end
    end
  end
end
