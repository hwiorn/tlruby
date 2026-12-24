# frozen_string_literal: true

# Adapted from Pi's history conversion (packages/ai/src/api/transform-messages.ts
# at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "message"

module TLRuby
  module LLM
    # Turns a conversation into one a given model can take, before a client puts
    # it in its own format.
    module Transform
      NO_IMAGE = "(image omitted: model does not support images)"
      NO_TOOL_IMAGE = "(tool image omitted: model does not support images)"

      # Leaves out failed turns, answers the calls that have no result and, for
      # turns of another model, drops what only that model can read.
      # +normalize+ is given the id of another model's call and the turn that
      # made it, and returns the id to send.
      def self.history(messages, provider:, api:, model:, images: true, &normalize)
        history = [] #: Array[LLM::message]
        pending = {} #: Hash[String, String]
        ids = {} #: Hash[String, String]
        answer_pending = lambda do
          pending.each { |id, name| history << missing_result(id, name) }
          pending.clear
        end
        messages.each do |message|
          case message
          when AssistantMessage
            answer_pending.call
            next if %w[error aborted].include?(message.stop_reason)

            same = message.provider == provider && message.api == api && message.model == model
            turn = assistant_turn(message, same, ids, &normalize)
            history << turn
            turn.content.each { |block| pending[block.id] = block.name if block.is_a?(ToolCall) }
          when ToolResultMessage
            id = ids.fetch(message.tool_call_id, message.tool_call_id)
            pending.delete(id)
            history << tool_result(message, id, images)
          else
            answer_pending.call
            history << (images ? message : user(message))
          end
        end
        answer_pending.call
        history
      end

      def self.assistant_turn(turn, same, ids, &normalize)
        content = turn.content.filter_map do |block|
          case block
          when Text then same ? block : Text.new(block.text)
          when Thinking then (block if same && kept?(block))
          when ToolCall
            next block if same || !normalize

            id = normalize.call(block.id, turn)
            ids[block.id] = id
            block.with_id(id)
          end
        end
        turn.with_content(content)
      end

      # A signature, or redacted thinking, means something without any text.
      def self.kept?(thinking)
        thinking.redacted || !thinking.signature.to_s.empty? || !thinking.thinking.strip.empty?
      end

      def self.user(message)
        content = message.content
        return message if content.is_a?(String)

        UserMessage.new(content: without_images(content, NO_IMAGE), timestamp: message.timestamp)
      end

      def self.tool_result(message, id, images)
        return message.with_id(id) if images

        ToolResultMessage.new(tool_call_id: id, tool_name: message.tool_name,
                              content: without_images(message.content, NO_TOOL_IMAGE), is_error: message.is_error,
                              timestamp: message.timestamp, details: message.details)
      end

      # Each run of images becomes one +note+.
      def self.without_images(content, note)
        kept = [] #: Array[LLM::input]
        content.each do |block|
          if block.is_a?(Text)
            kept << block
          else
            last = kept.last
            kept << Text.new(note) unless last.is_a?(Text) && last.text == note
          end
        end
        kept
      end

      def self.missing_result(id, name)
        ToolResultMessage.new(tool_call_id: id, tool_name: name, content: [Text.new("No result provided")],
                              is_error: true)
      end

      private_class_method :assistant_turn, :kept?, :user, :tool_result, :without_images, :missing_result
    end
  end
end
