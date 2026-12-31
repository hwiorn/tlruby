# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "budget"
require_relative "children"

module TLRuby
  module Agent
    # Bounded goal loop with independent verification and fail-closed JSONL checkpoints.
    class Goal
      class CorruptCheckpoint < StandardError; end

      class StepResult
        # @dynamic summary, tokens
        attr_reader :summary, :tokens

        def initialize(summary:, tokens: 0)
          @summary = summary
          @tokens = tokens
        end
      end

      class Verification
        # @dynamic passed, reason, tokens
        attr_reader :passed, :reason, :tokens

        def initialize(passed:, reason:, tokens: 0)
          @passed = passed
          @reason = reason
          @tokens = tokens
        end
      end

      Outcome = Data.define(:state, :iterations, :reason, :spent_tokens)
      CheckpointSummary = Data.define(:id, :state, :completed_iterations, :spent_tokens, :last_reason)

      # @dynamic id, objective, budget
      attr_reader :id, :objective, :budget

      def self.child_verifier(children:, parent_session_id:, generation:, model:, runner:)
        lambda do |iteration, step|
          ticket = children.submit(
            assignment: "Independently verify iteration #{iteration}: #{step.summary}",
            parent_session_id: parent_session_id,
            generation: generation,
            turn: iteration,
            call_ordinal: 0,
            caller_id: "verifier-#{iteration}",
            requested_model: model,
            read_only: true,
            runner: runner
          )
          out = children.await(ticket)
          passed = out.success? && out.text.start_with?("PASS")
          Verification.new(passed: passed, reason: out.text, tokens: 0)
        end
      end

      def self.safe_id(raw)
        cleaned = raw.to_s.gsub(/[^A-Za-z0-9._-]/, "_").sub(/\A\.+/, "")
        cleaned.empty? ? "default" : cleaned
      end

      def self.checkpoint_path_for(session_id:, session_path:)
        id = safe_id(session_id)
        return File.join(File.dirname(session_path), "#{id}.goal.jsonl") if session_path && !session_path.empty?

        dir = File.join(Dir.tmpdir, "tlruby-#{Process.uid}")
        FileUtils.mkdir_p(dir, mode: 0o700)
        File.join(dir, "goal-#{id}.jsonl")
      end

      def self.last_record(path)
        return nil unless File.exist?(path)

        raw = File.readlines(path, chomp: true).reject(&:empty?).last
        return nil unless raw

        parsed = JSON.parse(raw)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError, SystemCallError
        nil
      end

      def self.append_record(path, record)
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, "a") { |f| f.puts(JSON.generate(record)) }
      end

      def self.inspect_checkpoint(path)
        raise CorruptCheckpoint, "checkpoint missing: #{path}" unless File.file?(path)

        last = nil #: Hash[String, LLM::json]?
        File.foreach(path) do |line|
          stripped = line.strip
          next if stripped.empty?

          parsed = JSON.parse(stripped)
          raise CorruptCheckpoint, "checkpoint line is not an object" unless parsed.is_a?(Hash)

          last = parsed
        end
        raise CorruptCheckpoint, "empty checkpoint" unless last

        iter_raw = last["completedIterations"]
        spent_raw = last["spentTokens"]
        CheckpointSummary.new(
          id: last["id"].to_s,
          state: last["state"].to_s.to_sym,
          completed_iterations: iter_raw.is_a?(Integer) ? iter_raw : iter_raw.to_s.to_i,
          spent_tokens: spent_raw.is_a?(Integer) ? spent_raw : spent_raw.to_s.to_i,
          last_reason: last["reason"]&.to_s
        )
      rescue JSON::ParserError => error
        raise CorruptCheckpoint, "corrupt checkpoint JSON: #{error.message}"
      end

      def self.evaluate_completion(command_passed: nil, hooks: [], verifier: nil)
        return Verification.new(passed: false, reason: "verification command failed") if command_passed == false
        hook_results = [] #: Array[Symbol]
        hooks.each do |hook|
          begin
            verdict = hook.call
            return Verification.new(passed: false, reason: "completion hook vetoed (#{verdict})") if verdict == :fail || verdict == :block
            return Verification.new(passed: false, reason: "malformed completion hook verdict: #{verdict}") unless verdict == :pass || verdict == :abstain
            hook_results << verdict
          rescue StandardError => error
            return Verification.new(passed: false, reason: "completion hook error: #{error.message}")
          end
        end
        return Verification.new(passed: true, reason: "verification command passed") if command_passed == true
        return Verification.new(passed: true, reason: "completion hooks passed") if hook_results.include?(:pass)
        return verifier.call if verifier
        Verification.new(passed: false, reason: "no independent verification evidence available")
      end

      def initialize(id:, objective:, budget:, children:, checkpoint_path:, worker:, verifier:, max_iterations: 20)
        raise ArgumentError, "max_iterations must be positive" unless max_iterations.is_a?(Integer) && max_iterations.positive?
        @id = id
        @objective = objective
        @budget = budget
        @children = children
        @checkpoint_path = checkpoint_path
        @worker = worker
        @verifier = verifier
        @max_iterations = max_iterations
      end

      def run(signal: nil, start_iteration: 0, initial_feedback: nil)
        iteration = start_iteration
        feedback = initial_feedback
        while iteration < @max_iterations
          if signal&.call
            write_checkpoint(state: :paused, iteration: iteration, reason: "paused by user")
            return Outcome.new(state: :paused, iterations: iteration, reason: "paused by user",
                               spent_tokens: @budget.spent_tokens)
          end
          if @budget.limit_met?
            write_checkpoint(state: :limit, iteration: iteration, reason: "budget limit reached")
            return Outcome.new(state: :limit, iterations: iteration, reason: "budget limit reached",
                               spent_tokens: @budget.spent_tokens)
          end

          iteration += 1
          step = @worker.call(iteration, feedback)
          @budget.add_spent_tokens(step.tokens)
          verdict = @verifier.call(iteration, step)
          @budget.add_spent_tokens(verdict.tokens)

          if verdict.passed
            write_checkpoint(state: :done, iteration: iteration, reason: verdict.reason)
            return Outcome.new(state: :done, iterations: iteration, reason: verdict.reason,
                               spent_tokens: @budget.spent_tokens)
          end

          reason = verdict.reason
          feedback = reason
          if signal&.call
            write_checkpoint(state: :paused, iteration: iteration, reason: reason)
            return Outcome.new(state: :paused, iterations: iteration, reason: reason,
                               spent_tokens: @budget.spent_tokens)
          end
          write_checkpoint(state: :running, iteration: iteration, reason: reason)
        end

        write_checkpoint(state: :limit, iteration: iteration, reason: "max iterations reached")
        Outcome.new(state: :limit, iterations: iteration, reason: "max iterations reached",
                    spent_tokens: @budget.spent_tokens)
      end

      def resume(confirmed: false, unattended: false, signal: nil)
        summary = self.class.inspect_checkpoint(@checkpoint_path)
        if summary.state == :done
          return Outcome.new(state: :done, iterations: summary.completed_iterations,
                             reason: summary.last_reason.to_s, spent_tokens: summary.spent_tokens)
        end

        unless confirmed || unattended
          return Outcome.new(state: :confirmation_required, iterations: summary.completed_iterations,
                             reason: "confirmation required before resuming goal #{@id}",
                             spent_tokens: summary.spent_tokens)
        end

        @budget.add_spent_tokens(summary.spent_tokens - @budget.spent_tokens) if @budget.spent_tokens < summary.spent_tokens
        run(signal: signal, start_iteration: summary.completed_iterations, initial_feedback: summary.last_reason)
      end

      private

      def write_checkpoint(state:, iteration:, reason:)
        FileUtils.mkdir_p(File.dirname(@checkpoint_path))
        record = {
          "id" => @id,
          "objective" => @objective,
          "state" => state.to_s,
          "completedIterations" => iteration,
          "spentTokens" => @budget.spent_tokens,
          "reason" => reason
        }
        File.open(@checkpoint_path, "a") { |f| f.puts(JSON.generate(record)) }
      end
    end
  end
end
