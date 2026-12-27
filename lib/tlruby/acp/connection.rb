# frozen_string_literal: true

# Adapted from acp-sdk 0.16.0 (https://github.com/bottrall/acp-sdk, commit
# 903214b), lib/acp/transport/stdio.rb, lib/acp/transport/cancellation.rb and
# lib/acp/request_error.rb, under the MIT License, Copyright (c) 2026 Jake
# Bottrall; see NOTICE. Here the requests run in an event loop.

require "async"
require "json"
require_relative "stdio"

module TLRuby
  module ACP
    # An error the client is told about, with its JSON-RPC code.
    class RequestError < StandardError
      PARSE_ERROR = -32_700
      INVALID_REQUEST = -32_600
      METHOD_NOT_FOUND = -32_601
      INVALID_PARAMS = -32_602
      INTERNAL_ERROR = -32_603
      RESOURCE_NOT_FOUND = -32_002

      # @dynamic code, data
      attr_reader :code, :data

      def initialize(message, code:, data: nil)
        super(message)
        @code = code
        @data = data
      end

      def self.invalid_request(message) = new(message, code: INVALID_REQUEST)

      def self.invalid_params(message) = new(message, code: INVALID_PARAMS)

      def to_h = { code: code, message: message, data: data }.compact
    end

    # JSON-RPC 2.0 over a Stdio, seen from the agent.
    class Connection
      def initialize(stdio, log, reporter: nil)
        @stdio = stdio
        @log = log
        @reporter = reporter
        @pending = {} #: Hash[Integer, Thread::Queue]
        @last_id = 0
      end

      # Hands every request and notification to +handler+ until the input ends.
      def serve(handler)
        @stdio.each_line { |line| receive(line, handler) }
      end

      def respond(id, result) = send_message({ id: id, result: result })

      def refuse(id, error) = send_message({ id: id, error: error.to_h })

      def notify(method, params, key: nil) = send_message({ method: method, params: params }, key: key)

      # Sends a request and waits at most +seconds+ for its answer, the sending
      # included. Returns the whole answer, :cancelled when +cancel+ came first,
      # or :expired. Whatever ends the wait, the request is then forgotten: a
      # later answer to it is ignored.
      def request(method, params, cancel:, seconds:)
        return :cancelled if cancel.aborted?
        return :expired unless seconds.positive?

        # Declared here, so that the ensure below knows what they are.
        id = nil #: Integer?
        forget = nil #: (^() -> void)?
        sending = nil #: Async::Task?
        begin
          id = (@last_id += 1)
          # Made here, so that what cannot be written is raised to the caller.
          line = line_of({ id: id, method: method, params: params })
          answers = @pending[id] = Thread::Queue.new
          forget = cancel.on_abort { answers << :cancelled }
          # A client that stopped reading holds up the sending, not the wait.
          sending = Async { @stdio.write(line) }
          answers.pop(timeout: seconds) || :expired
        ensure
          sending&.stop
          forget&.call
          @pending.delete(id)
        end
      end

      private

      def send_message(message, key: nil) = @stdio.write(line_of(message), key: key)

      def line_of(message) = "#{JSON.generate({ jsonrpc: "2.0" }.merge(message))}\n"

      def receive(line, handler)
        if line == :too_long
          return refuse(nil, RequestError.invalid_request("the line is longer than #{Stdio::LINE_BYTES} bytes"))
        end

        text = line.to_s.force_encoding(Encoding::UTF_8)
        return unreadable unless text.valid_encoding?
        return if text.strip.empty?

        begin
          message = JSON.parse(text)
        rescue JSON::ParserError
          return unreadable
        end
        dispatch(message, handler)
      end

      def unreadable = refuse(nil, RequestError.new("Parse error", code: RequestError::PARSE_ERROR))

      def dispatch(message, handler)
        return invalid("a message is a JSON object with jsonrpc 2.0") unless
          message.is_a?(Hash) && message["jsonrpc"] == "2.0"
        return settle(message) unless message.key?("method")

        name = message["method"]
        return invalid("method is a string") unless name.is_a?(String)
        return notified(name, message["params"], handler) unless message.key?("id")

        id = message["id"]
        return invalid("id is a string, a number or null") unless [String, Integer, NilClass].any? { |k| id.is_a?(k) }

        asked(name, message["params"], id, handler)
      end

      def invalid(reason) = refuse(nil, RequestError.invalid_request(reason))

      def asked(name, params, id, handler)
        handler.request(name, params, id)
      rescue RequestError => error
        refuse(id, error)
      rescue StandardError => error
        @reporter&.record("acp.request", error, handled: "answered the request with an error")
        refuse(id, RequestError.new(error.message, code: RequestError::INTERNAL_ERROR))
      end

      # A notification is never answered, so its failure is only logged.
      def notified(name, params, handler)
        handler.notification(name, params)
      rescue StandardError => error
        @reporter&.record("acp.request", error, handled: "ignored the notification")
        @log.puts("warning: #{name} failed: #{error.message}")
      end

      def settle(message)
        return invalid("a message has a method, a result or an error") unless
          message.key?("id") && (message.key?("result") || message.key?("error"))

        answers = @pending.delete(message["id"])
        return answers << message if answers

        @log.puts("warning: ignored an answer to a request that is not waiting for one")
      end
    end
  end
end
