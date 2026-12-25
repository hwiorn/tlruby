# frozen_string_literal: true

# Adapted from Pi's agent loop (packages/agent/src/agent-loop.ts and agent.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require "async/barrier"
require "async/semaphore"
require_relative "cancel"
require_relative "controller"
require_relative "events"
require_relative "../llm/message"
require_relative "compactor"
require_relative "todo_guard"
require_relative "../llm/overflow"
require_relative "../llm/prefix_guard"
require_relative "../llm/retry"
require_relative "../tools/pipeline"

module TLRuby
  module Agent
    class Loop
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
      # Why the loop itself ended the last run: a full window or a stuck to-do
      # list, which no reply of the model's says. Nil otherwise.
      # @dynamic halt
      attr_reader :halt

      # +messages+ is a conversation to go on with. +controller+ decides after
      # each turn, +record+ keeps what it decided, +guard+ watches the start of
      # the requests and +notice+ is told what the user should know of it.
      # +retries+ decides when a failed reply is asked for again.
      # +spec+ is what the model catalog says of the model, and +context_window+
      # its window when there is no spec; without either only an overflow the
      # server reports is seen. +compactor+ summarizes the conversation when it
      # no longer fits, and +on_overflow+ is told of a reply that did not fit
      # and ends the run. +todo+ keeps a run going while to-do items are open.
      def initialize(client:, pipeline:, model:, messages: [], controller: Controller.new,
                     guard: LLM::PrefixGuard.new, record: nil, notice: nil, system_prompt: nil, thinking: nil,
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                     retries: LLM::Retry.new, context_window: nil, on_overflow: nil, spec: nil, compactor: nil,
                     todo: nil)
        @todo = todo
        @compactor = compactor
        # Where in the messages those of the run begin, after those of it that
        # a summary replaced.
        @first = messages.size
        @replaced = [] #: Array[LLM::message]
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
      end

      def steer(message)
        @steering << message
      end

      def follow_up(message)
        @follow_ups << message
      end

      # What the last run added to the conversation, also what a summary of it
      # has since replaced.
      def run_messages = [*@replaced, *@messages.drop(@first)]

      # Summarizes now, between runs, as /compact asks. What the summary came
      # to, or nil when there is nothing to summarize.
      def compact(instructions = nil, signal: Cancel.new, &listener)
        raise "the loop is running; a summary comes after the run" if @running

        compactor = @compactor or return
        result = compactor.summarize(context, reason: "manual", signal: signal, instructions: instructions,
                                              queued: waiting, &listener)
        adopt(result) if result
        result
      end

      # Gives back the steering messages no request has carried.
      def unqueue = @steering.slice!(0, @steering.size).to_a

      # Takes +messages+ into the conversation between two runs, as what a shell
      # line of the user gave.
      def remember(messages)
        raise "the loop is running; what it is told comes after the run" if @running

        @messages.concat(messages)
      end

      def run(prompts, signal: nil, &listener)
        raise "the loop is already running; use steer or follow_up" if @running

        begin
          @running = true
          Sync { turns(prompts, signal, listener || ->(_event) {}) }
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

      def turns(prompts, signal, emit)
        @first = @messages.size
        @replaced = []
        @halt = nil
        @started ||= @clock.call
        emit.call(Event.new(type: "agent_start"))
        refused = @controller.admit(spent: @spent, seconds: elapsed) unless signal&.aborted?
        if refused
          conclude(refused)
          return finish(emit)
        end

        emit.call(Event.new(type: "turn_start"))
        prompts.each { |prompt| add(prompt, emit) }
        # A new message is sent even when a summary for it freed too little.
        tell(make_room(signal, emit))
        pending = @steering.shift(1)
        opening = true
        loop do
          more = true
          while more || !pending.empty?
            emit.call(Event.new(type: "turn_start")) unless opening
            @open = true
            prompted = opening ? !prompts.empty? : pending.any? { |message| !message.is_a?(Todo::Notice) }
            opening = false
            pending.each { |message| add(message, emit) }
            tell_news(emit)
            reply, stopped = settle_within_window(signal, emit)
            if stopped || %w[error aborted].include?(reply.stop_reason)
              emit.call(Event.new(type: "turn_end", message: reply, tool_results: []))
              stopped ? conclude(stopped) : judge(reply, [], signal, prompted: prompted, queued: false)
              return finish(emit)
            end

            calls = reply.content.filter_map { |block| block if block.is_a?(LLM::ToolCall) }
            results = reply.stop_reason == "length" ? refuse(calls, emit) : answer(calls, signal, emit)
            said = calls.each_with_index.map { |call, index| said_of(call, results.fetch(index)) }
            @todo&.observe(said)
            warning = @controller.warning(Turn.new(calls: said, prompted: prompted))
            delivered = deliver(calls, results, warning, emit)
            emit.call(Event.new(type: "turn_end", message: reply, tool_results: delivered))
            more = !calls.empty?
            # A cancelled run sends nothing more, so what waits stays queued.
            pending = signal&.aborted? ? [] : @steering.shift(1)
            queued = !pending.empty? || !@follow_ups.empty?
            if judge(reply, said, signal, prompted: prompted, queued: queued).stops?
              # What waits stays queued for a later run.
              @steering.unshift(*pending)
              return finish(emit)
            end

            full = make_room(signal, emit) or next
            # What the user queued is sent; the run does not go on by itself.
            if more && pending.empty?
              conclude(Verdict.new(:blocked, @halt = full))
              return finish(emit)
            end
            tell(full)
          end
          pending = @follow_ups.shift(1)
          pending = go_on(signal) if pending.empty?
          break if pending.empty?
        end
        finish(emit)
      end

      # What the user changed in the to-do list, told with the next request.
      def tell_news(emit)
        news = @todo&.news
        add(news, emit) if news
      end

      # When the model has stopped and nothing waits to be sent: the reminder
      # that keeps the run going, when to-do items are open.
      def go_on(signal)
        guard = @todo
        reply = @messages.reverse_each.find { |said| said.is_a?(LLM::AssistantMessage) } #: LLM::AssistantMessage?
        # A run that no summary makes room for does not go on by itself.
        return [] unless guard && reply && !@compactor&.halted?

        decision = guard.after(reply, cancelled: signal&.aborted? == true,
                                      refused: @controller.admit(spent: @spent, seconds: elapsed))
        message = decision.message
        if message
          tell(decision.verdict.reason)
          return [message]
        end
        conclude(decision.verdict) if decision.verdict.stops?
        @halt = decision.verdict.reason if guard.blocked
        []
      end

      # What a request now carries, for the summaries.
      def context
        Compactor::Context.new(client: @client, model: @model, system_prompt: @system_prompt, tools: @pipeline.tools,
                               thinking: @thinking, spec: @spec, window: @context_window, retries: @retries,
                               open: @todo&.board&.list&.remaining.to_s)
      end

      # The texts of the messages that wait to be sent.
      def waiting
        [*@steering, *@follow_ups].map do |message|
          content = message.content
          next content if content.is_a?(String)

          content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join
        end
      end

      # Summarizes when the window is filled. Returns why nothing more is to go
      # on by itself, when a summary freed too little.
      def make_room(signal, emit)
        compactor = @compactor or return
        # A run that is over asks for nothing more.
        return if signal&.aborted? || @controller.admit(spent: @spent, seconds: elapsed)

        result, why = compactor.make_room(context, signal: cancel_of(signal), queued: waiting) do |event|
          emit.call(event)
        end
        adopt(result) if result
        why
      end

      def cancel_of(signal)
        case signal
        when Cancel then signal
        else Cancel.new
        end
      end

      # Counts what a summary cost, and takes up what it left of the
      # conversation.
      def adopt(result)
        @spent.add(result.usage)
        compactor = @compactor
        return unless compactor && result.status == :compacted

        @replaced.concat(@messages.drop(@first))
        @messages = compactor.messages
        @first = @messages.size
        @sent = nil
        @guard.summarized
      end

      # The reply of a turn, asked for once more after a summary when it did not
      # fit the model.
      def settle_within_window(signal, emit)
        loop do
          reply, stopped = settle(signal, emit)
          return [reply, stopped] if stopped

          fitted = overflow(reply, signal, emit)
          next if fitted == :retry

          verdict = fitted #: Verdict?
          return [reply, verdict]
        end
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

      def finish(emit)
        added = run_messages
        emit.call(Event.new(type: "agent_end", messages: added))
        added
      end

      def respond(signal, emit)
        started = false
        client = @client
        if signal&.aborted?
          reply = aborted(client.blank(@model))
        else
          request = LLM::Request.new(model: @model, messages: @messages.dup, tools: @pipeline.tools,
                                     spec: @spec, max_tokens: output_limit,
                                     system_prompt: @system_prompt, thinking: @thinking,
                                     on_payload: ->(payload) { tell(@guard.sent(payload)) },
                                     signal: deadline(signal), retries: @retries)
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

      # A reply, asked for again while the retry rules allow it, with the
      # verdict of a limit that forbids one more request. All the attempts are
      # one turn, so a retried failure is never taken for the end of a run.
      def settle(signal, emit)
        attempt = 0
        loop do
          reply = respond(signal, emit)
          delay = @retries.delay_ms(reply, attempt + 1, context_window: @context_window) unless signal&.aborted?
          return retried(reply, attempt, emit) unless delay

          limit = @controller.admit(spent: @spent, seconds: elapsed)
          return retried(reply, attempt, emit, limit: limit) if limit

          attempt += 1
          announce(reply, attempt, delay, emit)
          waited = @retries.wait(delay, deadline(signal))
          limit = @controller.admit(spent: @spent, seconds: elapsed) unless signal&.aborted?
          return retried(reply, attempt, emit, limit: limit, cancelled: !waited) if limit || !waited
        end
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

      # What a reply that did not fit the model comes to: :retry after a summary,
      # the verdict that ends the run, or nil when the reply stands.
      def overflow(reply, signal, emit)
        # A reply cut short that made calls is answered as before: the model is
        # told that they were not run, and no retry is used up.
        return if reply.stop_reason == "length" && reply.content.any?(LLM::ToolCall)

        compactor = @compactor
        action = compactor&.check(reply, context)
        return recover(reply, signal, emit) if action == :retry && compactor&.possible?(context)
        # A reply that stands is summarized after its turn.
        return if action == :compact
        return unless LLM::Overflow.context_overflow?(reply, context_window: @context_window)

        why = case action
              when :give_up then "also after a summary"
              when :retry then "and there is nothing to summarize"
              else "and it is not summarized on its own"
              end
        too_long(reply, why)
      end

      # Takes the reply that did not fit out of the conversation and summarizes
      # it, to ask once more.
      def recover(reply, signal, emit)
        compactor = @compactor or return
        @messages.pop
        compactor.omit_failed_reply
        result = compactor.summarize(context, reason: "overflow", signal: cancel_of(signal), queued: waiting,
                                              will_retry: true) { |event| emit.call(event) }
        adopt(result) if result
        return Verdict.new(:cancelled, "the run was cancelled") if result&.status == :cancelled
        return too_long(reply, result&.error || "and there is nothing to summarize") unless result&.status == :compacted

        @controller.admit(spent: @spent, seconds: elapsed) || :retry
      end

      def too_long(reply, why)
        @on_overflow&.call(reply)
        told = reply.error_message ||
               "#{reply.usage.input + reply.usage.cache_read} tokens sent, over the window of #{@context_window}"
        @halt = "the conversation is too long for the model's context window, #{why}"
        Verdict.new(:blocked, "#{@halt}: #{told}")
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
        if message.is_a?(LLM::UserMessage) && !message.is_a?(Todo::Notice)
          @compactor&.prompted
          @todo&.prompted
        end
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
