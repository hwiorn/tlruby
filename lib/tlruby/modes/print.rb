# frozen_string_literal: true

# Follows Pi's text print mode (packages/coding-agent/src/modes/print-mode.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require_relative "../agent/loop"
require_relative "../session/paused"
require_relative "../session/store"
require_relative "../tools/files"

module TLRuby
  module Modes
    # `tlruby -p`: asks, prints the last answer, and ends.
    module Print
      # Terminal escape sequences and control characters. Pi prints the model's
      # text as it is; tlruby lets none of them reach the output.
      CONTROL = /\e\[[0-?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|[[:cntrl:]&&[^\n\t]]/

      # What a run starts with, besides its prompts. +images+ go with the first
      # of them, and +compaction+ is how the conversation is summarized.
      class Setup
        # @dynamic refresh, system_prompt, thinking, asked, images, spec, compaction, todo
        attr_reader :refresh, :system_prompt, :thinking, :asked, :images, :spec, :compaction, :todo

        def initialize(system_prompt: nil, thinking: nil, asked: nil, images: [], spec: nil,
                       compaction: Compaction::Settings.new, todo: Todo::Settings.new, &refresh)
          @refresh = refresh
          @todo = todo
          @compaction = compaction
          @spec = spec
          @system_prompt = system_prompt
          @thinking = thinking
          @asked = asked
          @images = images
        end
      end

      # +limits+ are what the run may spend, none but the guard against
      # repetition unless given. +retries+ are the retry settings.
      def self.run(prompts, model:, kernel:, out:, err:, limits: nil, retries: nil, setup: Setup.new)
        said, agent = converse(prompts, model, kernel, limits || Agent::Limits.new, retries, err, setup) do |event|
          case event.type
          when "auto_retry_start", "summarization_retry_scheduled" then retrying(event, err)
          when "compaction_end" then summarized(event, err)
          end
        end
        report(agent.messages, said, agent.verdict, out, err)
      end

      # The session, the conversation it goes on with and the loop that takes it
      # further, in every mode. +notice+ is told what the loop has to say.
      def self.start(model, kernel, limits:, retries:, setup:, notice:, client: kernel.service("llm"), mode: :print)
        session = kernel.service("session") #: Session::Store
        history = session.resume
        session.start(provider: client.provider, model: model, thinking: setup.thinking, asked: setup.asked)
        pipeline = kernel.service("tools") #: Tools::Pipeline
        if kernel.plugins.include?("timer")
          owner = kernel.service("tasks") #: Tasks
          owner.attach(session, mode: mode)
          pipeline.tasks = owner
        end
        pipeline.start_files
        compaction = setup.compaction
        todo = todo_guard(kernel, session, pipeline, setup.todo)
        agent = Agent::Loop.new(client: client, pipeline: pipeline, model: model, messages: history,
                                system_prompt: setup.system_prompt, thinking: setup.thinking, spec: setup.spec,
                                controller: Agent::Controller.new(limits: limits),
                                guard: LLM::PrefixGuard.new(session.last_prefix),
                                record: ->(verdict) { session.keep_verdict(verdict) }, notice: notice,
                                keep_pause: ->(pause) { Session::Paused.keep(session, pause) },
                                keep_result: ->(message) { session.keep_result(message) },
                                compactor: Agent::Compactor.new(session: session, settings: compaction,
                                                                reporter: kernel.reporter, events: kernel.registry.pi),
                                todo: todo, notes: Agent::Notes.new(pipeline: pipeline, todo: todo, session: session),
                                retries: LLM::Retry.new(retries || LLM::Retry::Settings.new),
                                events: kernel.registry.pi, prompt_cache_key: session.id)
        [session, history, agent]
      end

      # Keeps the to-do list of +session+ going, when the run has one. Without
      # the tool the model cannot mark items, so it is not reminded of them.
      def self.todo_guard(kernel, session, pipeline, settings)
        return unless kernel.plugins.include?("todo")

        board = kernel.service("todo") #: Todo::Board
        board.attach(session)
        offered = pipeline.tools.any? { |tool| tool.name == "todo" }
        guard = Agent::TodoGuard.new(board, on: settings.go_on && offered)
        # A list the model worked on since the last prompt is still that
        # prompt's, also in a session opened again.
        guard.resumed if Todo.changed_since_prompt?(session.branch)
        guard
      end

      # Goes on with the session's conversation, recording each message as it
      # ends and the verdict of each turn. Returns what the runs added to it,
      # with the loop that holds the whole.
      def self.converse(prompts, model, kernel, limits, retries, err, setup, &listener)
        session, _, agent = start(model, kernel, limits: limits, retries: retries, setup: setup,
                                                 notice: ->(text) { say(err, text) })
        images = setup.images
        said = [] #: Array[LLM::message]
        # One reactor for every prompt, so they share a connection.
        Sync do
          events = kernel.registry.pi
          prompts.each_with_index do |prompt, index|
            if index.positive? && (updated = setup.refresh&.call)
              agent.system_prompt = updated
            end
            text, kept = events.input(prompt, images)
            images = [] #: Array[LLM::Image]
            next unless text

            content = [LLM::Text.new(text), *kept.to_a] #: Array[LLM::input]
            ask(agent, session, content, &listener)
            said.concat(agent.run_messages)
            events.fire("agent_settled") { { aborted: false } }
            # A limit ends the run, not only this prompt.
            break if agent.verdict&.kind == :limit || agent.paused&.limit?
          end
          if kernel.plugins.include?("timer")
            tasks = kernel.service("tasks") #: Tasks
            until agent.verdict&.stops? || agent.paused&.limit?
              if tasks.wake?
                ask(agent, session, nil, &listener)
                said.concat(agent.run_messages)
                events.fire("agent_settled") { { aborted: false } }
              elsif tasks.busy?
                tasks.wait
              else
                break
              end
            end
          end
        end
        [said, agent]
      end

      # One prompt, kept in the session as it happens, in every mode. Without
      # +content+ the conversation goes on from where it stopped, at
      # +not_before+ when a limit has not lifted yet.
      def self.ask(agent, session, content, signal: nil, not_before: nil, origin: nil, prompt_source: nil,
                   queue_op_id: nil, queue_seq: nil)
        prompts = if content
                    [LLM::UserMessage.new(content: content, origin: origin, prompt_source: prompt_source,
                                          queue_op_id: queue_op_id, queue_seq: queue_seq)]
                  else
                    []
                  end #: Array[LLM::UserMessage]
        agent.run(prompts, signal: signal, not_before: not_before) do |event|
          said = event.message
          if said && event.type == "message_end"
            session.record(said)
            session.auto_name! if said.is_a?(LLM::UserMessage) || said.is_a?(LLM::AssistantMessage)
          end
          # A reply that failed and is asked for again is left out. A wait
          # before the first request has none.
          session.omit_failed_reply if event.type == "auto_retry_start" || (said && event.type == "limit_wait_start")
          yield event if block_given?
        end
      end

      # The user is told of a retry in one line.
      def self.retrying(event, err) = say(err, retry_line(event))

      def self.summarized(event, err)
        event = event #: Agent::CompactionEvent
        line = event.line
        say(err, line) if line
      end

      def self.retry_line(event)
        why = event.error_message.to_s.lines.first.to_s.chomp[0, 200]
        seconds = format("%g", event.delay_ms.to_i / 1000.0)
        "retry #{event.attempt} of #{event.max_attempts} in #{seconds}s: #{why}"
      end

      # Written from a thread: in the reactor's, Ruby warns about IO::Buffer.
      def self.say(err, text)
        Tools::Files.apart { err.puts(clean(text)) }
      end

      # +messages+ is the whole conversation and +said+ what this run added to
      # it. A run that stopped short shows only what it said itself.
      def self.report(messages, said, verdict, out, err)
        stopped = verdict && %i[limit blocked cancelled].include?(verdict.kind)
        answers = (stopped ? said : messages).filter_map do |message|
          message if message.is_a?(LLM::AssistantMessage)
        end
        answer = answers.last
        # The last reply at a limit may be only a call, so the answer so far is
        # the last one with words.
        if verdict&.kind == :limit
          answer = answers.reverse_each.find { |one| one.content.any?(LLM::Text) }
        end
        return failed(answer, verdict, err) if answer && %w[error aborted].include?(answer.stop_reason)

        answer&.content&.each { |block| out.write("#{clean(block.text)}\n") if block.is_a?(LLM::Text) }
        out.flush
        reason = verdict.reason if verdict && stopped
        reason ||= Agent::Controller::TRUNCATED if answer&.stop_reason == "length"
        return 0 unless reason

        err.puts(clean(reason))
        1
      end

      def self.failed(answer, verdict, err)
        # A blocked verdict says what the reply's error does, and also when it
        # could not be recorded.
        said = verdict.reason if verdict && verdict.kind == :blocked
        err.puts(clean(said || answer.error_message || "Request #{answer.stop_reason}"))
        1
      end

      def self.clean(text) = text.scrub("").gsub(CONTROL, "")

      private_class_method :retrying, :summarized, :report, :failed
    end
  end
end
