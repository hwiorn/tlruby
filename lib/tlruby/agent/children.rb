# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "budget"

module TLRuby
  module Agent
    # Root-owned child execution scheduler, lifecycle journal, cancellation and recovery.
    class Children
      class Closed < StandardError; end
      class UntrustedSession < StandardError; end
      class InvalidAssignment < StandardError; end

      VALID_ID = /\A[A-Za-z0-9._-]+\z/
      SECRET_PATTERN = /\b(?:sk-[A-Za-z0-9_-]{12,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})\b/
      MAX_ASSIGNMENT_BYTES = 32_768
      CONTROL_BYTES = /\e(?:\[[0-9;?]*[ -\/]*[@-~]|_.*?(\e\\|\x07)|\].*?(\e\\|\x07)|[PX^_].*?\e\\|.)|[\x00-\x1f\x7f]/m

      class Outcome
        # @dynamic ticket_id, state, text, reason, changed_paths, tokens
        attr_reader :ticket_id, :state, :text, :reason, :changed_paths, :tokens

        def initialize(state:, ticket_id: "", text: "", reason: nil, changed_paths: [], tokens: 0)
          @ticket_id = ticket_id
          @state = state
          @text = text
          @reason = reason
          @changed_paths = changed_paths.dup.freeze
          @tokens = tokens
        end

        def success? = @state == :completed

        def with_ticket(id, text:)
          Outcome.new(ticket_id: id, state: @state, text: text, reason: @reason,
                      changed_paths: @changed_paths, tokens: @tokens)
        end
      end

      Row = Data.define(:ticket_id, :state, :assignment, :effective_model, :thinking, :elapsed, :tokens, :reason) do
        # @implements Row
        def summary_line
          label = Children.clean_text(assignment)
          model = Children.clean_text(effective_model)
          parts = [label, model, thinking, state.to_s, "#{elapsed.round(1)}s", "#{tokens}t"]
          parts << Children.clean_text(reason.to_s) if reason
          parts.compact.join(" · ")
        end
      end

      RecoveryItem = Data.define(:ticket_id, :assignment, :state, :effective_model, :text,
                                 :changed_paths, :tokens, :reason, :in_flight_command) do
        # @implements RecoveryItem
        def uncertain_command? = !in_flight_command.nil? && !in_flight_command.empty?

        def recovery_notice
          if uncertain_command?
            "Child #{ticket_id} was interrupted during command '#{in_flight_command}'; outcome is unknown and will not be replayed."
          else
            "Child #{ticket_id} was interrupted in state #{state}; outcome is uncertain."
          end
        end
      end

      RecoveryReport = Data.define(:completed, :unfinished, :cumulative_tokens)

      class Ticket
        # @dynamic id, session_id, parent_session_id, parent_ticket_id, generation, depth, cwd
        # @dynamic assignment, effective_model, effective_thinking, model_reason, read_only
        attr_reader :id, :session_id, :parent_session_id, :parent_ticket_id, :generation, :depth, :cwd,
                    :assignment, :effective_model, :effective_thinking, :model_reason, :read_only

        def initialize(id:, session_id:, parent_session_id:, parent_ticket_id:, generation:, depth:, cwd:,
                       assignment:, effective_model:, effective_thinking:, model_reason:, read_only:)
          @id = id
          @session_id = session_id
          @parent_session_id = parent_session_id
          @parent_ticket_id = parent_ticket_id
          @generation = generation
          @depth = depth
          @cwd = cwd
          @assignment = assignment
          @effective_model = effective_model
          @effective_thinking = effective_thinking
          @model_reason = model_reason
          @read_only = read_only
          @lock = Mutex.new
          @done_cond = ConditionVariable.new
          @steer_queue = Thread::Queue.new
          @cancelled = false
          @cancel_reason = nil #: String?
          @state = :queued #: Symbol
          @outcome = nil #: Outcome?
          @started_at = nil #: Float?
          @ended_at = nil #: Float?
          @tokens = 0
        end

        def cancelled? = @lock.synchronize { @cancelled }

        def cancel!(reason = nil)
          @lock.synchronize do
            @cancelled = true
            @cancel_reason ||= reason
          end
        end

        def cancel_reason = @lock.synchronize { @cancel_reason }

        def push_steer(message)
          @steer_queue << message
        end

        def pop_steer(timeout: 0.1)
          msg = @steer_queue.pop(timeout: timeout)
          msg.is_a?(String) ? msg : nil
        end

        def state = @lock.synchronize { @state }

        def state=(value)
          @lock.synchronize { @state = value }
        end

        def outcome = @lock.synchronize { @outcome }

        def resolve!(result)
          @lock.synchronize do
            return if @outcome

            @outcome = result
            @state = result.state
            @tokens = result.tokens if result.tokens.positive?
            @ended_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            @done_cond.broadcast
          end
        end

        def wait
          @lock.synchronize do
            @done_cond.wait(@lock) until @outcome
            @outcome || Outcome.new(ticket_id: @id, state: :failed, text: "missing outcome")
          end
        end

        def started_at = @lock.synchronize { @started_at }

        def mark_started!
          @lock.synchronize { @started_at ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        end

        def elapsed
          @lock.synchronize do
            start = @started_at
            return 0.0 unless start

            finish = @ended_at || Process.clock_gettime(Process::CLOCK_MONOTONIC)
            diff = finish - start
            diff.positive? ? diff : 0.0
          end
        end

        def tokens = @lock.synchronize { @tokens }

        def tokens=(value)
          @lock.synchronize { @tokens = value }
        end
      end

      def self.clean_text(text) = text.to_s.gsub(CONTROL_BYTES, " ").gsub(/\s+/, " ").strip

      def self.open_child_journal(root_dir:, ticket_id:)
        raise UntrustedSession, "invalid ticket id: #{ticket_id}" unless ticket_id.is_a?(String) && ticket_id.match?(VALID_ID)

        dir = File.expand_path(File.join(root_dir, "children"))
        path = File.join(dir, "#{ticket_id}.jsonl")
        dir_stat = begin
          File.lstat(dir)
        rescue Errno::ENOENT
          raise UntrustedSession, "child journal missing: #{ticket_id}"
        end
        raise UntrustedSession, "symlink child journal rejected" if dir_stat.symlink?

        file_stat = begin
          File.lstat(path)
        rescue Errno::ENOENT
          raise UntrustedSession, "child journal missing: #{ticket_id}"
        end
        raise UntrustedSession, "symlink child journal rejected" if file_stat.symlink?
        raise UntrustedSession, "child journal missing: #{ticket_id}" unless file_stat.file?

        real_dir = File.realpath(dir)
        real_path = File.realpath(path)
        raise UntrustedSession, "child journal escapes root" unless real_path.start_with?("#{real_dir}/")

        entries = [] #: Array[Hash[String, LLM::json]]
        File.foreach(real_path) do |line|
          stripped = line.strip
          next if stripped.empty?

          parsed = JSON.parse(stripped)
          raise UntrustedSession, "invalid journal entry" unless parsed.is_a?(Hash)

          entries << parsed
        end
        entries
      rescue JSON::ParserError => error
        raise UntrustedSession, "corrupt child journal #{ticket_id}: #{error.message}"
      end

      def self.inspect_recovery(root_dir:, parent_session_id:, generation:)
        dir = File.join(root_dir, "children")
        return RecoveryReport.new(completed: [], unfinished: [], cumulative_tokens: 0) unless File.directory?(dir)

        completed = [] #: Array[RecoveryItem]
        unfinished = [] #: Array[RecoveryItem]
        total_tokens = 0

        Dir.glob(File.join(dir, "*.jsonl")).sort.each do |file|
          next if File.symlink?(file)

          ticket_id = File.basename(file, ".jsonl")
          entries = open_child_journal(root_dir: root_dir, ticket_id: ticket_id)
          latest = entries.last
          next unless latest
          next unless latest["parentSessionId"] == parent_session_id && latest["generation"] == generation

          state = latest["state"].to_s.to_sym
          raw_tokens = latest["tokens"]
          tokens = raw_tokens.is_a?(Integer) ? raw_tokens : raw_tokens.to_s.to_i
          total_tokens += tokens
          item = RecoveryItem.new(
            ticket_id: ticket_id,
            assignment: latest["assignment"].to_s,
            state: state,
            effective_model: latest["effectiveModel"].to_s,
            text: latest["text"].to_s,
            changed_paths: (latest["changedPaths"].is_a?(Array) ? latest["changedPaths"].map(&:to_s) : []),
            tokens: tokens,
            reason: latest["reason"]&.to_s,
            in_flight_command: latest["inFlightCommand"]&.to_s
          )
          if state == :completed
            completed << item
          elsif state == :queued || state == :running || state == :interrupted
            unfinished << item
          end
        end

        RecoveryReport.new(completed: completed, unfinished: unfinished, cumulative_tokens: total_tokens)
      end

      # @dynamic budget, root_dir
      attr_reader :budget, :root_dir

      def journal_entries(ticket_id)
        cached = @lock.synchronize { @journal_cache[ticket_id] }
        return cached.dup if cached

        loaded = Children.open_child_journal(root_dir: @root_dir, ticket_id: ticket_id)
        @lock.synchronize { (@journal_cache[ticket_id] ||= loaded).dup }
      rescue UntrustedSession
        []
      end

      # @dynamic default_model, default_model=
      attr_accessor :default_model

      def initialize(budget:, root_dir:, allowed_models: nil, default_model: "anthropic/claude-sonnet-4-5",
                     max_result_bytes: 16_384)
        @budget = budget
        @root_dir = File.expand_path(root_dir)
        @allowed_models = allowed_models
        @default_model = default_model
        @max_result_bytes = max_result_bytes
        @lock = Mutex.new
        @tickets = [] #: Array[Ticket]
        @by_id = {} #: Hash[String, Ticket]
        @closed_generations = {} #: Hash[Integer, String]
        @journal_cache = {} #: Hash[String, Array[Session::record]]
        @queued = 0
      end

      def submit(assignment:, parent_session_id:, generation:, turn:, call_ordinal:, caller_id:, runner:,
                 parent_ticket: nil, cwd: nil, requested_model: nil, requested_thinking: nil, read_only: false)
        raise InvalidAssignment, "assignment must be a non-empty string" unless assignment.is_a?(String) && !assignment.strip.empty?
        raise InvalidAssignment, "assignment exceeds maximum length" if assignment.bytesize > MAX_ASSIGNMENT_BYTES

        depth = parent_ticket ? parent_ticket.depth + 1 : 1
        effective_model, effective_thinking, model_reason = resolve_model(requested_model, requested_thinking)

        ticket = @lock.synchronize do
          raise Closed, "generation #{generation} is closed: #{@closed_generations[generation]}" if @closed_generations.key?(generation)

          @budget.record_submission(depth: depth)
          ticket_id = "#{parent_session_id}-g#{generation}-t#{turn}-c#{call_ordinal}"
          if @by_id.key?(ticket_id)
            ticket_id = "#{ticket_id}-#{@tickets.size}"
          end
          t = Ticket.new(
            id: ticket_id,
            session_id: "child-#{ticket_id}",
            parent_session_id: parent_session_id,
            parent_ticket_id: parent_ticket&.id,
            generation: generation,
            depth: depth,
            cwd: cwd || @root_dir,
            assignment: assignment,
            effective_model: effective_model,
            effective_thinking: effective_thinking,
            model_reason: model_reason,
            read_only: read_only
          )
          @tickets << t
          @by_id[ticket_id] = t
          @queued += 1
          t
        end

        journal_entry(ticket_id: ticket.id, parent_session_id: parent_session_id, generation: generation,
                      assignment: assignment, state: :queued, effective_model: effective_model)
        start_worker(ticket, runner)
        ticket
      end

      def await(ticket, yielding_ticket: nil)
        if yielding_ticket
          @budget.yield_slot { ticket.wait }
        else
          ticket.wait
        end
      end

      def await_all(tickets, yielding_ticket: nil)
        if yielding_ticket
          @budget.yield_slot { tickets.map(&:wait) }
        else
          tickets.map(&:wait)
        end
      end

      def cancel_generation(generation, reason: "cancelled")
        targets = @lock.synchronize do
          @closed_generations[generation] = reason
          @tickets.select { |t| t.generation == generation }
        end
        targets.each { |t| t.cancel!(reason) }
      end

      def stop(ticket_id, reason: "stopped")
        ids = @lock.synchronize { subtree_ids(ticket_id) }
        return false if ids.empty?

        ids.each do |id|
          t = @lock.synchronize { @by_id[id] }
          t&.cancel!(reason)
        end
        true
      end

      def cancel_all(reason: "shutdown")
        targets = @lock.synchronize do
          @closed_generations.default = reason
          @tickets.select { |t| t.outcome.nil? }
        end
        targets.each { |t| t.cancel!(reason) }
        targets.size
      end

      def steer(ticket_id, message)
        t = @lock.synchronize { @by_id[ticket_id] }
        return false unless t && !t.outcome

        t.push_steer(message)
        true
      end

      def queued_count = @lock.synchronize { @queued }

      def rows
        @lock.synchronize { @tickets.dup }.map do |t|
          out = t.outcome
          Row.new(
            ticket_id: t.id,
            state: t.state,
            assignment: t.assignment,
            effective_model: t.effective_model,
            thinking: t.effective_thinking,
            elapsed: t.elapsed,
            tokens: t.tokens,
            reason: out&.reason || t.cancel_reason
          )
        end
      end

      def journal_entry(ticket_id:, parent_session_id:, generation:, assignment:, state:, effective_model:,
                        text: "", changed_paths: [], tokens: 0, reason: nil, in_flight_command: nil)
        record = {
          "ticketId" => ticket_id,
          "parentSessionId" => parent_session_id,
          "generation" => generation,
          "assignment" => assignment,
          "state" => state.to_s,
          "effectiveModel" => effective_model,
          "text" => text,
          "changedPaths" => changed_paths,
          "tokens" => tokens,
          "reason" => reason,
          "inFlightCommand" => in_flight_command
        }.compact #: Hash[String, LLM::json]
        write_journal(ticket_id, record)
      end

      private

      def resolve_model(requested, thinking)
        allowed = @allowed_models
        if requested.nil? || requested.empty?
          [@default_model, thinking, "inherited"]
        elsif allowed.nil? || allowed.include?(requested)
          [requested, thinking, "requested"]
        else
          [@default_model, thinking, "fallback: #{requested} not allowed"]
        end
      end

      def sanitize_output(text)
        redacted = text.to_s.gsub(SECRET_PATTERN, "[REDACTED]")
        return redacted if redacted.bytesize <= @max_result_bytes

        "#{redacted.byteslice(0, @max_result_bytes)}...(truncated)"
      end

      def start_worker(ticket, runner)
        Thread.new do
          Thread.current.report_on_exception = false
          acquired = false
          begin
            if ticket.cancelled?
              @lock.synchronize { @queued -= 1 if @queued.positive? }
              stopped = Outcome.new(ticket_id: ticket.id, state: :stopped, text: "", reason: ticket.cancel_reason)
              journal_entry(ticket_id: ticket.id, parent_session_id: ticket.parent_session_id,
                            generation: ticket.generation, assignment: ticket.assignment,
                            state: :stopped, effective_model: ticket.effective_model, reason: stopped.reason)
              ticket.resolve!(stopped)
              next
            end

            @budget.acquire_slot
            acquired = true
            @lock.synchronize { @queued -= 1 if @queued.positive? }

            if ticket.cancelled?
              stopped = Outcome.new(ticket_id: ticket.id, state: :stopped, text: "", reason: ticket.cancel_reason)
              journal_entry(ticket_id: ticket.id, parent_session_id: ticket.parent_session_id,
                            generation: ticket.generation, assignment: ticket.assignment,
                            state: :stopped, effective_model: ticket.effective_model, reason: stopped.reason)
              ticket.resolve!(stopped)
              next
            end

            ticket.mark_started!
            ticket.state = :running
            journal_entry(ticket_id: ticket.id, parent_session_id: ticket.parent_session_id,
                          generation: ticket.generation, assignment: ticket.assignment,
                          state: :running, effective_model: ticket.effective_model)

            raw = runner.call(ticket)
            final = raw.with_ticket(ticket.id, text: sanitize_output(raw.text))
            @budget.add_spent_tokens(final.tokens)
            journal_entry(ticket_id: ticket.id, parent_session_id: ticket.parent_session_id,
                          generation: ticket.generation, assignment: ticket.assignment,
                          state: final.state, effective_model: ticket.effective_model,
                          text: final.text, changed_paths: final.changed_paths,
                          tokens: final.tokens, reason: final.reason)
            ticket.resolve!(final)
          rescue StandardError => error
            failed = Outcome.new(ticket_id: ticket.id, state: :failed, text: sanitize_output(error.message),
                                 reason: error.class.name)
            journal_entry(ticket_id: ticket.id, parent_session_id: ticket.parent_session_id,
                          generation: ticket.generation, assignment: ticket.assignment,
                          state: :failed, effective_model: ticket.effective_model,
                          text: failed.text, reason: failed.reason)
            ticket.resolve!(failed)
          ensure
            @budget.release_slot if acquired
          end
        end
      end

      def write_journal(ticket_id, record)
        dir = children_dir
        FileUtils.mkdir_p(dir)
        path = File.join(dir, "#{ticket_id}.jsonl")
        File.open(path, "a") { |f| f.puts(JSON.generate(record)) }
        @lock.synchronize do
          entries = @journal_cache[ticket_id]
          entries << record if entries
        end
      end

      def children_dir = File.join(@root_dir, "children")

      def subtree_ids(root_id)
        return [] unless @by_id.key?(root_id)

        result = [root_id]
        queue = [root_id]
        while (current = queue.shift)
          @tickets.each do |t|
            if t.parent_ticket_id == current && !result.include?(t.id)
              result << t.id
              queue << t.id
            end
          end
        end
        result
      end
    end
  end
end
