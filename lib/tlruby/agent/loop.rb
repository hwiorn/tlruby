# frozen_string_literal: true

# Adapted from Pi's agent loop (packages/agent/src/agent-loop.ts and agent.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require "async/barrier"
require "async/semaphore"
require_relative "cancel"
require_relative "doom_loop"
require_relative "controller"
require_relative "events"
require_relative "../llm/limit"
require_relative "../llm/message"
require_relative "compactor"
require_relative "notes"
require_relative "todo_guard"
require_relative "../llm/overflow"
require_relative "../llm/prefix_guard"
require_relative "../llm/retry"
require_relative "../pi_hooks"
require_relative "../tools/pipeline"
require_relative "urgent"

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
      # Why the loop itself ended the last run: a full window or a stuck to-do
      # list, which no reply of the model's says. Nil otherwise.
      # @dynamic halt
      attr_reader :halt
      # The verdict of a usage limit, a bill or an Esc that stopped a summary
      # the last time one was asked for, nil when none did.
      # @dynamic summary_stop
      attr_reader :summary_stop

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
      # server reports is seen. +compactor+ summarizes the conversation when it
      # no longer fits, and +on_overflow+ is told of a reply that did not fit
      # and ends the run. +todo+ keeps a run going while to-do items are open.
      # +gate+ is where a usage limit is waited out; without one the run stops
      # there. +keep_pause+ is given the Pause of a run that stops or waits for
      # its provider or another error, and nil when the user gives the wait up.
      # +keep_result+ is given each result of a turn with several calls as its
      # call ends, before the messages of the turn are recorded.
      def initialize(client:, pipeline:, model:, messages: [], controller: Controller.new,
                     guard: LLM::PrefixGuard.new, record: nil, notice: nil, system_prompt: nil, thinking: nil,
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                     retries: LLM::Retry.new, context_window: nil, on_overflow: nil, spec: nil, compactor: nil,
                     todo: nil, gate: nil, keep_pause: nil, keep_result: nil, events: PiHooks.none, notes: nil,
                     prompt_cache_key: nil)
        @keep_result = keep_result
        @todo = todo
        @prompt_cache_key = prompt_cache_key
        # What tlruby says to the model besides the to-do list's own notices.
        @notes = notes || Notes.new(pipeline: pipeline, todo: todo)
        @compactor = compactor
        # Where in the messages those of the run begin, after those of it that
        # a summary replaced.
        @first = messages.size
        @replaced = [] #: Array[LLM::message]
        @client = client
        @pipeline = pipeline
        pipeline.start_outputs if pipeline.is_a?(Tools::Pipeline)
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
        # A summary may have taken what the next request has to say again.
        @summarized = false
        # What ends the run when a limit stopped a summary.
        @summary_stop = nil #: Verdict?
        @spent = Usage::Tally.new
        @run_spent = Usage::Tally.new
        @steering = []
        # Stops a running command for a message that cannot wait, with a judge.
        @urgent = Urgent.new(judge: pipeline.policy&.judge, queued: ->(message) { @steering.any? { _1.equal?(message) } },
                             notice: ->(text) { tell(text) })
        @events = events
        # The system prompt a hook gave for the run in progress.
        @run_prompt = nil
        @follow_ups = []
        @running = false
        # Set in a wait for a limit that no turn is open around.
        @between = false
        # Set from the start of a turn until its verdict is in.
        @open = false
      end

      # Called only between prompts, after a change in available tools.
      def system_prompt=(text)
        @system_prompt = text
        @guard = LLM::PrefixGuard.new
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
      # Waits for the next request, which takes all that waits, in this order.
      def steer(message)
        @steered += 1
        @steering << message
        @urgent.heard(message)
      end

      def follow_up(message)
        @follow_ups << message
      end

      # What the last run added to the conversation, also what a summary of it
      # has since replaced.
      def run_messages = [*@replaced, *@messages.drop(@first)]

      # Summarizes now, between runs, as /compact asks. What the summary came
      # to, or nil when there is nothing to summarize. A usage limit is waited
      # for as in a run, and +paused+ says of one that was not.
      def compact(instructions = nil, signal: Cancel.new, &listener)
        raise "the loop is running; a summary comes after the run" if @running

        compactor = @compactor or return
        @paused = nil
        @declined = false
        @stalls = 0
        @summary_stop = nil
        start_run
        wait = summary_wait(signal, listener || ->(_event) {})
        result = compactor.summarize(context, reason: "manual", signal: signal, instructions: instructions,
                                              queued: waiting, wait: wait, &listener)
        adopt(result) if result
        result
      end

      # Gives back the steering messages no request has carried.
      def unqueue = @steering.slice!(0, @steering.size).to_a

      # A run that waits for a limit with no turn open, so that #remember can be
      # used in it.
      def idle_wait? = @running && @between

      # Takes +messages+ into the conversation, as what a shell line of the user
      # gave: between two runs, or in such a wait, where they go with the next
      # request and end nothing.
      def remember(messages)
        raise "the loop is running; what it is told comes after the run" if @running && !@between

        @messages.concat(messages)
      end

      # Whether a run is on and its time is up, for whoever waits inside it.
      def run_expired? = @running && @controller.overdue?(elapsed)

      # +not_before+ is the reset time of the pause a reopened session goes on
      # from: it is waited for before the first request.
      def run(prompts, signal: nil, not_before: nil, &listener)
        raise "the loop is already running; use steer or follow_up" if @running

        begin
          @running = true
          @between = false
          @paused = nil
          @declined = false
          @verification_attempts = 0
          @empty_after_tool_retries = 0
          @verification = nil
          @stalls = 0
          metered do
            Sync do
              Hooks.interrupted_by(signal) do
                turns(prompts, signal, not_before, @events.listening(listener || ->(_event) {}))
              end
            end
          end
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
        @first = @messages.size
        @replaced = []
        @halt = nil
        # A run that goes on by itself is still the one a prompt began.
        start_run if !prompts.empty? || !@started
        added, @run_prompt, blocked = before_start(prompts)
        emit.call(Event.new(type: "agent_start"))
        refused = blocked || (limit_met unless signal&.aborted?)
        if !refused && not_before && @gate
          steered = @steered
          announce_wait(not_before, emit)
          refused = await(not_before, @model_changes, steered, signal, emit)
        end
        if refused
          conclude(refused)
          return finish(emit)
        end

        emit.call(Event.new(type: "turn_start"))
        [*@notes.before(prompts, @messages), *prompts, *added].each { |prompt| add(prompt, emit) }
        # A new message is sent even when a summary for it freed too little.
        tell(make_room(signal, emit))
        return stop_at_summary(emit) if @summary_stop

        # What is to go with the next request besides what was typed into the
        # run: a follow-up or the to-do reminder.
        pending = [] #: Array[LLM::UserMessage]
        begun = prompts
        opening = true
        loop do
          # A run that goes on after a finished answer has nothing to ask.
          tasks = @pipeline.tasks
          automatic = opening && prompts.empty? && answered?
          more = !automatic || tasks&.wake?
          while more || !pending.empty? || typed?(signal)
            emit.call(Event.new(type: "turn_start")) unless opening
            @open = true
            # All that was typed goes together, in the order typed. A cancelled
            # run sends nothing more, so what waits stays queued.
            typed = typed?(signal) ? unqueue : [] #: Array[LLM::UserMessage]
            taken = [*pending, *typed]
            prompted = opening ? !prompts.empty? : taken.any? { |message| !message.is_a?(Note) }
            opening = false
            pending = []
            taken.each { |message| add(message, emit, midway: true) }
            tell_news(emit)
            note_behind([*begun, *taken], emit, midway: !typed.empty?)
            begun = []
            if tasks && !signal&.aborted?
              facts = tasks.claim(automatic: automatic && taken.empty?) { |notice| tell(notice) }
              facts.each { |fact| add(Note.about(fact), emit) }
              automatic = false
            end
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
            @notes.observe(results)
            turn = Turn.new(calls: said, prompted: prompted, stop_reason: reply.stop_reason,
                            spent: @run_spent, seconds: elapsed)
            warning = @controller.warning(turn)
            delivered = deliver(calls, results, warning, emit)
            emit.call(Event.new(type: "turn_end", message: reply, tool_results: delivered))
            more = !calls.empty?
            queued = typed?(signal) || !@follow_ups.empty?
            return finish(emit) if judge(reply, said, signal, prompted: prompted, queued: queued).stops?

            full = make_room(signal, emit)
            return stop_at_summary(emit) if @summary_stop
            next unless full

            # What the user queued is sent; the run does not go on by itself.
            if more && !typed?(signal)
              conclude(Verdict.new(:blocked, halt_with(full)))
              return finish(emit)
            end
            tell(full)
          end
          pending = @follow_ups.shift(1)
          if (reason = @verification)
            @verification = nil
            pending << LLM::UserMessage.new(content: reason)
          end
          pending = go_on(signal) if pending.empty?
          pending = verification(signal) if pending.empty? && !opening
          break if pending.empty?
        end
        nothing_to_ask if opening
        finish(emit)
      end

      def typed?(signal) = !signal&.aborted? && !@steering.empty?

      def note_behind(messages, emit, midway:)
        note = @notes.behind(messages, @messages, midway: midway)
        add(note, emit) if note
      end

      # Whether the conversation ends with a finished answer, as after a summary
      # that a limit stopped at the end of a turn.
      def answered?
        last = @messages.last
        last.is_a?(LLM::AssistantMessage) && last.stop_reason == "stop" && last.content.none?(LLM::ToolCall)
      end

      # A run that asked nothing leaves no pause behind.
      def nothing_to_ask
        keep(nil)
        tell("nothing was left to ask the model")
        conclude(Verdict.new(:done, "there was nothing left to ask"))
      end

      # Ends the run where a usage limit, a bill or an Esc stopped a summary.
      def stop_at_summary(emit)
        stop = @summary_stop or return finish(emit)
        conclude(stop)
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

        decision = guard.after(reply, cancelled: @declined || signal&.aborted? == true,
                                      refused: limit_met)
        message = decision.message
        if message
          tell(decision.verdict.reason)
          return [message]
        end
        conclude(decision.verdict) if decision.verdict.stops?
        halt_with(decision.verdict.reason) if guard.blocked
        []
      end

      def verification(signal)
        return [] if @declined || signal&.aborted? || @compactor&.halted? || @halt || @verdict&.kind != :done || limit_met

        reply = @messages.reverse_each.find { |said| said.is_a?(LLM::AssistantMessage) }
        return [] unless reply.is_a?(LLM::AssistantMessage)

        note = @notes.verification(reply)
        note ? [note] : []
      end

      # A full window or a stuck to-do list ends a run: no provider stopped it,
      # so nothing is asked when the session is opened again.
      def halt_with(reason)
        keep(nil)
        @halt = reason
      end

      # What a request now carries, for the summaries.
      def context
        @retries.listener = @events.response_listener
        @retries.rewriter = @events.header_rewriter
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
        @summary_stop = nil
        compactor = @compactor or return
        # A run that is over asks for nothing more.
        return if signal&.aborted? || limit_met

        result, why = compactor.make_room(context, signal: cancel_of(signal), queued: waiting,
                                                   wait: summary_wait(signal, emit)) { |event| emit.call(event) }
        adopt(result) if result
        why
      end

      # For a summary that met a usage limit or a bill: waits as a request of a
      # run does, and answers with what to send now, or with what the summary
      # comes to when it is not asked again.
      def summary_wait(signal, emit)
        model = @model_changes
        lambda do |result|
          reply = result.reply
          met = result.limit
          next result.status unless reply && met

          stopped = hold(reply, met, model, signal, emit, summary: true)
          model = @model_changes
          next context unless stopped

          @summary_stop = stopped
          stopped.kind == :cancelled ? :cancelled : :limited
        end
      end

      def cancel_of(signal)
        case signal
        when Cancel then signal
        else Cancel.new
        end
      end

      # Counts what the judge is paid while the block runs.
      def metered(&)
        judge = @pipeline.policy&.judge or return yield

        judge.metered(->(usage) { spend(usage) }, -> { limit_met&.reason }, &)
      end

      def spend(usage)
        @spent.add(usage)
        @run_spent.add(usage)
      end

      # Counts what a summary cost, and takes up what it left of the
      # conversation.
      def adopt(result)
        spend(result.usage)
        # A wait that the summary came through leaves no pause.
        keep(nil) if @paused && !@summary_stop
        compactor = @compactor
        return unless compactor && result.status == :compacted

        @stalls = 0
        @replaced.concat(@messages.drop(@first))
        @messages = compactor.messages
        @first = @messages.size
        @sent = nil
        @summarized = true
        @pipeline.forget_notes
        @guard.summarized
      end

      # Behind all the summary left, so that nothing sent before it moves.
      def say_facts_again(emit)
        return unless @summarized

        @summarized = false
        note = @notes.again(@messages)
        add(note, emit) if note
      end

      # The reply of a turn, asked for once more after a summary when it did not
      # fit the model.
      def settle_within_window(signal, emit)
        loop do
          say_facts_again(emit)
          unless signal&.aborted? || limit_met
            notice = @notes.budget(@controller.limits, @run_spent, elapsed)
            add(notice, emit) if notice
          end
          reply, stopped = settle(signal, emit)
          return [reply, stopped] if stopped

          fitted = overflow(reply, signal, emit)
          next if fitted == :retry

          verdict = fitted #: Verdict?
          return [reply, verdict]
        end
      end

      # The limits are of one run: its seconds and tokens are counted from here.
      def start_run
        @notes.start_run
        @started = @clock.call
        @run_spent = Usage::Tally.new
      end

      def limit_met = @controller.admit(spent: @run_spent, seconds: elapsed)

      # With a judge, preparing a call can cost money, so none is prepared past
      # a limit. A cancelled run is left to the pipeline, which says so.
      def past_limit(signal)
        return if signal&.aborted? || !@pipeline.policy&.judge

        verdict = limit_met or return
        Tools::Result.text("Not run: #{verdict.reason}", is_error: true)
      end

      def elapsed = @clock.call - @started.to_f

      # Has the controller decide on the turn that ended and records it.
      def judge(reply, said, signal, prompted:, queued:)
        turn = Turn.new(stop_reason: reply.stop_reason, error_message: reply.error_message, calls: said,
                        queued: queued, cancelled: signal&.aborted? == true, prompted: prompted, spent: @run_spent,
                        seconds: elapsed)
        verdict = @controller.decide(turn)
        if verdict.kind == :done && empty_reply_after_tool?(reply, said) && !signal&.aborted? &&
           @empty_after_tool_retries < 3
          @empty_after_tool_retries += 1
          @verification = "The previous tool result was returned, but your reply was empty. Continue from the tool result and complete the task."
          return conclude(Verdict.new(:continue, "retrying after empty reply following tool result"))
        end
        @empty_after_tool_retries = 0 unless said.empty? && empty_assistant_text?(reply)
        if verdict.kind == :done
          begin
            @events.command("agent_end", "Stop", signal: signal,
                             fields: { stop_hook_active: @verification_attempts.positive? })
          rescue Hooks::Refused => error
            return conclude(Verdict.new(:blocked, error.message)) if @verification_attempts >= 2 || signal&.aborted?

            @verification_attempts += 1
            @verification = error.message
            return conclude(Verdict.new(:continue, error.message))
          end
        end
        conclude(verdict)
      end

      EMPTY_PLACEHOLDER = /\A(?:\(empty\)|\[empty\]|<empty>|\(no output\)|\(no content\)|\(none\)|null|nil|…+|\.{1,3})\z/i

      def empty_reply_after_tool?(reply, said)
        return false unless said.empty? && reply.stop_reason == "stop"
        return false unless empty_assistant_text?(reply)

        idx = @messages.rindex(reply)
        !!(idx && idx.positive? && @messages[idx - 1].is_a?(LLM::ToolResultMessage))
      end

      def empty_assistant_text?(reply)
        text = reply.content.filter_map { |b| b.text if b.is_a?(LLM::Text) }.join("\n")
        cleaned = text.each_line.reject { |l| l.strip.empty? }.join.strip
        cleaned.empty? || cleaned.match?(EMPTY_PLACEHOLDER)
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

      # [the messages hooks add to the prompts, the system prompt they give,
      # what a guarding one stopped the run with]. A run that only goes on has
      # no prompt to tell of.
      def before_start(prompts)
        return [[], nil, nil] if prompts.empty?

        added, system_prompt = @events.before_agent_start(prompts, @system_prompt)
        [added, system_prompt, nil]
      rescue Hooks::Refused => error
        [[], nil, Verdict.new(:blocked, error.message)]
      end

      # The hooks have their say on the body first, so that the guard of the
      # prompt cache sees what is sent.
      def sending(payload) = tell(@guard.sent(@events.before_provider_request(payload)))

      def finish(emit)
        added = run_messages
        emit.call(Event.new(type: "agent_end", messages: added))
        added
      end

      def respond(retries, signal, emit)
        started = false
        client = @client
        if signal&.aborted?
          reply = aborted(client.blank(@model))
        else
          begin
            request = LLM::Request.new(model: @model, messages: @events.context(@messages), tools: @pipeline.tools,
                                       spec: @spec, max_tokens: output_limit,
                                       system_prompt: @run_prompt || @system_prompt, thinking: @thinking,
                                       prompt_cache_key: @prompt_cache_key,
                                       on_payload: ->(payload) { sending(payload) },
                                       signal: deadline(signal), retries: retries)
            retries.listener = @events.response_listener
            retries.rewriter = @events.header_rewriter
            doom = DoomLoop.new
            reply = ask(client, request, signal) do |event|
              case event.type
              when "start"
                started = true
                emit.call(Event.new(type: "message_start", message: event.message))
              when "done", "error" then next
              else
                case event.type
                when "thinking_delta" then doom.feed_thinking(event.delta)
                when "text_delta" then doom.feed_text(event.delta)
                when "toolcall_start", "toolcall_delta" then doom.feed_tool_call
                end
                if (verdict = doom.verdict)
                  # Signal can be duck-typed _Signal; narrow to Cancel before calling abort!.
                  signal.abort! if signal.is_a?(Cancel) # steep:ignore NoMethod
                else
                  emit.call(Event.new(type: "message_update", message: event.message, assistant_event: event)) if started
                end
              end
            end
            if (verdict = doom.verdict)
              reply.stop_reason = "aborted"
              reply.error_message = "Interrupted: doom-loop detected (#{verdict.reason})"
            end
            account(request, reply)
          # A guarding hook on what is sent failed, so nothing is sent.
          rescue Hooks::Refused => error
            reply = failed(client.blank(@model), error.message)
          end
        end
        emit.call(Event.new(type: "message_start", message: reply)) unless started
        reply = @events.message_end(reply) #: LLM::AssistantMessage
        @messages << reply
        emit.call(Event.new(type: "message_end", message: reply))
        reply
      end

      def failed(reply, why)
        reply.stop_reason = "error"
        reply.error_message = why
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

          limit = limit_met
          return retried(reply, announced, emit, limit: limit) if limit

          announced = tried += 1
          announce(reply, announced, delay, emit)
          waited = @retries.wait(delay, deadline(signal))
          limit = limit_met unless signal&.aborted?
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
      # nil to ask again; returns the verdict when the run ends here. The
      # +reply+ to a +summary+ request is no part of the conversation.
      def hold(reply, met, model, signal, emit, summary: false)
        @stalls += 1
        pause = LLM::Pause.new(why: met.kind == :billing ? "billing" : "usage_limit",
                               message: reply.error_message.to_s, resets_at: met.resets_at)
        resets_at = pause.resets_at
        return stop_for(pause) unless resets_at && waits?(model)

        @messages.pop unless summary
        # Taken first: a message can be sent while the wait is being announced.
        steered = @steered
        announce_wait(resets_at, emit, reply, said: (reply unless summary))
        keep(pause)
        stopped = await(resets_at, model, steered, signal, emit)
        # Typed during the wait for a summary, it stays queued until the next turn.
        if !summary && !stopped && @steered != steered
          typed = unqueue
          typed.each { |message| add(message, emit, midway: true) }
          note_behind(typed, emit, midway: true)
        end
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

      # Who keeps the session takes the failed reply +said+ out of it on this
      # event, as for a retry. There is none before the first request, and the
      # reply to a summary request was never kept.
      def announce_wait(resets_at, emit, reply = nil, said: reply)
        # The wait for a summary stands in the middle of what is being summed up.
        @between = !reply || !said.nil?
        emit.call(Event.new(type: "limit_wait_start", message: said, resets_at: resets_at,
                            error_message: reply&.error_message))
      end

      # Waits until +resets_at+. Another model than the one of +model+, a new
      # message or a decline end the wait early; +steered+ is how many messages
      # had been sent before. Returns the verdict that ends the run, or nil to
      # go on.
      def await(resets_at, model, steered, signal, emit)
        changed = -> { @model_changes != model || @steered != steered }
        @gate&.wait(resets_at, deadline(signal)) { @declined || changed.call }
        keep(nil) if @declined
        stopped = if @declined || signal&.aborted?
                    Verdict.new(:cancelled, "the run was cancelled")
                  else
                    limit_met
                  end
        # The user did something about it, so the count of limits starts again.
        @stalls = 0 if !stopped && changed.call
        @between = false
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
        @summary_stop = nil
        result = compactor.summarize(context, reason: "overflow", signal: cancel_of(signal), queued: waiting,
                                              will_retry: true, wait: summary_wait(signal, emit)) do |event|
          emit.call(event)
        end
        adopt(result) if result
        stop = @summary_stop
        return stop if stop
        return Verdict.new(:cancelled, "the run was cancelled") if result&.status == :cancelled
        return too_long(reply, result&.error || "and there is nothing to summarize") unless result&.status == :compacted

        limit_met || :retry
      end

      def too_long(reply, why)
        @on_overflow&.call(reply)
        told = reply.error_message ||
               "#{reply.usage.input + reply.usage.cache_read} tokens sent, over the window of #{@context_window}"
        halt = halt_with("the conversation is too long for the model's context window, #{why}")
        Verdict.new(:blocked, "#{halt}: #{told}")
      end

      # Before the reply is recorded, so an estimate is saved with it. A request
      # that failed without answering cost nothing that can be known.
      def account(request, reply)
        reported = Usage.reported?(reply.usage)
        failed = %w[error aborted].include?(reply.stop_reason)
        Usage.estimate!(request, reply) unless reported || (failed && reply.content.empty?)
        reply.usage.price(request.spec)
        spend(reply.usage)
        usage = reply.usage
        @sent = usage.input + usage.cache_read + usage.cache_write + usage.output if reported
        tell(@guard.answered(reply.usage)) if reported
      end

      def add(message, emit, midway: false, spool: nil)
        if message.is_a?(LLM::UserMessage) && !message.is_a?(Note)
          @compactor&.prompted
          @todo&.prompted(midway: midway)
        end
        emit.call(Event.new(type: "message_start", message: message))
        before = message
        message = @events.message_end(message)
        if before.is_a?(LLM::ToolResultMessage) && message.is_a?(LLM::ToolResultMessage)
          message = Tools::Spill.transformed(before, message, spool)
        end
        @messages << message
        emit.call(Event.new(type: "message_end", message: message))
        @pipeline.tasks&.user_submitted if message.is_a?(LLM::UserMessage) && !message.is_a?(Note)
        message
      end

      # The calls are prepared one by one, then run together. A question to the
      # user is answered first: preparing a later call may ask about it, so what
      # was prepared up to the question runs before that. The results join the
      # conversation in the order the model called them.
      def answer(calls, signal, emit)
        return [] if calls.empty?

        limited = deadline(signal)
        outcomes = [] #: Array[Tools::Pipeline::Prepared | Tools::Result]
        calls.each_with_index do |call, index|
          started(call, emit)
          outcomes << (outcome = past_limit(signal) || @pipeline.prepare(call, signal: limited))
          if outcome.is_a?(Tools::Result)
            @notes.refused
            ended(call, outcome, emit)
            save_early(calls, index, outcomes)
          elsif call.name == "ask"
            # What has run is a Result from here on, and does not run again.
            outcomes.replace(@urgent.during(signal) { run_together(calls, outcomes, limited, emit) })
          end
        end
        @urgent.during(signal) { run_together(calls, outcomes, limited, emit) }
      end

      # Hands over a result of a turn with several calls as soon as it is there,
      # so that it outlives a kill while others run. Not when a hook may still
      # change it, as one that takes a secret out. The advice under it is that of
      # the results there are of the calls before it.
      def save_early(calls, index, finished)
        keep = @keep_result
        return unless keep && calls.size > 1 && !@events.heard?("message_end")

        call = calls.fetch(index)
        result = finished.fetch(index) #: Tools::Result
        before = calls.take(index).zip(finished).filter_map do |earlier, done|
          result_message(earlier, done, []) if done.is_a?(Tools::Result)
        end
        said = [@notes.advice(call, result, @messages + before)].compact
        keep.call(result_message(call, result, said))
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

      # Adds the results to the conversation. A warning goes into the last one,
      # and advice under a failed one, before they are ever sent, so nothing
      # sent before changes.
      def deliver(calls, results, warning, emit)
        calls.each_with_index.map do |call, index|
          result = results.fetch(index)
          said = [@notes.advice(call, result, @messages), (warning if index == calls.size - 1)].compact
          child = @pipeline.child_notes(result)
          said << child if child
          sent = Tools::Spill.attach(result, said)
          delivered = add(result_message(call, sent, []), emit, spool: sent.spool) #: LLM::ToolResultMessage
          page = result.page
          block = delivered.content.first
          if page && !delivered.is_error && block.is_a?(LLM::Text) && Digest::SHA256.hexdigest(block.text) == page.text
            @pipeline.history&.record(page)
          end
          delivered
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
              save_early(calls, index, results)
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
          result = execute(prepared, signal) { |partial| reports << [index, nil, partial] }
          [result, Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started]
        end
        direct = prepared.changed_path || prepared.call.name == "subagent"
        result, duration = direct ? work.call : readers.acquire(&work)
        reports << [index, result, nil, duration]
      end

      # Only a command may be stopped for a message, never a change to a file.
      def execute(prepared, signal, &on_update)
        Tools::Bash.with_session_id(@prompt_cache_key) do
          if prepared.call.name == "bash"
            return @urgent.command(signal) { |stoppable| @pipeline.execute(prepared, signal: stoppable, &on_update) }
          end
          return @pipeline.execute(prepared, signal: signal, &on_update) unless prepared.changed_path

          @urgent.change { @pipeline.execute(prepared, signal: signal, &on_update) }
        end
      end

      def started(call, emit)
        emit.call(Event.new(type: "tool_execution_start", tool_call_id: call.id, tool_name: call.name,
                            args: call.arguments))
      end

      def ended(call, result, emit, duration = nil)
        emit.call(Event.new(type: "tool_execution_end", tool_call_id: call.id, tool_name: call.name,
                            result: result, is_error: result.is_error, duration_ms: duration))
      end

      def result_message(call, result, said)
        content = [*result.content, *said.map { |text| LLM::Text.new(text) }]
        LLM::ToolResultMessage.new(tool_call_id: call.id, tool_name: call.name, content: content,
                                   is_error: result.is_error, details: result.details)
      end
    end
  end
end
