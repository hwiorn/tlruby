# frozen_string_literal: true

# The event shapes are adapted from Pi (packages/agent/src/types.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module Agent
    class Event
      # @dynamic type, message, assistant_event, messages, tool_results
      # @dynamic tool_call_id, tool_name, args, partial_result, result, is_error
      attr_reader :type, :message, :assistant_event, :messages, :tool_results,
                  :tool_call_id, :tool_name, :args, :partial_result, :result, :is_error

      def initialize(type:, message: nil, assistant_event: nil, messages: nil, tool_results: nil,
                     tool_call_id: nil, tool_name: nil, args: nil, partial_result: nil, result: nil, is_error: nil)
        @type = type
        @message = message
        @assistant_event = assistant_event
        @messages = messages
        @tool_results = tool_results
        @tool_call_id = tool_call_id
        @tool_name = tool_name
        @args = args
        @partial_result = partial_result
        @result = result
        @is_error = is_error
      end
    end
  end
end
