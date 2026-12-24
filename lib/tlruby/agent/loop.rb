# frozen_string_literal: true

# Adapted from Pi's agent loop (packages/agent/src/agent-loop.ts and agent.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require "async/barrier"
require "async/semaphore"
require_relative "events"
require_relative "../llm/message"
require_relative "../tools/pipeline"

module TLRuby
  module Agent
    class Loop
      # The most calls that only read which run at the same time.
      READERS = 4

      # @dynamic messages
      attr_reader :messages

      # +messages+ is a conversation to go on with.
      def initialize(client:, pipeline:, model:, messages: [])
        @client = client
        @pipeline = pipeline
        @model = model
        @messages = messages.dup
        @steering = []
        @follow_ups = []
        @running = false
      end

      def steer(message)
        @steering << message
      end

      def follow_up(message)
        @follow_ups << message
      end

      def run(prompts, signal: nil, &listener)
        raise "the loop is already running; use steer or follow_up" if @running

        begin
          @running = true
          Sync { turns(prompts, signal, listener || ->(_event) {}) }
        ensure
          @running = false
        end
      end

      private

      def turns(prompts, signal, emit)
        first = @messages.size
        emit.call(Event.new(type: "agent_start"))
        emit.call(Event.new(type: "turn_start"))
        prompts.each { |prompt| add(prompt, emit) }
        pending = @steering.shift(1)
        opening = true
        loop do
          more = true
          while more || !pending.empty?
            emit.call(Event.new(type: "turn_start")) unless opening
            opening = false
            pending.each { |message| add(message, emit) }
            reply = respond(signal, emit)
            if %w[error aborted].include?(reply.stop_reason)
              emit.call(Event.new(type: "turn_end", message: reply, tool_results: []))
              return finish(first, emit)
            end

            calls = reply.content.filter_map { |block| block if block.is_a?(LLM::ToolCall) }
            results = reply.stop_reason == "length" ? refuse(calls, emit) : answer(calls, signal, emit)
            emit.call(Event.new(type: "turn_end", message: reply, tool_results: results))
            more = !calls.empty?
            pending = @steering.shift(1)
          end
          pending = @follow_ups.shift(1)
          break if pending.empty?
        end
        finish(first, emit)
      end

      def finish(first, emit)
        added = @messages.drop(first)
        emit.call(Event.new(type: "agent_end", messages: added))
        added
      end

      def respond(signal, emit)
        started = false
        if signal&.aborted?
          reply = LLM::AssistantMessage.new(model: @model, stop_reason: "aborted")
          reply.error_message = "Request was aborted"
        else
          request = LLM::Request.new(model: @model, messages: @messages.dup, tools: @pipeline.tools)
          reply = @client.stream(request) do |event|
            case event.type
            when "start"
              started = true
              emit.call(Event.new(type: "message_start", message: event.message))
            when "done", "error" then next
            else
              emit.call(Event.new(type: "message_update", message: event.message, assistant_event: event)) if started
            end
          end
        end
        emit.call(Event.new(type: "message_start", message: reply)) unless started
        @messages << reply
        emit.call(Event.new(type: "message_end", message: reply))
        reply
      end

      def add(message, emit)
        emit.call(Event.new(type: "message_start", message: message))
        @messages << message
        emit.call(Event.new(type: "message_end", message: message))
      end

      # The calls are prepared one by one, then run together. Their results join
      # the conversation in the order the model called them.
      def answer(calls, signal, emit)
        return [] if calls.empty?

        outcomes = calls.map do |call|
          started(call, emit)
          outcome = @pipeline.prepare(call, signal: signal)
          ended(call, outcome, emit) if outcome.is_a?(Tools::Result)
          outcome
        end
        results = run_together(calls, outcomes, signal, emit)
        calls.each_with_index.map do |call, index|
          message = result_message(call, results.fetch(index))
          add(message, emit)
          message
        end
      end

      # A reply cut at the token limit may carry cut arguments, so nothing runs.
      def refuse(calls, emit)
        calls.map do |call|
          started(call, emit)
          result = Tools::Result.text(
            "Tool call \"#{call.name}\" was not executed: the response hit the output token limit, so its " \
            "arguments may be truncated. Re-issue the tool call with complete arguments.", is_error: true
          )
          ended(call, result, emit)
          message = result_message(call, result)
          add(message, emit)
          message
        end
      end

      # Runs the prepared calls, each in its own task. Every event is sent from
      # here, so a listener is never called from two tasks at once.
      def run_together(calls, outcomes, signal, emit)
        results = [] #: Array[Tools::Result]
        reports = Thread::Queue.new
        readers = Async::Semaphore.new(READERS)
        barrier = Async::Barrier.new
        running = 0
        begin
          outcomes.each_with_index do |outcome, index|
            case outcome
            when Tools::Result then results[index] = outcome
            else
              running += 1
              barrier.async do
                report(outcome, index, readers, signal, reports)
              ensure
                # A nil ends a task's reports, also when the task fails.
                reports << nil
              end
            end
          end
          while running.positive?
            report = reports.pop
            unless report
              running -= 1
              next
            end

            index, result, partial = report
            call = calls.fetch(index)
            if result
              ended(call, results[index] = result, emit)
            else
              emit.call(Event.new(type: "tool_execution_update", tool_call_id: call.id, tool_name: call.name,
                                  args: call.arguments, partial_result: partial))
            end
          end
          # A task that failed has no result; this raises what it raised.
          barrier.wait
        ensure
          barrier.cancel
        end
        results
      end

      def report(prepared, index, readers, signal, reports)
        work = lambda do
          @pipeline.execute(prepared, signal: signal) { |partial| reports << [index, nil, partial] }
        end
        reports << [index, prepared.changed_path ? work.call : readers.acquire(&work), nil]
      end

      def started(call, emit)
        emit.call(Event.new(type: "tool_execution_start", tool_call_id: call.id, tool_name: call.name,
                            args: call.arguments))
      end

      def ended(call, result, emit)
        emit.call(Event.new(type: "tool_execution_end", tool_call_id: call.id, tool_name: call.name,
                            result: result, is_error: result.is_error))
      end

      def result_message(call, result)
        LLM::ToolResultMessage.new(tool_call_id: call.id, tool_name: call.name, content: result.content,
                                   is_error: result.is_error, details: result.details)
      end
    end
  end
end
