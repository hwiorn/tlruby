# frozen_string_literal: true

require "time"
require_relative "../compaction"
require_relative "../llm/prefix_guard"
require_relative "../pi_hooks"
require_relative "compaction_event"

module TLRuby
  module Agent
    # Summarizes the conversation of a loop and appends the summary to its
    # session: when asked, when the window is filled and when a request did not
    # fit it. It holds the rules against doing so again and again.
    class Compactor
      # The answer's room of a summary by a model nothing is known of.
      MAX_OUTPUT = 64_000

      # What the loop sends now. +window+ is nil when nothing is known of it,
      # +open+ lists the open to-do items.
      Context = Data.define(:client, :model, :system_prompt, :tools, :thinking, :spec, :window, :retries, :open)

      # What the error log is told of a summary that failed.
      class SummaryFailed < StandardError; end

      def initialize(session:, settings: Compaction::Settings.new, now: -> { Time.now }, reporter: nil,
                     events: PiHooks.none)
        @events = events
        @reporter = reporter
        @session = session
        @settings = settings
        @now = now
        @policy = nil #: Compaction::Policy?
        @window = nil #: Integer?
        # Set while a summary would free too little, and after one that failed.
        @stuck = false
        @failed = false
      end

      # A new message of the user: what failed may be tried again.
      def prompted
        @failed = false
        @policy&.reset
      end

      # Whether no summary is made on its own for now.
      def halted? = @stuck || @failed

      # What +reply+ asks for, by Compaction::Policy.
      def check(reply, context)
        policy(context.window).check(reply, tokens: tokens(context), max_tokens: context.spec&.max_tokens)
      end

      # Whether there is anything to summarize.
      def possible?(context) = !plan(context).nil?

      # Takes the reply that did not fit out of what the model sees.
      def omit_failed_reply = @session.omit_failed_reply

      # The conversation as the session gives it now.
      def messages = @session.messages

      # Summarizes when the window is filled. Returns what that came to, if a
      # summary was asked for, and why nothing is to go on by itself when one
      # freed too little.
      def make_room(context, signal:, queued:, wait: nil, &emit)
        return [nil, nil] unless due?(context)

        result = summarize(context, reason: "threshold", signal: signal, queued: queued, wait: wait, &emit)
        [result, too_little(result, context)]
      end

      # Asks for a summary, telling +emit+ of its start and end, and appends it.
      # Nil when there is nothing to summarize. +wait+ is given a result that
      # met a usage limit or a bill, and returns what to send now to ask again,
      # or what the summary comes to when it is not asked again.
      def summarize(context, reason:, signal:, instructions: nil, queued: [], will_retry: false, wait: nil, &emit)
        plan = plan(context) or return
        cancelled = @events.compaction_cancelled?(plan, @session.branch, instructions: instructions, reason: reason,
                                                                        will_retry: will_retry)
        return skipped(plan) if cancelled

        emit&.call(CompactionEvent.new(type: "compaction_start", reason: reason))
        result = asked_until_it_stands(plan, context, reason, signal, instructions, queued, wait, &emit)
        @failed = true if result.status == :failed && reason != "manual"
        record_failure(result, instructions)
        retrying = will_retry && result.status == :compacted
        emit&.call(CompactionEvent.new(type: "compaction_end", reason: reason, summary: result, will_retry: retrying))
        @events.compacted(result, reason: reason, will_retry: retrying)
        result
      end

      private

      # What a summary comes to that a hook left out: nothing is asked.
      def skipped(plan)
        Compaction::Result.new(status: :skipped, entry: nil, error: "a plugin hook cancelled the summary",
                               tokens_before: plan.tokens_before, tokens_after: nil, usage: LLM::Usage.new,
                               route: nil, reply: nil, limit: nil)
      end

      # The summary of +plan+, asked for again after each usage limit that +wait+
      # waited out. Its usage is that of every request.
      def asked_until_it_stands(plan, context, reason, signal, instructions, queued, wait, &emit)
        spent = LLM::Usage.new
        loop do
          retried = false
          result = ask(plan, context, signal, instructions, queued) do |attempt, delay, error|
            retried = true
            emit&.call(retry_event(reason, context, attempt, delay, error))
          end
          emit&.call(Event.new(type: "summarization_retry_finished")) if retried
          append(result, context)
          add_counts(spent, result.usage)
          spent.cost = context.spec&.cost_of(spent)
          answer = wait&.call(result) if result.status == :limited
          unless answer.is_a?(Context)
            status = answer.is_a?(Symbol) ? answer : result.status
            return result.with(status: status, usage: spent)
          end

          context = answer
          again = plan(context) or return result.with(usage: spent)
          plan = again
        end
      end

      def add_counts(spent, usage)
        spent.input += usage.input
        spent.output += usage.output
        spent.cache_read += usage.cache_read
        spent.cache_write += usage.cache_write
      end

      # A failed summary is written to the error log, with the conversation
      # named so that no text of it is.
      def record_failure(result, instructions)
        return unless result.status == :failed

        said = { conversation: @session.messages.map(&:to_h), instructions: instructions.to_s }
        @reporter&.record("compaction", SummaryFailed.new(result.error), handled: "left the conversation as it was",
                                                                         data: said)
      end

      # As Pi tells a summary request that is made again.
      def retry_event(reason, context, attempt, delay, error)
        return CompactionEvent.new(type: "summarization_retry_attempt_start", reason: reason) unless delay

        Event.new(type: "summarization_retry_scheduled", attempt: attempt, delay_ms: delay, error_message: error,
                  max_attempts: context.retries.settings.max_retries)
      end

      def policy(window)
        kept = @policy
        return kept if kept && @window == window

        @window = window
        @policy = Compaction::Policy.new(settings: @settings, window: window)
      end

      def tokens(context)
        Compaction.context_tokens(@session.branch, system_prompt: context.system_prompt, tools: context.tools)
      end

      def plan(context)
        Compaction.plan(@session.branch, window: context.window, settings: @settings,
                                         system_prompt: context.system_prompt, tools: context.tools)
      end

      def due?(context)
        over = Compaction.due?(tokens(context), window: context.window, settings: @settings)
        @stuck = false unless over
        over && !@stuck && !@failed
      end

      def ask(plan, context, signal, instructions, queued, &on_retry)
        prefix = Compaction::Prefix.new(system_prompt: context.system_prompt, tools: context.tools,
                                        thinking: context.thinking)
        Compaction.run(plan, provider: context.client, model: context.model, signal: signal,
                             instructions: instructions, prefix: (prefix if warm?(context)), thinking: context.thinking,
                             queued: queued, retries: context.retries,
                             max_tokens: context.spec&.max_tokens || MAX_OUTPUT, spec: context.spec,
                             open: context.open, on_retry: on_retry)
      end

      # Whether the provider still holds the start of the running request: this
      # model answered a moment ago.
      def warm?(context)
        last = @session.branch.reverse_each.find do |entry|
          entry["type"] == "message" && entry.dig("message", "role") == "assistant"
        end
        return false unless last && last.dig("message", "model") == context.model

        @now.call - Time.iso8601(last["timestamp"].to_s) < LLM::PrefixGuard::TTL_SECONDS
      rescue ArgumentError
        # A time another program wrote that cannot be read says nothing.
        false
      end

      # Prices what was asked, and appends the summary with what it cost and
      # who was paid. A summary that was not made keeps what it cost in an
      # entry of tlruby's own, which Pi passes over.
      def append(result, context)
        usage = result.usage
        usage.cost = context.spec&.cost_of(usage)
        entry = result.entry
        return if !entry && (usage.input + usage.output + usage.cache_read + usage.cache_write).zero?

        client = context.client #: Modes::Print::_Provided
        paid = { "model" => context.model, "provider" => client.provider }
        unless entry
          return @session.append(Session::Entry.custom(Usage::SUMMARY_KIND, paid.merge("usage" => usage.to_h)))
        end

        @session.append(entry.merge("usage" => usage.to_h, "details" => entry["details"].merge(paid)))
      end

      # A summary has to leave half a reserve below the mark it was made at, or
      # the next turns would ask for another.
      def too_little(result, context)
        window = context.window or return
        return if result && result.status != :compacted

        reserve = @settings.reserve(window)
        after = result&.tokens_after
        return if after && after <= window - reserve - (reserve / 2)

        @stuck = true
        freed = after ? "summarizing freed too little" : "there is nothing left to summarize"
        "The conversation nearly fills the context window (about #{after || tokens(context)} of #{window} tokens) " \
          "and #{freed}. tlruby will not summarize it on its own again until it is smaller: start a new session " \
          "or choose a model with a larger window."
      end
    end
  end
end
