# frozen_string_literal: true

# Adapted from Pi's Anthropic Messages client (packages/ai/src/api/
# anthropic-messages.ts and transform-messages.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. Asking for an uncompressed event stream
# follows ruby_llm 2.3.0 (lib/ruby_llm/protocols/anthropic), MIT License,
# Copyright (c) 2025 Carmine Paolino. See NOTICE.

require "json"
require "uri"
require_relative "http"
require_relative "message"
require_relative "sse"

module TLRuby
  module LLM
    class Anthropic
      API = "anthropic-messages"
      VERSION = "2023-06-01"
      # ANTHROPIC_BASE_URL is the variable the Anthropic SDKs read.
      DEFAULT_BASE_URL = "https://api.anthropic.com"

      # The built-in plugin that provides the "llm" service.
      class Plugin
        def initialize(env)
          @env = env
        end

        def name = "anthropic"

        def apply(context)
          http = HTTP.new
          context.on_dispose { http.close }
          base_url = @env["ANTHROPIC_BASE_URL"].to_s
          base_url = DEFAULT_BASE_URL if base_url.empty?
          context.service("llm", Anthropic.new(api_key: @env["ANTHROPIC_API_KEY"], http: http, base_url: base_url))
        end
      end

      def initialize(api_key:, http:, base_url: DEFAULT_BASE_URL)
        @api_key = api_key.to_s.strip
        @uri = URI.parse("#{base_url.chomp("/")}/v1/messages")
        @http = http
      end

      # Yields Pi's events and returns the assistant message. A failure is not
      # raised: the message carries it, with the stop reason "error".
      def stream(request, &block)
        message = AssistantMessage.new(model: request.model)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
        begin
          receive(request, message) { |event| block&.call(event) }
        rescue StandardError => error
          message.stop_reason = "error"
          message.error_message = error.message
        end
        message.duration_ms = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started
        type = message.stop_reason == "error" ? "error" : "done"
        block&.call(Event.new(type: type, message: message, reason: message.stop_reason))
        message
      end

      private

      def receive(request, message, &emit)
        check_key
        failure = nil #: String?
        payload = Payload.build(request)
        request.on_payload&.call(payload)
        @http.post(@uri, headers, JSON.generate(payload)) do |response|
          if response.code == "200"
            emit.call(Event.new(type: "start", message: message))
            Reply.new(message, &emit).read(response)
          else
            failure = http_error(response)
          end
        end
        raise failure if failure
      end

      # Net::HTTP quotes a header value it refuses, so the key is checked here.
      def check_key
        raise "No API key for provider: anthropic" if @api_key.empty?
        raise "ANTHROPIC_API_KEY must be a single line" if @api_key.match?(/[\r\n]/)
      end

      def headers
        { "content-type" => "application/json", "accept" => "application/json", "accept-encoding" => "identity",
          "anthropic-version" => VERSION, "x-api-key" => @api_key }
      end

      # The message the Anthropic SDK gives Pi: the status and the body.
      def http_error(response)
        body = response.read_body.to_s.dup.force_encoding(Encoding::UTF_8).scrub.strip
        "#{response.code} #{body.empty? ? "status code (no body)" : body[0, 4000]}"
      end

      # Turns the server's events into Pi's events and fills the message.
      class Reply
        MESSAGE_EVENTS = %w[message_start message_delta message_stop content_block_start content_block_delta
                            content_block_stop].freeze
        STOP_REASONS = { "end_turn" => "stop", "pause_turn" => "stop", "stop_sequence" => "stop",
                         "max_tokens" => "length", "tool_use" => "toolUse" }.freeze

        def initialize(message, &emit)
          @message = message
          @emit = emit
          @decoder = SSEDecoder.new
          @blocks = {}
          @started = false
          @stopped = false
        end

        def read(response)
          response.read_body do |chunk|
            @decoder.push(chunk).each { |sse| dispatch(sse) }
          end
          @decoder.finish.each { |sse| dispatch(sse) }
          raise "Anthropic stream ended before message_stop" if @started && !@stopped
          raise "Anthropic stream ended without a stop reason" if @message.stop_reason == "pending"
          return unless @message.stop_reason == "error"

          raise @message.error_message || "An unknown error occurred"
        end

        private

        def dispatch(sse)
          raise sse.data if sse.event == "error"
          return unless MESSAGE_EVENTS.include?(sse.event)

          event = parse(sse)
          case event["type"]
          when "message_start" then message_start(event.fetch("message"))
          when "content_block_start" then block_start(event.fetch("index"), event.fetch("content_block"))
          when "content_block_delta" then block_delta(event.fetch("index"), event.fetch("delta"))
          when "content_block_stop" then block_stop(event.fetch("index"))
          when "message_delta" then message_delta(event)
          when "message_stop" then @stopped = true
          end
        end

        def parse(sse)
          JSON.parse(ToolJSON.repair(sse.data))
        rescue JSON::ParserError => error
          raise "Could not parse Anthropic SSE event #{sse.event}: #{error.message}; " \
                "data=#{sse.data}; raw=#{sse.raw.join("\\n")}"
        end

        def message_start(message)
          @started = true
          @message.response_id = message["id"]
          model = message["model"]
          @message.response_model = model if model && model != @message.model
          usage(message["usage"] || {})
          @message.usage.cache_write_1h ||= 0
        end

        def block_start(index, block)
          case block["type"]
          when "text" then open(index, Text.new(block["text"].to_s), "text_start")
          when "thinking"
            thinking = Thinking.new(block["thinking"].to_s, signature: block["signature"].to_s)
            open(index, thinking, "thinking_start")
          when "redacted_thinking"
            thinking = Thinking.new("[Reasoning redacted]", signature: block["data"], redacted: true)
            open(index, thinking, "thinking_start")
          when "tool_use"
            call = ToolCall.new(id: block["id"], name: block["name"], arguments: block["input"] || {})
            open(index, call, "toolcall_start")
          end
        end

        def open(index, block, type)
          @message.content << block
          position = @message.content.size - 1
          @blocks[index] = [position, block]
          emit(type, content_index: position)
        end

        def block_delta(index, delta)
          position, block = @blocks[index]
          case delta["type"]
          when "text_delta" then append(position, block, "text_delta", delta["text"]) if block.is_a?(Text)
          when "thinking_delta"
            append(position, block, "thinking_delta", delta["thinking"]) if block.is_a?(Thinking)
          when "input_json_delta"
            append(position, block, "toolcall_delta", delta["partial_json"]) if block.is_a?(ToolCall)
          when "signature_delta"
            block.sign(delta["signature"]) if block.is_a?(Thinking)
          end
        end

        def append(position, block, type, piece)
          block.append(piece)
          emit(type, content_index: position, delta: piece)
        end

        def block_stop(index)
          position, block = @blocks.delete(index)
          case block
          when Text then emit("text_end", content_index: position, content: block.text)
          when Thinking then emit("thinking_end", content_index: position, content: block.thinking)
          when ToolCall
            block.finish
            emit("toolcall_end", content_index: position, tool_call: block)
          end
        end

        def message_delta(event)
          stop(event["delta"] || {})
          usage(event["usage"] || {})
        end

        def stop(delta)
          reason = delta["stop_reason"]
          return unless reason

          @message.raw_stop_reason = reason
          case reason
          when "refusal"
            fail_with(delta.dig("stop_details", "explanation") || "The model refused to complete the request")
          when "sensitive" then fail_with("Provider stopped with: sensitive")
          else
            @message.stop_reason = STOP_REASONS.fetch(reason) { raise "Unhandled stop reason: #{reason}" }
          end
        end

        def fail_with(message)
          @message.stop_reason = "error"
          @message.error_message = message
        end

        # Keeps a count the server did not send again.
        def usage(counts)
          usage = @message.usage
          usage.input = counts["input_tokens"] || usage.input
          usage.output = counts["output_tokens"] || usage.output
          usage.cache_read = counts["cache_read_input_tokens"] || usage.cache_read
          usage.cache_write = counts["cache_creation_input_tokens"] || usage.cache_write
          usage.cache_write_1h = counts.dig("cache_creation", "ephemeral_1h_input_tokens") || usage.cache_write_1h
          usage.reasoning = counts.dig("output_tokens_details", "thinking_tokens") || usage.reasoning
        end

        def emit(type, content_index: nil, delta: nil, content: nil, tool_call: nil)
          @emit.call(Event.new(type: type, message: @message, content_index: content_index, delta: delta,
                               content: content, tool_call: tool_call))
        end
      end

      # Builds the request body as Pi's Anthropic API does.
      module Payload
        CACHE = { type: "ephemeral" }.freeze

        def self.build(request)
          messages = messages(history(request.messages, request.model))
          cache_last(messages)
          system = request.system_prompt.to_s
          {
            model: request.model, messages: messages, max_tokens: request.max_tokens, stream: true,
            system: system.empty? ? nil : [{ type: "text", text: clean(system), cache_control: CACHE }],
            tools: request.tools.empty? ? nil : tools(request.tools)
          }.compact
        end

        # Drops failed turns, keeps thinking only for the model that wrote it,
        # and answers every tool call that has no result.
        def self.history(messages, model)
          history = [] #: Array[LLM::message]
          ids = {} #: Hash[String, String]
          pending = {} #: Hash[String, String]
          answer_pending = lambda do
            pending.each { |id, name| history << missing_result(id, name) }
            pending.clear
          end
          messages.each do |message|
            case message
            when AssistantMessage
              answer_pending.call
              next if %w[error aborted].include?(message.stop_reason)

              turn = assistant_turn(message, model, ids)
              turn.content.each { |block| pending[block.id] = block.name if block.is_a?(ToolCall) }
              history << turn
            when ToolResultMessage
              id = ids.fetch(message.tool_call_id, message.tool_call_id)
              pending.delete(id)
              history << message.with_id(id)
            else
              answer_pending.call
              history << message
            end
          end
          answer_pending.call
          history
        end

        def self.assistant_turn(turn, model, ids)
          same = same_model?(turn, model)
          content = turn.content.filter_map do |block|
            next replayed(block, same) unless block.is_a?(ToolCall) && !same

            id = block.id.gsub(/[^a-zA-Z0-9_-]/, "_")[0, 64].to_s
            ids[block.id] = id
            block.with_id(id)
          end
          turn.with_content(content)
        end

        def self.same_model?(turn, model)
          turn.provider == "anthropic" && turn.api == API && turn.model == model
        end

        def self.replayed(block, same)
          return block unless block.is_a?(Thinking)
          return unless same
          return block if block.redacted || !block.signature.to_s.empty?

          block unless block.thinking.strip.empty?
        end

        def self.missing_result(id, name)
          ToolResultMessage.new(tool_call_id: id, tool_name: name, content: [Text.new("No result provided")],
                                is_error: true)
        end

        def self.messages(history)
          history.chunk_while { |first, second| first.is_a?(ToolResultMessage) && second.is_a?(ToolResultMessage) }
                 .filter_map do |group|
            case (first = group.first)
            when ToolResultMessage then tool_results(group)
            when UserMessage then user(first)
            when AssistantMessage then assistant(first)
            end
          end
        end

        def self.user(turn)
          content = turn.content
          if content.is_a?(String)
            { role: "user", content: clean(content) } unless content.strip.empty?
          else
            blocks = content.reject { |block| block.is_a?(Text) && block.text.strip.empty? }
            { role: "user", content: blocks.map { |block| input_block(block) } } unless blocks.empty?
          end
        end

        def self.assistant(turn)
          blocks = turn.content.filter_map { |block| block(block) }
          { role: "assistant", content: blocks } unless blocks.empty?
        end

        def self.block(block)
          case block
          when Text
            { type: "text", text: clean(block.text) } unless block.text.strip.empty?
          when Thinking then thinking(block)
          when ToolCall then { type: "tool_use", id: block.id, name: block.name, input: block.arguments }
          end
        end

        def self.thinking(block)
          signature = block.signature.to_s
          return { type: "redacted_thinking", data: signature } if block.redacted
          return if block.thinking.strip.empty? && signature.strip.empty?
          return { type: "text", text: clean(block.thinking) } if signature.strip.empty?

          { type: "thinking", thinking: clean(block.thinking), signature: signature }
        end

        # Anthropic takes only text in an error result, so its images follow all
        # the results of the turn.
        def self.tool_results(group)
          blocks = [] #: Array[Hash[Symbol, json]]
          images = [] #: Array[Hash[Symbol, json]]
          group.each do |result|
            next unless result.is_a?(ToolResultMessage)

            attached = result.content.filter_map { |block| block if result.is_error && block.is_a?(Image) }
            next blocks << tool_result(result, result.content) if attached.empty?

            blocks << tool_result(result, without_images(result.content))
            images << { type: "text", text: "Images from the error result of tool call #{result.tool_call_id} " \
                                             "(#{result.tool_name}):" }
            attached.each { |image| images << input_block(image) }
          end
          { role: "user", content: blocks + images }
        end

        def self.tool_result(result, content)
          { type: "tool_result", tool_use_id: result.tool_call_id, content: input_content(content),
            is_error: result.is_error }
        end

        def self.without_images(content)
          placeholder = "(image attached after the tool results)"
          content.each_with_object([]) do |block, kept|
            text = block.is_a?(Text) ? block.text : placeholder
            previous = kept.last
            kept << Text.new(text) unless text == placeholder && previous.is_a?(Text) && previous.text == placeholder
          end
        end

        def self.input_content(content)
          texts = content.filter_map { |block| block.text if block.is_a?(Text) }
          return clean(texts.join("\n")) if texts.size == content.size

          blocks = content.map { |block| input_block(block) }
          blocks.unshift({ type: "text", text: "(see attached image)" }) if texts.empty?
          blocks
        end

        def self.input_block(block)
          case block
          when Text then { type: "text", text: clean(block.text) }
          when Image then { type: "image", source: { type: "base64", media_type: block.mime_type, data: block.data } }
          end
        end

        def self.tools(tools)
          tools.map.with_index(1) do |tool, number|
            { name: tool.name, description: tool.description, eager_input_streaming: true,
              input_schema: tool.parameters, cache_control: number == tools.size ? CACHE : nil }.compact
          end
        end

        # Marks the last user block, so the conversation so far is cached.
        def self.cache_last(messages)
          last = messages.last
          return unless last && last[:role] == "user"

          content = last[:content]
          content = [{ type: "text", text: content }] if content.is_a?(String)
          return unless content.is_a?(Array)

          final = content.last
          return unless final.is_a?(Hash)

          last[:content] = content[0...-1].to_a + [final.merge(cache_control: CACHE)]
        end

        # Invalid bytes cannot be sent as JSON.
        def self.clean(text) = text.scrub("")

        private_class_method :history, :assistant_turn, :same_model?, :replayed, :missing_result, :messages, :user,
                             :assistant, :block, :thinking, :tool_results, :tool_result, :without_images,
                             :input_content, :input_block, :tools, :cache_last, :clean
      end
    end
  end
end
