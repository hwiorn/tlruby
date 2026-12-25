# frozen_string_literal: true

# The event shapes are adapted from Pi (packages/agent/src/types.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module Agent
    class Event
      # @dynamic type, message, assistant_event, messages, tool_results
      # @dynamic tool_call_id, tool_name, args, partial_result, result, is_error, duration_ms
      # @dynamic attempt, max_attempts, delay_ms, error_message, success, final_error, resets_at
      attr_reader :type, :message, :assistant_event, :messages, :tool_results,
                  :tool_call_id, :tool_name, :args, :partial_result, :result, :is_error, :duration_ms,
                  :attempt, :max_attempts, :delay_ms, :error_message, :success, :final_error,
                  :resets_at

      def initialize(type:, message: nil, assistant_event: nil, messages: nil, tool_results: nil,
                     tool_call_id: nil, tool_name: nil, args: nil, partial_result: nil, result: nil, is_error: nil,
                     duration_ms: nil, attempt: nil, max_attempts: nil, delay_ms: nil, error_message: nil,
                     success: nil, final_error: nil, resets_at: nil)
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
        @duration_ms = duration_ms
        @attempt = attempt
        @max_attempts = max_attempts
        @delay_ms = delay_ms
        @error_message = error_message
        @success = success
        @final_error = final_error
        @resets_at = resets_at
      end
    end
  end
end
