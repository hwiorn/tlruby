# frozen_string_literal: true

# Follows Pi's text print mode (packages/coding-agent/src/modes/print-mode.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require_relative "../agent/loop"
require_relative "../session/store"
require_relative "../tools/files"

module TLRuby
  module Modes
    # `tlruby -p`: asks, prints the last answer, and ends.
    module Print
      # Terminal escape sequences and control characters. Pi prints the model's
      # text as it is; tlruby lets none of them reach the output.
      CONTROL = /\e\[[0-?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|[[:cntrl:]&&[^\n\t]]/
      # The session entry a turn's verdict is kept in.
      VERDICT = "tlruby.verdict"

      # +limits+ are what the run may spend, none but the guard against
      # repetition unless given.
      def self.run(prompts, model:, kernel:, out:, err:, limits: nil)
        history, agent = converse(prompts, model, kernel, limits || Agent::Limits.new, err)
        report(agent.messages, history, agent.verdict, out, err)
      end

      # Goes on with the session's conversation, recording each message as it
      # ends and the verdict of each turn. Returns how many messages the session
      # had, with the loop that holds the rest.
      def self.converse(prompts, model, kernel, limits, err)
        session = kernel.service("session") #: Session::Store
        history = session.resume
        client = kernel.service("llm")
        session.start(provider: client.provider, model: model)
        pipeline = kernel.service("tools") #: Tools::Pipeline
        agent = Agent::Loop.new(client: client, pipeline: pipeline, model: model, messages: history,
                                controller: Agent::Controller.new(limits: limits),
                                guard: LLM::PrefixGuard.new(last_start(session)),
                                record: ->(verdict) { keep(session, verdict) },
                                # Written from a thread: in the reactor's, Ruby warns about IO::Buffer.
                                notice: ->(text) { Tools::Files.apart { err.puts(clean(text)) } })
        # One reactor for every prompt, so they share a connection.
        Sync do
          prompts.each do |prompt|
            ask(agent, session, prompt)
            # A limit ends the run, not only this prompt.
            break if agent.verdict&.kind == :limit
          end
        end
        [history.size, agent]
      end

      def self.ask(agent, session, prompt)
        agent.run([LLM::UserMessage.new(content: [LLM::Text.new(prompt)])]) do |event|
          said = event.message
          session.record(said) if said && event.type == "message_end"
        end
      end

      # The verdict goes into the session outside the model's context, with what
      # the whole session has cost so far.
      def self.keep(session, verdict)
        total = Usage.of_entries(session.entries).to_h
        session.append(Session::Entry.custom(VERDICT, verdict.merge("sessionUsage" => total)))
      end

      # What the last recorded request of this conversation started with.
      def self.last_start(session)
        entry = session.branch.reverse_each.find do |one|
          one["customType"] == VERDICT && one.dig("data", "prefix")
        end
        entry&.dig("data", "prefix")
      end

      # +messages+ is the whole conversation, of which the first +before+ were
      # there already. A run that stopped short shows only what it said itself.
      def self.report(messages, before, verdict, out, err)
        stopped = verdict && %i[limit blocked cancelled].include?(verdict.kind)
        answers = messages.drop(stopped ? before : 0).filter_map do |message|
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

      private_class_method :converse, :ask, :keep, :last_start, :report, :failed, :clean
    end
  end
end
