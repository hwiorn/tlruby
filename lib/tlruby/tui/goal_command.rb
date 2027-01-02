# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require "tmpdir"
require_relative "../agent/goal"
require_relative "picker"

module TLRuby
  module TUI
    # /goal <objective> | status | resume | stop: tracks a durable goal
    # checkpoint (Agent::Goal JSONL format) and drives autonomous execution.
    module GoalCommand
      DESCRIPTION = "Run, inspect, resume, or stop a durable goal"
      DEFAULT_MAX_ITERATIONS = 20
      MAX_ITERATIONS_CAP = 100

      def self.run(argument, host)
        trimmed = argument.to_s.strip
        return show_status(host) if trimmed.empty? || trimmed == "status"
        return stop_goal(host) if trimmed == "stop"
        return resume_goal(host) if trimmed == "resume"

        start_goal(trimmed, host)
      end

      def self.checkpoint_path(host)
        session = host.session
        Agent::Goal.checkpoint_path_for(
          session_id: session ? session.id : "default",
          session_path: session&.path
        )
      end

      def self.safe_id(raw) = Agent::Goal.safe_id(raw)

      def self.parse_options(text)
        max_iter = DEFAULT_MAX_ITERATIONS
        verify_cmd = nil #: String?
        rest = text.dup
        if (m = rest.match(/\A(\d+)[xX]?\s+(.+)\z/m))
          max_iter = m[1].to_i.clamp(1, MAX_ITERATIONS_CAP)
          rest = m[2].to_s
        end
        if (m = rest.match(/--max-iterations(?:=|\s+)(\d+)/))
          max_iter = m[1].to_i.clamp(1, MAX_ITERATIONS_CAP)
          rest = rest.sub(m[0].to_s, "")
        end
        if (m = rest.match(/--verify(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))/))
          verify_cmd = (m[1] || m[2] || m[3]).to_s
          rest = rest.sub(m[0].to_s, "")
        end
        [rest.strip, max_iter, verify_cmd]
      end

      def self.start_goal(text, host)
        objective, max_iter, verify_cmd = parse_options(text)
        if objective.empty?
          host.notice("Usage: /goal [N] <objective> [--max-iterations N] [--verify \"cmd\"] | status | resume | stop", :error)
          return
        end

        path = checkpoint_path(host)
        existing = last_record(path)
        if existing && existing["state"] == "running"
          return confirm_replace(existing, path, objective, max_iter, verify_cmd, host)
        end

        launch_goal(path, objective, max_iter, verify_cmd, host)
      end

      def self.confirm_replace(existing, path, objective, max_iter, verify_cmd, host)
        # Popup host methods are checked at runtime via respond_to?.
        # @type var popup_host: untyped
        popup_host = host
        unless popup_host.respond_to?(:ask_popup)
          host.notice("Goal already running (#{existing["id"]}); use /goal stop first or send a follow-up.", :note)
          return
        end

        text = "An active goal (#{existing["id"]}) is already running:\n#{existing["objective"]}\n\n" \
               "Cancel the existing goal and start the new one?"
        choices = [
          Picker::Item.new(value: true, title: "Replace", description: "Pause existing goal and start the new one"),
          Picker::Item.new(value: false, title: "Keep", description: "Keep the existing goal")
        ]
        popup_host.ask_popup("Replace active goal?", text, choices, safe: false) do |replace|
          if replace == true
            append_record(path, {
                            "id" => existing["id"].to_s,
                            "objective" => existing["objective"].to_s,
                            "state" => "paused",
                            "iteration" => existing["iteration"].to_i,
                            "spent_tokens" => existing["spent_tokens"].to_i,
                            "reason" => "replaced by new goal",
                            "max_iterations" => existing["max_iterations"],
                            "verify" => existing["verify"],
                            "at" => Time.now.utc.iso8601
                          })
            launch_goal(path, objective, max_iter, verify_cmd, host)
          else
            host.notice("Kept existing goal (#{existing["id"]}).", :note)
          end
        end
      end

      def self.launch_goal(path, objective, max_iter, verify_cmd, host)
        goal_id = "goal-#{Time.now.utc.strftime("%Y%m%d%H%M%S")}"
        append_record(path, {
                        "id" => goal_id,
                        "objective" => objective,
                        "state" => "running",
                        "iteration" => 0,
                        "spent_tokens" => 0,
                        "reason" => "started",
                        "max_iterations" => max_iter,
                        "verify" => verify_cmd,
                        "at" => Time.now.utc.iso8601
                      })

        prompt = build_prompt(objective, max_iter: max_iter, verify_cmd: verify_cmd)
        host.send_prompt(prompt)
        host.notice("Goal started (max #{max_iter} iterations): #{objective}")
      end

      def self.show_status(host)
        path = checkpoint_path(host)
        unless File.exist?(path)
          host.notice("No active goal in this session.")
          return
        end

        summary = Agent::Goal.inspect_checkpoint(path)
        objective = last_objective(path)
        lines = [
          "Goal ID: #{summary.id}",
          "Objective: #{objective}",
          "State: #{summary.state}",
          "Completed iterations: #{summary.completed_iterations}",
          "Spent tokens: #{summary.spent_tokens}"
        ]
        lines << "Last reason: #{summary.last_reason}" if summary.last_reason && !summary.last_reason.empty?
        lines << "Checkpoint: #{path}"
        host.open_popup("Goal", lines.join("\n"))
      rescue Agent::Goal::CorruptCheckpoint => error
        host.notice("Goal checkpoint error: #{error.message}", :error)
      end

      def self.resume_goal(host)
        path = checkpoint_path(host)
        unless File.exist?(path)
          host.notice("No goal checkpoint to resume.", :error)
          return
        end

        summary = Agent::Goal.inspect_checkpoint(path)
        objective = last_objective(path)
        if summary.state == :done
          host.notice("Goal #{summary.id} is already completed.")
          return
        end
        if summary.state == :running && host.running?
          host.notice("Goal #{summary.id} is already running in the current loop.")
          return
        end

        append_record(path, {
                        "id" => summary.id,
                        "objective" => objective,
                        "state" => "running",
                        "iteration" => summary.completed_iterations,
                        "spent_tokens" => summary.spent_tokens,
                        "reason" => "resumed by user",
                        "at" => Time.now.utc.iso8601
                      })
        prompt = "Resume goal (#{summary.id}, completed #{summary.completed_iterations} iterations, last reason: #{summary.last_reason}): #{objective}. Continue from current workspace state and verify before finishing."
        host.send_prompt(prompt)
        host.notice("Goal resumed: #{objective}")
      rescue Agent::Goal::CorruptCheckpoint => error
        host.notice("Goal checkpoint error: #{error.message}", :error)
      end

      def self.stop_goal(host)
        path = checkpoint_path(host)
        unless File.exist?(path)
          host.notice("No active goal to stop.")
          return
        end

        summary = Agent::Goal.inspect_checkpoint(path)
        objective = last_objective(path)
        append_record(path, {
                        "id" => summary.id,
                        "objective" => objective,
                        "state" => "paused",
                        "iteration" => summary.completed_iterations,
                        "spent_tokens" => summary.spent_tokens,
                        "reason" => "paused by user",
                        "at" => Time.now.utc.iso8601
                      })
        host.notice("Goal paused: #{summary.id}")
      rescue Agent::Goal::CorruptCheckpoint => error
        host.notice("Goal checkpoint error: #{error.message}", :error)
      end

      def self.build_prompt(objective, max_iter:, verify_cmd:)
        parts = [
          "Execute this goal autonomously until verified (max #{max_iter} iterations): #{objective}",
          "Maintain a todo list for all steps and do not stop until verification passes or you are genuinely blocked.",
          "When verified, genuinely blocked, or needing to stop the loop, call the goal tool with action \"done\", \"blocked\", or \"stop\" and a concise reason."
        ]
        parts << "Run independent verification command before completion: #{verify_cmd}" if verify_cmd
        parts.join("\n")
      end

      def self.next_continuation(host)
        path = checkpoint_path(host)
        record = last_record(path)
        return nil unless record && record["state"] == "running"

        id = record["id"].to_s
        objective = record["objective"].to_s
        iteration = record["iteration"].to_i
        max_iter = record["max_iterations"].to_i
        max_iter = DEFAULT_MAX_ITERATIONS if max_iter <= 0
        verify_cmd = record["verify"]
        verify_str = verify_cmd.is_a?(String) && !verify_cmd.empty? ? verify_cmd : nil
        spent = record["spent_tokens"].to_i

        if iteration >= max_iter
          append_record(path, {
                          "id" => id,
                          "objective" => objective,
                          "state" => "stopped",
                          "iteration" => iteration,
                          "spent_tokens" => spent,
                          "reason" => "max_iterations_reached",
                          "max_iterations" => max_iter,
                          "verify" => verify_str,
                          "at" => Time.now.utc.iso8601
                        })
          host.notice("Goal stopped after #{max_iter} iterations: #{objective}")
          return nil
        end

        next_iter = iteration + 1
        append_record(path, {
                        "id" => id,
                        "objective" => objective,
                        "state" => "running",
                        "iteration" => next_iter,
                        "spent_tokens" => spent,
                        "reason" => "auto-continue",
                        "max_iterations" => max_iter,
                        "verify" => verify_str,
                        "at" => Time.now.utc.iso8601
                      })
        parts = [
          "Continue goal (#{id}, iteration #{next_iter}/#{max_iter}): #{objective}",
          "Check your todo list, continue remaining work, and verify before finishing.",
          "If verified, genuinely blocked, or needing to stop the loop, call the goal tool with action \"done\", \"blocked\", or \"stop\" and a concise reason."
        ]
        parts << "Run independent verification command before completion: #{verify_str}" if verify_str
        parts.join("\n")
      rescue SystemCallError
        nil
      end

      def self.last_record(path) = Agent::Goal.last_record(path)

      def self.last_objective(path)
        record = last_record(path)
        record ? record["objective"].to_s : ""
      end

      def self.append_record(path, record) = Agent::Goal.append_record(path, record)

      private_class_method :start_goal, :confirm_replace, :launch_goal, :show_status, :resume_goal, :stop_goal, :safe_id, :build_prompt,
                           :last_record, :last_objective, :append_record
    end
  end
end
