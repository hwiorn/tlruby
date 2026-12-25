# frozen_string_literal: true

require "json"
require_relative "../llm/message"
require_relative "../usage"

module TLRuby
  module Compaction
    # What a message counts as, and what a context does. A message counts as in
    # Usage.estimate_request, but without a String for every Hangul or CJK
    # character, which over a long Korean conversation takes longer than
    # finding the cut may.
    module Tokens
      WIDE = /#{Usage::CJK}+/

      def self.of_text(text) = count([text])

      def self.of(message)
        content = message.content
        count(content.is_a?(String) ? [content] : content.map { |block| said_in(block) })
      end

      def self.sum(messages) = messages.sum { |message| of(message) }

      # The system prompt and the tools, which go with every request.
      def self.overhead(system_prompt, tools)
        Usage.estimate_request(LLM::Request.new(model: "", messages: [], system_prompt: system_prompt, tools: tools))
      end

      # The usage the provider reported for the last reply, plus an estimate of
      # what came after it. A count from before the latest edit or compaction of
      # +branch+ is of a context that no longer is: then everything is
      # estimated, with +overhead+.
      def self.context(items, branch, overhead)
        changed = branch.rindex { |entry| %w[context_edit compaction].include?(entry["type"]) } || -1
        item, message, usage = anchor(items)
        return overhead + sum(items.flat_map(&:messages)) unless item && message && usage && items.fetch(item).at > changed

        rest = items.fetch(item).messages.drop(message + 1) + items.drop(item + 1).flat_map(&:messages)
        usage.input + usage.output + usage.cache_read + usage.cache_write + sum(rest)
      end

      # Where the last reply that was counted stands: the item, the message in
      # it, and the counts.
      def self.anchor(items)
        (items.size - 1).downto(0) do |item|
          messages = items.fetch(item).messages
          (messages.size - 1).downto(0) do |index|
            message = messages.fetch(index)
            next unless message.is_a?(LLM::AssistantMessage) && !%w[aborted error].include?(message.stop_reason)
            return [item, index, message.usage] if Usage.reported?(message.usage)
          end
        end
        nil
      end

      # +parts+ are texts, or counts of characters that are not Hangul or CJK.
      def self.count(parts)
        wide = 0
        other = 0
        parts.each do |part|
          if part.is_a?(String)
            found = part.ascii_only? ? 0 : part.length - part.gsub(WIDE, "").length
            wide += found
            other += part.length - found
          else
            other += part
          end
        end
        wide + (other / Usage::CHARS_PER_TOKEN).ceil
      end

      def self.said_in(block)
        case block
        when LLM::Text then block.text
        when LLM::Thinking then block.thinking
        when LLM::ToolCall then "#{block.name}#{JSON.generate(block.arguments)}"
        when LLM::Image then Usage::IMAGE_CHARS
        else raise ArgumentError, "unknown content: #{block.class}"
        end
      end

      private_class_method :anchor, :count, :said_in
    end
  end
end
