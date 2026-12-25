# frozen_string_literal: true

# The events, their order and their members follow Pi's JSON mode
# (packages/coding-agent/src/modes/json-event.ts, modes/print-mode.ts and
# core/agent-session.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil
# Inc. See NOTICE.

require_relative "print"

module TLRuby
  module Modes
    # `tlruby --mode json`: the session header, then each event as one JSON
    # object on a line of its own. Nothing else goes to stdout.
    #
    # tlruby's loop asks again within one run, where Pi ends the run and starts
    # another. A reader of Pi's stream counts on the latter, so each attempt is
    # written as a run of its own: agent_end with willRetry before
    # auto_retry_start, agent_start when the next attempt begins, and a failed
    # auto_retry_end after the last agent_end.
    module Json
      # Not a StandardError, so that no layer on the way takes it for a failure
      # of the request or of a tool.
      class ReaderGone < Exception # rubocop:disable Lint/InheritException
      end

      class Stream
        def initialize(out)
          @out = out
          @running = false
          @turn = false
          @waiting = false
          @cancelled = false
          @said = []
          @calls = {}
        end

        # The fiber blocks for the write, so a slow reader holds the run back.
        def write(record)
          line = Session::Entry.line(record)
          Fiber.blocking do
            @out.write(line)
            @out.flush
          end
        rescue Errno::EPIPE
          raise ReaderGone
        end

        def emit(event)
          case event.type
          when "auto_retry_start" then retry_started(event)
          when "auto_retry_end" then retry_ended(event)
          else
            return left_over(event) if @cancelled

            open_run if @waiting
            write(record(event))
            track(event)
          end
        end

        # Ends what an interrupt cut off, as an aborted run ends in Pi.
        def abort
          said = @open
          if said
            said.stop_reason = "aborted"
            said.error_message = "Request was aborted"
            emit(Agent::Event.new(type: "message_end", message: said))
          end
          @calls.to_a.each do |id, name|
            emit(Agent::Event.new(type: "tool_execution_end", tool_call_id: id, tool_name: name, is_error: true,
                                  result: Tools::Result.text("Operation aborted", is_error: true)))
          end
          return unless @running || @waiting

          end_run(@turn) if @running
          attempt = @attempt
          if attempt
            write({ type: "auto_retry_end", success: false, attempt: attempt, finalError: "Retry cancelled" })
          end
          settle(true)
        end

        private

        def retry_started(event)
          end_run(true, will_retry: true)
          write({ type: event.type, attempt: event.attempt, maxAttempts: event.max_attempts, delayMs: event.delay_ms,
                  errorMessage: event.error_message })
          @attempt = event.attempt
          @waiting = true
        end

        # A success is told where the loop says it. A failure is told after the
        # run has ended, unless it ended already, while the retry was waited for.
        def retry_ended(event)
          @attempt = nil
          record = { type: event.type, success: event.success, attempt: event.attempt,
                     finalError: event.final_error }.compact
          if event.success
            write(record)
          elsif @waiting
            write(record)
            @waiting = false
            @cancelled = true
          else
            @final = record
          end
        end

        def open_run
          @waiting = false
          [Agent::Event.new(type: "agent_start"), Agent::Event.new(type: "turn_start")].each do |event|
            write(record(event))
            track(event)
          end
        end

        # The loop still ends the turn and the run it thinks are open.
        def left_over(event)
          return unless event.type == "agent_end"

          @cancelled = false
          settle(false)
        end

        def end_run(turn, will_retry: false)
          reply = @reply
          write({ type: "turn_end", message: reply.to_h, toolResults: [] }) if turn && reply
          write({ type: "agent_end", messages: @said.map(&:to_h), willRetry: will_retry })
          @turn = false
          @running = false
        end

        def record(event)
          case event.type
          when "message_start", "message_end" then { type: event.type, message: event.message.to_h }
          when "message_update" then update(event)
          when "turn_end"
            { type: event.type, message: event.message.to_h, toolResults: event.tool_results.to_a.map(&:to_h) }
          when "agent_end" then { type: event.type, messages: @said.map(&:to_h), willRetry: false }
          when "tool_execution_start", "tool_execution_update", "tool_execution_end" then tool(event)
          when "compaction_start", "compaction_end", "summarization_retry_attempt_start"
            summary = event #: Agent::CompactionEvent
            summary.record
          when "summarization_retry_scheduled"
            { type: event.type, attempt: event.attempt, maxAttempts: event.max_attempts, delayMs: event.delay_ms,
              errorMessage: event.error_message }
          else { type: event.type }
          end
        end

        # Pi leaves the message so far out of an update, which would make the
        # stream grow with the square of the reply.
        def update(event)
          said = event.message #: LLM::AssistantMessage
          change = event.assistant_event #: LLM::Event
          inner = { type: change.type, contentIndex: change.content_index } #: Hash[Symbol, LLM::json]
          if change.type == "toolcall_start"
            call = said.content[change.content_index.to_i] #: LLM::ToolCall
            inner.merge!(id: call.id, toolName: call.name)
          end
          inner.merge!({ delta: change.delta, content: change.content, toolCall: change.tool_call&.to_h,
                         reason: change.reason }.compact)
          { type: event.type, usage: said.usage.to_h, assistantMessageEvent: inner }
        end

        def tool(event)
          fields = { type: event.type, toolCallId: event.tool_call_id, toolName: event.tool_name }
          case event.type
          when "tool_execution_start" then fields.merge(args: event.args)
          when "tool_execution_update"
            fields.merge(args: event.args, partialResult: result(event.partial_result || Tools::Result.new([])))
          else
            ended = { result: result(event.result || Tools::Result.new([])), isError: event.is_error }
            fields.merge(ended, { durationMs: event.duration_ms }.compact)
          end
        end

        def result(found) = { content: found.content.map(&:to_h), details: found.details }

        def track(event)
          said = event.message
          case event.type
          when "agent_start"
            @running = true
            @said = []
          when "turn_start" then @turn = true
          when "turn_end" then @turn = false
          when "message_start" then @open = said if said.is_a?(LLM::AssistantMessage)
          when "message_end"
            @said << said if said
            @reply = said if said.is_a?(LLM::AssistantMessage)
            @open = nil
          when "tool_execution_start" then @calls[event.tool_call_id.to_s] = event.tool_name.to_s
          when "tool_execution_end" then @calls.delete(event.tool_call_id.to_s)
          when "agent_end" then ended
          end
        end

        def ended
          final = @final
          write(final) if final
          @final = nil
          settle(@reply&.stop_reason == "aborted")
        end

        def settle(aborted)
          @running = false
          @waiting = false
          write({ type: "agent_settled", aborted: aborted })
        end
      end

      def self.run(prompts, model:, kernel:, out:, err:, limits: nil, retries: nil, setup: Print::Setup.new)
        stream = Stream.new(out)
        session = kernel.service("session") #: Session::Store
        stream.write(session.header)
        _, agent = Print.converse(prompts, model, kernel, limits || Agent::Limits.new, retries, err, setup) do |event|
          stream.emit(event)
        end
        status(agent, err)
      rescue ReaderGone
        0
      rescue SignalException => error
        begin
          stream&.abort
        rescue ReaderGone
          # Nobody reads the closing events any more.
        end
        128 + error.signo
      end

      # As in Pi, an error of the model is an event and no failure. A run that
      # tlruby stopped itself says why on stderr, as Pi has no event for that:
      # a limit, and a conversation that no longer fits, also after a summary.
      def self.status(agent, err)
        verdict = agent.verdict
        return 0 unless verdict && %i[limit blocked].include?(verdict.kind)

        reply = agent.messages.reverse_each.find { |said| said.is_a?(LLM::AssistantMessage) } #: LLM::AssistantMessage?
        said = reply if verdict.kind == :blocked && reply && %w[error aborted].include?(reply.stop_reason)
        # A limit or a bill ends the run as a failure: this mode waits for none.
        return 0 if said && !agent.paused&.limit? && !LLM::Overflow.context_overflow?(said)

        err.puts(Print.clean(verdict.reason))
        1
      end
      private_class_method :status
    end
  end
end
