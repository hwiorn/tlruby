# frozen_string_literal: true

# Follows Pi's text print mode (packages/coding-agent/src/modes/print-mode.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require_relative "../agent/loop"

module TLRuby
  module Modes
    # `tlruby -p`: asks, prints the last answer, and ends.
    module Print
      # Terminal escape sequences and control characters. Pi prints the model's
      # text as it is; tlruby lets none of them reach the output.
      CONTROL = /\e\[[0-?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|[[:cntrl:]&&[^\n\t]]/

      def self.run(prompts, model:, kernel:, out:, err:)
        answer = converse(prompts, model, kernel)
        answer ? report(answer, out, err) : 0
      end

      # Returns the last answer, or nil when there was nothing to ask.
      def self.converse(prompts, model, kernel)
        pipeline = kernel.service("tools") #: Tools::Pipeline
        agent = Agent::Loop.new(client: kernel.service("llm"), pipeline: pipeline, model: model)
        # One reactor for every prompt, so they share a connection.
        Sync do
          prompts.each { |prompt| agent.run([LLM::UserMessage.new(content: prompt)]) }
        end
        agent.messages.filter_map { |message| message if message.is_a?(LLM::AssistantMessage) }.last
      end

      def self.report(answer, out, err)
        if %w[error aborted].include?(answer.stop_reason)
          err.puts(clean(answer.error_message || "Request #{answer.stop_reason}"))
          return 1
        end

        answer.content.each { |block| out.write("#{clean(block.text)}\n") if block.is_a?(LLM::Text) }
        out.flush
        return 0 unless answer.stop_reason == "length"

        err.puts("Response was truncated: the model reached its output token limit.")
        1
      end

      def self.clean(text) = text.scrub("").gsub(CONTROL, "")

      private_class_method :converse, :report, :clean
    end
  end
end
