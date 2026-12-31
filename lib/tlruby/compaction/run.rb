# frozen_string_literal: true

# Adapted from Pi's compact (packages/coding-agent/src/core/compaction/
# compaction.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc.
# See NOTICE.

require "async"
require_relative "../llm/message"
require_relative "../llm/overflow"
require_relative "../llm/retry"
require_relative "../session/entry"
require_relative "files"
require_relative "prompts"
require_relative "tokens"

module TLRuby
  module Compaction
    # The running request whose start a summary request can repeat. +messages+
    # are those the run holds, when they are not those of the session.
    class Prefix
      # @dynamic system_prompt, tools, thinking, messages, prompt_cache_key
      attr_reader :system_prompt, :tools, :thinking, :messages, :prompt_cache_key

      def initialize(system_prompt: nil, tools: [], thinking: nil, messages: nil, prompt_cache_key: nil)
        @system_prompt = system_prompt
        @tools = tools
        @thinking = thinking
        @messages = messages
        @prompt_cache_key = prompt_cache_key
      end
    end

    # +status+ is :compacted, :failed, :cancelled or, at a usage limit or a
    # bill, :limited with the +reply+ and the +limit+ it says. +entry+ is the
    # record to append to the session, +route+ how the model was asked: :prefix
    # or :transcript.
    class Result < Data.define(:status, :entry, :error, :tokens_before, :tokens_after, :usage, :route, :reply, :limit)
      # @dynamic initialize, with, status, entry, error, tokens_before, tokens_after, usage, route, reply, limit
    end

    # Asks the model for the summary of one plan. It calls no tool, writes
    # nothing and raises nothing for what the provider does.
    class Run
      # The room for an answer below which the running request is not repeated.
      MIN_ROOM = 4096
      MIN_OUTPUT = 1024
      # A thinking budget, which can be 16,384 tokens, has to fit under
      # max_tokens and leave room for the answer.
      THINKING_ROOM = 16_384 + MIN_ROOM

      class Failed < StandardError; end
      class TooLong < Failed; end
      class Cancelled < StandardError; end

      # A usage limit or a bill: who runs the loop waits it out or ends on it.
      class Limited < StandardError
        # @dynamic reply, limit
        attr_reader :reply, :limit

        def initialize(message, reply, limit)
          super(message)
          @reply = reply
          @limit = limit
        end
      end

      def initialize(plan, provider:, model:, signal:, instructions:, prefix:, thinking:, queued:, retries:,
                     max_tokens:, spec:, open:, on_retry:, prompt_cache_key: nil)
        @on_retry = on_retry
        @prompt_cache_key = prompt_cache_key
        @spec = spec
        @open = open
        @plan = plan
        @provider = provider
        @model = model
        @signal = signal
        @instructions = instructions
        @prefix = prefix
        @thinking = thinking
        @queued = queued
        @retries = retries
        @max_tokens = max_tokens
        @usage = LLM::Usage.new
        @route = nil
      end

      def call
        raise Cancelled if @signal.aborted?

        Sync { compacted(summary) }
      rescue Cancelled
        stopped(:cancelled, nil)
      rescue Failed => error
        stopped(:failed, error.message)
      rescue Limited => error
        stopped(:limited, error.message).with(reply: error.reply, limit: error.limit)
      end

      private

      def summary
        prefix = @prefix
        (prefix && in_place(prefix)) || separately
      end

      # One request that repeats the running one, so that its cache is read; nil
      # when it cannot fit the window.
      def in_place(prefix)
        asked = Prompts.in_place(@plan, Prompts.remaining(@plan.latest_request, @queued, @open), @instructions)
        window = @plan.window
        room = window - @plan.tokens_before - Tokens.of_text(asked) if window&.positive?
        return nil if room && room < (thinks?(prefix.thinking) ? THINKING_ROOM : MIN_ROOM)

        @route = :prefix
        messages = [*(prefix.messages || @plan.context), LLM::UserMessage.new(content: asked)]
        reply("Summarization") do |retries|
          LLM::Request.new(model: @model, messages: messages, system_prompt: prefix.system_prompt,
                           tools: prefix.tools, thinking: prefix.thinking, signal: @signal, retries: retries,
                           spec: @spec, max_tokens: room ? [@max_tokens, room].min.to_i : @max_tokens,
                           prompt_cache_key: prefix.prompt_cache_key)
        end
      rescue TooLong
        nil
      end

      # Pi's requests: the conversation as text, and apart from it the start of
      # a split turn.
      def separately
        @route = :transcript
        remaining = Prompts.remaining(@plan.latest_request, @queued, @open)
        history = @plan.previous_summary
        unless @plan.history.empty?
          history = asked_apart(Prompts.history(@plan, remaining, @instructions), "Summarization")
          remaining = ""
        end
        return history.to_s unless @plan.split?

        start = asked_apart(Prompts.turn_prefix(@plan, remaining, @instructions), "Turn prefix summarization")
        "#{history || "No prior history."}\n\n---\n\n**Turn Context (split turn):**\n\n#{start}"
      end

      def asked_apart(text, label) = reply(label) { |retries| request(text, retries) }

      def request(text, retries)
        window = @plan.window
        room = window - Tokens.of_text("#{Prompts::SYSTEM}#{text}") if window&.positive?
        max_tokens = room ? [@max_tokens, [room, MIN_OUTPUT].max.to_i].min.to_i : @max_tokens
        thinking = @thinking unless thinks?(@thinking) && max_tokens < THINKING_ROOM
        LLM::Request.new(model: @model, messages: [LLM::UserMessage.new(content: text)], system_prompt: Prompts::SYSTEM,
                         thinking: thinking, signal: @signal, retries: retries, max_tokens: max_tokens, spec: @spec,
                         prompt_cache_key: @prompt_cache_key || @prefix&.prompt_cache_key)
      end

      def thinks?(level) = !level.nil? && level != "off"

      # The text of the answer, asked for again while an error may pass, with
      # the retries and the ten minutes of a request of a run. The block builds
      # the request with what is left of the retries.
      def reply(label)
        tried = 0
        since = nil #: Float?
        loop do
          retries = @retries.allowing(@retries.settings.max_retries - tried)
          answer = answer(yield(retries))
          tried += retries.resent
          step = nil #: LLM::Retry::Step?
          if answer.stop_reason == "error"
            since ||= @retries.time
            step = @retries.step(answer, tried + 1, context_window: @plan.window, since: since)
          end
          met = step&.limit
          raise Limited.new("#{label} failed: #{answer.error_message || "Unknown error"}", answer, met) if met

          delay = step&.delay_ms
          return checked(answer, label) unless delay

          tried += 1
          @on_retry&.call(tried, delay, answer.error_message)
          raise Cancelled unless @retries.wait(delay, @signal)

          @on_retry&.call(tried, nil, nil)
        end
      end

      def answer(request)
        answer = stream(request)
        count(answer.usage)
        raise Cancelled if @signal.aborted? || answer.stop_reason == "aborted"

        answer
      end

      # As Agent::Loop asks: a cancel stops the request at once, which leaves
      # neither an answer nor a failure.
      def stream(request)
        answer = nil #: LLM::AssistantMessage?
        partial = nil #: LLM::AssistantMessage?
        failure = nil #: StandardError?
        asking = Async do
          answer = @provider.stream(request) { |event| partial = event.message }
        rescue StandardError => error
          failure = error
        end
        forget = @signal.on_abort { asking.stop }
        begin
          asking.wait
        ensure
          forget.call
        end
        raise Failed, "Summarization failed: #{failure.message}" if failure
        return answer if answer

        # What the provider counted before the stop was paid for.
        started = partial
        count(started.usage) if started
        raise Cancelled
      end

      def checked(answer, label)
        if answer.stop_reason == "error"
          kind = LLM::Overflow.context_overflow?(answer) ? TooLong : Failed
          raise kind, "#{label} failed: #{answer.error_message || "Unknown error"}"
        end
        if answer.stop_reason == "length"
          raise Failed, "#{label} failed: generation hit the token cap and the summary is incomplete"
        end
        raise Failed, "#{label} failed: the model attempted to call a tool" if answer.content.any?(LLM::ToolCall)
        raise Failed, "#{label} failed: the reply ended with #{answer.stop_reason}" unless answer.stop_reason == "stop"

        text = answer.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join("\n")
        raise Failed, "#{label} failed: the summary is empty" if text.strip.empty?

        text
      end

      def count(usage) = @usage.add(usage)

      def compacted(text)
        raise Cancelled if @signal.aborted?

        summary = "#{text}#{Files.format(@plan.read_files, @plan.modified_files)}"
        # The open items are in the summary whatever the model wrote.
        summary = "#{summary}\n\n<open-todos>\n#{@open}\n</open-todos>" unless @open.empty?
        entry = { "type" => "compaction", "summary" => summary, "firstKeptEntryId" => @plan.first_kept_id,
                  "tokensBefore" => @plan.tokens_before,
                  "details" => { "readFiles" => @plan.read_files, "modifiedFiles" => @plan.modified_files },
                  "usage" => @usage.to_h }
        told = LLM::UserMessage.new(content: format(Session::Entry::COMPACTION_SUMMARY, summary))
        Result.new(status: :compacted, entry: entry, error: nil, tokens_before: @plan.tokens_before,
                   tokens_after: @plan.overhead + Tokens.sum([told, *@plan.kept]), usage: @usage, route: @route,
                   reply: nil, limit: nil)
      end

      def stopped(status, error)
        Result.new(status: status, entry: nil, error: error, tokens_before: @plan.tokens_before, tokens_after: nil,
                   usage: @usage, route: @route, reply: nil, limit: nil)
      end
    end
  end
end
