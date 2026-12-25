# frozen_string_literal: true

# Adapted from Pi's agent loop (packages/agent/src/agent-loop.ts and agent.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require "async/barrier"
require "async/semaphore"
require_relative "cancel"
require_relative "controller"
require_relative "events"
require_relative "../llm/limit"
require_relative "../llm/message"
require_relative "../llm/overflow"
require_relative "../llm/prefix_guard"
require_relative "../llm/retry"
require_relative "../tools/pipeline"

module TLRuby
  module Agent
    class Loop
      # After this many usage limits without an answer, waiting is given up.
      STALLS = 3

      # The most calls that only read which run at the same time.
      READERS = 4

      # The signal the tools of a run watch: the caller's, or the run's time
      # being up.
      class Deadline
        def initialize(signal, &overdue)
          @signal = signal
          @overdue = overdue
        end

        def aborted? = @signal&.aborted? == true || @overdue.call
      end

      # @dynamic messages, spent, verdict
      attr_reader :messages
      # The tokens of every reply this loop has had.
      attr_reader :spent
      # The verdict on the latest turn.
      attr_reader :verdict

      # The Pause the last run stopped with, or nil.
      # @dynamic paused
      attr_reader :paused

      # Where a loop built without one waits for usage limits from now on.
      # @dynamic gate=
      attr_writer :gate

      # +messages+ is a conversation to go on with. +controller+ decides after
      # each turn, +record+ keeps what it decided, +guard+ watches the start of
      # the requests and +notice+ is told what the user should know of it.
      # +retries+ decides when a failed reply is asked for again.
      # +spec+ is what the model catalog says of the model, and +context_window+
      # its window when there is no spec; without either only an overflow the
      # server reports is seen. +on_overflow+ is
      # told of the reply that showed one, which is where compaction will go.
      # +gate+ is where a usage limit is waited out; without one the run stops
      # there. +keep_pause+ is given the Pause of a run that stops or waits for
      # its provider or another error, and nil when the user gives the wait up.
      def initialize(client:, pipeline:, model:, messages: [], controller: Controller.new,
                     guard: LLM::PrefixGuard.new, record: nil, notice: nil, system_prompt: nil, thinking: nil,
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                     retries: LLM::Retry.new, context_window: nil, on_overflow: nil, spec: nil,
                     gate: nil, keep_pause: nil)
        @client = client
        @pipeline = pipeline
        @model = model
        @system_prompt = system_prompt
        @thinking = thinking
        @messages = messages.dup
        @controller = controller
        @guard = guard
        @record = record
        @notice = notice
        @clock = clock
        @retries = retries
        @spec = spec
        @context_window = context_window || spec&.context_window
        # The tokens of the conversation as the last reply told them.
        @sent = nil
        @on_overflow = on_overflow
        @gate = gate
        @keep_pause = keep_pause
        # What can end a wait early, counted so that a wait sees what is new.
        @model_changes = 0
        @steered = 0
        @declined = false
        # The limits met in a row without an answer in between.
        @stalls = 0
        @spent = Usage::Tally.new
        @steering = []
        @follow_ups = []
        @running = false
        # Set from the start of a turn until its verdict is in.
        @open = false
      end

      # Another model, from the next request on. What is being asked for now is
      # answered by the model it went to.
      def change(client:, model:, thinking:, spec: nil, system_prompt: @system_prompt)
        @system_prompt = system_prompt
        @client = client
        @model = model
        @thinking = thinking
        @spec = spec
        @context_window = spec&.context_window
        # The cache holds nothing of this model, which is no news.
        @guard = LLM::PrefixGuard.new
        @model_changes += 1
      end

      # Gives up the wait for a usage limit, as Esc does: the run ends cancelled
      # and the pause is forgotten. Aborting the signal alone, as on quit, ends
      # the wait and keeps the pause.
      def decline
        @declined = true
      end

      # A message while a limit is waited out goes out at once, after what was
      # stopped.
      def steer(message)
        @steered += 1
        @steering << message
      end

      def follow_up(message)
        @follow_ups << message
      end

      # Gives back the steering messages no request has carried.
      def unqueue = @steering.slice!(0, @steering.size).to_a

      # Takes +messages+ into the conversation between two runs, as what a shell
      # line of the user gave.
      def remember(messages)
        raise "the loop is running; what it is told comes after the run" if @running

        @messages.concat(messages)
      end

      # +not_before+ is the reset time of the pause a reopened session goes on
      # from: it is waited for before the first request.
      def run(prompts, signal: nil, not_before: nil, &listener)
        raise "the loop is already running; use steer or follow_up" if @running

        begin
          @running = true
          @paused = nil
          @declined = false
          @stalls = 0
          Sync { turns(prompts, signal, not_before, listener || ->(_event) {}) }
        rescue StandardError => error
          break_off(:blocked, "the run failed: #{error.message}")
          raise
        ensure
          # An interrupt or a stopped task is no StandardError.
          break_off(:cancelled, "the run was interrupted")
          @running = false
        end
      end

      private

      def turns(prompts, signal, not_before, emit)
        first = @messages.size
        @started ||= @clock.call
        emit.call(Event.new(type: "agent_start"))
        refused = @controller.admit(spent: @spent, seconds: elapsed) unless signal&.aborted?
        if !refused && not_before && @gate
          announce_wait(not_before, emit)
          refused = await(not_before, @model_changes, signal, emit)
        end
        if refused
          conclude(refused)
          return finish(first, emit)
        end

        emit.call(Event.new(type: "turn_start"))
        prompts.each { |prompt| add(prompt, emit) }
        pending = @steering.shift(1)
        opening = true
        loop do
          more = true
          while more || !pending.empty?
            emit.call(Event.new(type: "turn_start")) unless opening
            @open = true
            prompted = opening ? !prompts.empty? : !pending.empty?
            opening = false
            pending.each { |message| add(message, emit) }
            reply, stopped = settle(signal, emit)
            stopped ||= overflow(reply)
            if stopped || %w[error aborted].include?(reply.stop_reason)
              emit.call(Event.new(type: "turn_end", message: reply, tool_results: []))
              stopped ? conclude(stopped) : judge(reply, [], signal, prompted: prompted, queued: false)
              return finish(first, emit)
            end

            calls = reply.content.filter_map { |block| block if block.is_a?(LLM::ToolCall) }
            results = reply.stop_reason == "length" ? refuse(calls, emit) : answer(calls, signal, emit)
            said = calls.each_with_index.map { |call, index| said_of(call, results.fetch(index)) }
            warning = @controller.warning(Turn.new(calls: said, prompted: prompted))
            delivered = deliver(calls, results, warning, emit)
            emit.call(Event.new(type: "turn_end", message: reply, tool_results: delivered))
            more = !calls.empty?
            # A cancelled run sends nothing more, so what waits stays queued.
            pending = signal&.aborted? ? [] : @steering.shift(1)
            queued = !pending.empty? || !@follow_ups.empty?
            next unless judge(reply, said, signal, prompted: prompted, queued: queued).stops?

            # What waits stays queued for a later run.
            @steering.unshift(*pending)
            return finish(first, emit)
          end
          pending = @follow_ups.shift(1)
          break if pending.empty?
        end
        finish(first, emit)
      end

      def elapsed = @clock.call - @started.to_f

      # Has the controller decide on the turn that ended and records it.
      def judge(reply, said, signal, prompted:, queued:)
        turn = Turn.new(stop_reason: reply.stop_reason, error_message: reply.error_message, calls: said,
                        queued: queued, cancelled: signal&.aborted? == true, prompted: prompted, spent: @spent,
                        seconds: elapsed)
        conclude(@controller.decide(turn))
      end

      # A verdict that cannot be recorded never counts as done.
      def conclude(verdict)
        @open = false
        data = verdict.to_h.merge("usage" => @spent.to_h, "limits" => @controller.limits.to_h,
                                  "prefix" => @guard.fingerprint).compact
        @record&.call(data)
        @verdict = verdict
      rescue StandardError => error
        @verdict = Verdict.new(:blocked, "the verdict \"#{verdict.kind}: #{verdict.reason}\" could not be " \
                                         "recorded: #{error.message}")
      end

      def break_off(kind, reason)
        conclude(Verdict.new(kind, reason)) if @open
      end

      def tell(notice)
        @notice&.call(notice) if notice
      end

      def finish(first, emit)
        added = @messages.drop(first)
        emit.call(Event.new(type: "agent_end", messages: added))
        added
      end

      def respond(retries, signal, emit)
        started = false
        client = @client
        if signal&.aborted?
          reply = aborted(client.blank(@model))
        else
          request = LLM::Request.new(model: @model, messages: @messages.dup, tools: @pipeline.tools,
                                     spec: @spec, max_tokens: output_limit,
                                     system_prompt: @system_prompt, thinking: @thinking,
                                     on_payload: ->(payload) { tell(@guard.sent(payload)) },
                                     signal: deadline(signal), retries: retries)
          reply = ask(client, request, signal) do |event|
            case event.type
            when "start"
              started = true
              emit.call(Event.new(type: "message_start", message: event.message))
            when "done", "error" then next
            else
              emit.call(Event.new(type: "message_update", message: event.message, assistant_event: event)) if started
            end
          end
          account(request, reply)
        end
        emit.call(Event.new(type: "message_start", message: reply)) unless started
        @messages << reply
        emit.call(Event.new(type: "message_end", message: reply))
        reply
      end

      # Asks the model. Under a Cancel the request runs in a task of its own,
      # which a cancel stops wherever it waits; what had arrived of the reply is
      # kept. What the request raises reaches the caller as it was.
      def ask(client, request, signal, &block)
        case signal
        when Cancel then stoppable(client, request, signal, &block)
        else client.stream(request, &block)
        end
      end

      # The model's output limit, less what the conversation leaves of its
      # window.
      def output_limit
        spec = @spec
        spec ? spec.output_limit(nil, input_tokens: @sent) : LLM::Request::MAX_TOKENS
      end

      def stoppable(client, request, cancel, &block)
        partial = nil #: LLM::AssistantMessage?
        asking = Async do
          reply = client.stream(request) do |event|
            partial = event.message
            block.call(event)
          end
          [reply, nil]
        rescue StandardError => error
          [nil, error]
        end
        forget = cancel.on_abort { asking.stop }
        begin
          reply, failure = asking.wait
          raise failure if failure

          reply || aborted(partial || client.blank(request.model))
        ensure
          forget.call
        end
      end

      def aborted(reply)
        reply.stop_reason = "aborted"
        reply.error_message = "Request was aborted"
        reply
      end

      # The signal of a request, a tool or a wait: the caller's, or the run's
      # time being up.
      def deadline(signal) = Deadline.new(signal) { @controller.overdue?(elapsed) }

      # A reply, asked for again while the retry rules allow it and after the
      # usage limits it met, with the verdict of what forbids one more request.
      # All the attempts are one turn, so a retried failure is never taken for
      # the end of a run.
      def settle(signal, emit)
        # The retries made, the client's resends among them, and the number of
        # the last one announced.
        tried = 0
        announced = 0
        since = nil #: Float?
        loop do
          model = @model_changes
          retries = @retries.allowing(@retries.settings.max_retries - tried)
          reply = respond(retries, signal, emit)
          tried += retries.resent
          since ||= @retries.time if reply.stop_reason == "error"
          step = @retries.step(reply, tried + 1, context_window: @context_window, since: since) unless signal&.aborted?
          met = step&.limit
          if met
            retried(reply, announced, emit)
            stopped = hold(reply, met, model, signal, emit)
            return [reply, stopped] if stopped

            tried = announced = 0
            since = nil
            next
          end
          delay = step&.delay_ms
          return settled(reply, announced, signal, emit) unless delay

          limit = @controller.admit(spent: @spent, seconds: elapsed)
          return retried(reply, announced, emit, limit: limit) if limit

          announced = tried += 1
          announce(reply, announced, delay, emit)
          waited = @retries.wait(delay, deadline(signal))
          limit = @controller.admit(spent: @spent, seconds: elapsed) unless signal&.aborted?
          return retried(reply, announced, emit, limit: limit, cancelled: !waited) if limit || !waited
        end
      end

      # The last reply of a turn. An error that stands is kept as a pause, so
      # that the session can be gone on with; what the user stopped, or what
      # does not fit the model, is not.
      def settled(reply, announced, signal, emit)
        if reply.stop_reason != "error"
          @stalls = 0
          @paused = nil
        elsif !signal&.aborted? && !LLM::Overflow.context_overflow?(reply, context_window: @context_window)
          keep(standing(reply, announced))
        end
        retried(reply, announced, emit)
      end

      # The pause an error that stands leaves. A request that can never work
      # when sent again leaves none, and takes back an earlier one.
      def standing(reply, announced)
        kind = LLM::Limit.of(reply.error_message.to_s, reply.failure).kind
        return if kind == :fatal

        why = announced.positive? && kind == :temporary ? "retries" : "error"
        LLM::Pause.new(why: why, message: reply.error_message.to_s)
      end

      # A usage limit or a bill. Waits for a limit with a known end and returns
      # nil to ask again; returns the verdict when the run ends here.
      def hold(reply, met, model, signal, emit)
        @stalls += 1
        pause = LLM::Pause.new(why: met.kind == :billing ? "billing" : "usage_limit",
                               message: reply.error_message.to_s, resets_at: met.resets_at)
        resets_at = pause.resets_at
        return stop_for(pause) unless resets_at && waits?(model)

        @messages.pop
        announce_wait(resets_at, emit, reply)
        keep(pause)
        steered = @steered
        stopped = await(resets_at, model, signal, emit)
        @steering.shift(1).each { |message| add(message, emit) } if !stopped && @steered != steered
        stopped
      end

      # A third limit without progress is not waited for, unless the model it
      # was met with is no longer the one in use.
      def waits?(model)
        !!@gate && @retries.settings.enabled && (@stalls < STALLS || @model_changes != model)
      end

      def stop_for(pause)
        keep(pause)
        again = "Stopped after #{STALLS} usage limits in a row without progress. " if @stalls >= STALLS
        Verdict.new(:blocked, "#{again}#{pause.notice(now: @retries.now)}\n#{pause.message}")
      end

      def keep(pause)
        @paused = pause
        @keep_pause&.call(pause)
      end

      # Who keeps the session takes the failed +reply+ out of it on this event,
      # as for a retry. There is none before the first request.
      def announce_wait(resets_at, emit, reply = nil)
        emit.call(Event.new(type: "limit_wait_start", message: reply, resets_at: resets_at,
                            error_message: reply&.error_message))
      end

      # Waits until +resets_at+. Another model than the one of +model+, a new
      # message or a decline end the wait early. Returns the verdict that ends
      # the run, or nil to go on.
      def await(resets_at, model, signal, emit)
        steered = @steered
        changed = -> { @model_changes != model || @steered != steered }
        @gate&.wait(resets_at, deadline(signal)) { @declined || changed.call }
        keep(nil) if @declined
        stopped = if @declined || signal&.aborted?
                    Verdict.new(:cancelled, "the run was cancelled")
                  else
                    @controller.admit(spent: @spent, seconds: elapsed)
                  end
        # The user did something about it, so the count of limits starts again.
        @stalls = 0 if !stopped && changed.call
        emit.call(Event.new(type: "limit_wait_end", success: !stopped))
        stopped
      end

      # As in Pi, the failed reply leaves what the model sees. Who keeps the
      # session records that on this event.
      def announce(reply, attempt, delay_ms, emit)
        @messages.pop
        emit.call(Event.new(type: "auto_retry_start", attempt: attempt, max_attempts: @retries.settings.max_retries,
                            delay_ms: delay_ms, error_message: reply.error_message))
      end

      # Says how the retries of a reply ended, if there were any.
      def retried(reply, attempt, emit, limit: nil, cancelled: false)
        if attempt.positive?
          failed = !limit.nil? || cancelled || %w[error aborted].include?(reply.stop_reason)
          why = limit&.reason || (cancelled ? "Retry cancelled" : reply.error_message)
          emit.call(Event.new(type: "auto_retry_end", success: !failed, attempt: attempt,
                              final_error: (why if failed)))
        end
        [reply, limit]
      end

      # Ends the run over a conversation the model cannot take. Compacting it
      # and asking again comes with stage 2.
      def overflow(reply)
        return unless LLM::Overflow.context_overflow?(reply, context_window: @context_window)

        @on_overflow&.call(reply)
        told = reply.error_message ||
               "#{reply.usage.input + reply.usage.cache_read} tokens sent, over the window of #{@context_window}"
        Verdict.new(:blocked, "the conversation is too long for the model's context window, " \
                                          "and tlruby cannot compact it yet: #{told}")
      end

      # Before the reply is recorded, so an estimate is saved with it. A request
      # that failed without answering cost nothing that can be known.
      def account(request, reply)
        reported = Usage.reported?(reply.usage)
        failed = %w[error aborted].include?(reply.stop_reason)
        Usage.estimate!(request, reply) unless reported || (failed && reply.content.empty?)
        reply.usage.cost = request.spec&.cost_of(reply.usage)
        @spent.add(reply.usage)
        usage = reply.usage
        @sent = usage.input + usage.cache_read + usage.cache_write + usage.output if reported
        tell(@guard.answered(reply.usage)) if reported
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

        limited = deadline(signal)
        outcomes = calls.map do |call|
          started(call, emit)
          outcome = @pipeline.prepare(call, signal: limited)
          ended(call, outcome, emit) if outcome.is_a?(Tools::Result)
          outcome
        end
        run_together(calls, outcomes, limited, emit)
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
          result
        end
      end

      # Adds the results to the conversation. A warning goes into the last one
      # before that is ever sent, so nothing sent before changes.
      def deliver(calls, results, warning, emit)
        calls.each_with_index.map do |call, index|
          message = result_message(call, results.fetch(index), (warning if index == calls.size - 1))
          add(message, emit)
          message
        end
      end

      # The call as the controller compares it. The name of the file a long
      # output was saved to is new every time, so it is left out.
      def said_of(call, result)
        output = result.content.map do |block|
          block.is_a?(LLM::Text) ? block.text : "#{block.mime_type}:#{block.data}"
        end.join
        saved = result.details[:fullOutputPath]
        output = output.gsub(saved.to_s, "") if saved
        Turn::Call.new(name: call.name, arguments: call.arguments, output: output, error: result.is_error)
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

            index, result, partial, duration = report
            call = calls.fetch(index)
            if result
              ended(call, results[index] = result, emit, duration)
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
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
          result = @pipeline.execute(prepared, signal: signal) { |partial| reports << [index, nil, partial] }
          [result, Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started]
        end
        result, duration = prepared.changed_path ? work.call : readers.acquire(&work)
        reports << [index, result, nil, duration]
      end

      def started(call, emit)
        emit.call(Event.new(type: "tool_execution_start", tool_call_id: call.id, tool_name: call.name,
                            args: call.arguments))
      end

      def ended(call, result, emit, duration = nil)
        emit.call(Event.new(type: "tool_execution_end", tool_call_id: call.id, tool_name: call.name,
                            result: result, is_error: result.is_error, duration_ms: duration))
      end

      def result_message(call, result, warning)
        content = result.content
        content = [*content, LLM::Text.new(warning)] if warning
        LLM::ToolResultMessage.new(tool_call_id: call.id, tool_name: call.name, content: content,
                                   is_error: result.is_error, details: result.details)
      end
    end
  end
end
