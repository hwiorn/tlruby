# frozen_string_literal: true

# Adapted from Pi's Anthropic Messages client (packages/ai/src/api/
# anthropic-messages.ts and transform-messages.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. Asking for an uncompressed event stream
# follows ruby_llm 2.3.0 (lib/ruby_llm/protocols/anthropic), MIT License,
# Copyright (c) 2025 Carmine Paolino. See NOTICE.

require "json"
require "uri"
require_relative "effort"
require_relative "http"
require_relative "message"
require_relative "sse"
require_relative "text_tool_parser"
require_relative "transform"

module TLRuby
  module LLM
    class Anthropic
      API = "anthropic-messages"
      VERSION = "2023-06-01"
      # ANTHROPIC_BASE_URL is the variable the Anthropic SDKs read.
      DEFAULT_BASE_URL = "https://api.anthropic.com"

      def initialize(api_key:, http:, base_url: DEFAULT_BASE_URL, provider: "anthropic", images: true)
        @provider = provider
        @images = images
        @api_key = api_key.to_s.strip
        @uri = URI.parse("#{base_url.chomp("/")}/v1/messages")
        @http = http
      end

      # @dynamic provider
      attr_reader :provider

      # An answer of this provider with nothing in it yet.
      def blank(model) = AssistantMessage.new(model: model, provider: provider, api: API)

      # Yields Pi's events and returns the assistant message. A failure is not
      # raised: the message carries it, with the stop reason "error".
      def stream(request, &block)
        message = blank(request.model)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
        begin
          receive(request, message) { |event| block&.call(event) }
        rescue StandardError => error
          message.stop_reason = "error"
          message.error_message = HTTP.redact(error.message, @api_key)
          message.failure = error.failure if error.is_a?(Retry::Refused)
        end
        message.duration_ms = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started
        type = message.stop_reason == "error" ? "error" : "done"
        block&.call(Event.new(type: type, message: message, reason: message.stop_reason))
        message
      end

      private

      def receive(request, message, &emit)
        check_key
        payload = Payload.build(request, provider: @provider, images: @images)
        request.on_payload&.call(payload)
        request.retries.post(@http, @uri, headers(request), JSON.generate(payload), signal: request.signal,
                                                                           refusal: ->(refused) { http_error(refused) }) do |response|
          emit.call(Event.new(type: "start", message: message))
          Reply.new(message, &emit).read(response)
        end
      end

      # Net::HTTP quotes a header value it refuses, so the key is checked here.
      def check_key
        raise "No API key for provider: #{@provider}" if @api_key.empty?
        raise "#{@provider.upcase}_API_KEY must be a single line" if @api_key.match?(/[\r\n]/)
      end

      def headers(request = nil)
        base = { "content-type" => "application/json", "accept" => "application/json", "accept-encoding" => "identity",
                 "anthropic-version" => VERSION, "x-api-key" => @api_key }
        cache_key = request&.prompt_cache_key&.strip
        host = @uri.hostname.to_s.downcase
        if cache_key && !cache_key.empty? && !cache_key.match?(/[\r\n]/) && %w[127.0.0.1 localhost ::1].include?(host)
          session_header = ENV["TLRUBY_PROXY_SESSION_HEADER"].to_s.strip.downcase
          if !session_header.empty? && session_header.match?(/\A[a-z0-9-]+\z/)
            base[session_header] = cache_key
          end
        end
        if %w[127.0.0.1 localhost ::1].include?(host) && !(raw_headers = ENV["TLRUBY_PROXY_HEADERS"].to_s.strip).empty?
          extra = begin
            JSON.parse(raw_headers)
          rescue JSON::ParserError
            nil
          end
          if extra.is_a?(Hash)
            extra.each do |k, v|
              name = k.to_s.strip.downcase
              val = v.to_s.strip
              next if name.empty? || val.empty? || !name.match?(/\A[a-z0-9-]+\z/) || val.match?(/[\r\n]/)

              base[name] = val
            end
          end
        end
        base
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
          @active_text = nil
          @parsed_tool = nil
          @parsed_thinking = nil
          @text_parser = TextToolParser.new(
            on_text: ->(piece) { emit_parsed_text(piece) },
            on_thinking: ->(piece) { emit_parsed_thinking(piece) },
            on_tool_start: ->(id, name) { start_parsed_tool(id, name) },
            on_tool_delta: ->(json) { delta_parsed_tool(json) },
            on_tool_end: -> { end_parsed_tool }
          )
          @started = false
          @stopped = false
        end

        def read(response)
          response.read_body do |chunk|
            @decoder.push(chunk).each { |sse| dispatch(sse) }
          end
          @decoder.finish.each { |sse| dispatch(sse) }
          @text_parser.finish
          end_parsed_thinking
          if @text_parser.tool_calls_count.positive? && %w[stop length].include?(@message.stop_reason)
            @message.stop_reason = "toolUse"
          end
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
          when "text"
            initial = block["text"].to_s
            text_block = Text.new("")
            open(index, text_block, "text_start")
            @active_text = [@message.content.size - 1, text_block]
            @text_parser.push(initial) unless initial.empty?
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
          when "text_delta"
            if block.is_a?(Text)
              @active_text = [position, block]
              @text_parser.push(delta["text"].to_s)
            end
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
          when Text
            @text_parser.finish
            end_parsed_thinking
            @active_text = nil
            emit("text_end", content_index: position, content: block.text)
          when Thinking then emit("thinking_end", content_index: position, content: block.thinking)
          when ToolCall
            block.finish
            emit("toolcall_end", content_index: position, tool_call: block)
          end
        end

        def emit_parsed_text(piece)
          end_parsed_thinking
          position, block = @active_text
          return unless block

          append(position, block, "text_delta", piece)
        end

        def emit_parsed_thinking(piece)
          entry = @parsed_thinking
          unless entry
            block = Thinking.new("")
            @message.content << block
            position = @message.content.size - 1
            entry = [position, block] #: [Integer, Thinking]
            @parsed_thinking = entry
            emit("thinking_start", content_index: position)
          end
          append(entry[0], entry[1], "thinking_delta", piece)
        end

        def end_parsed_thinking
          position, block = @parsed_thinking
          return unless block

          @parsed_thinking = nil
          emit("thinking_end", content_index: position, content: block.thinking)
        end

        def start_parsed_tool(id, name)
          end_parsed_thinking
          call = ToolCall.new(id: id.to_s, name: name)
          @message.content << call
          position = @message.content.size - 1
          @parsed_tool = [position, call]
          emit("toolcall_start", content_index: position)
        end

        def delta_parsed_tool(json)
          position, call = @parsed_tool
          return unless call

          append(position, call, "toolcall_delta", json)
        end

        def end_parsed_tool
          position, call = @parsed_tool
          return unless call

          @parsed_tool = nil
          call.finish
          emit("toolcall_end", content_index: position, tool_call: call)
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
        def usage(sent)
          counts = Usage.counted(sent)
          usage = @message.usage
          usage.billed = Usage.billed_from(sent) || usage.billed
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

        # Not sent yet: Pi's interleaved-thinking beta header for the models
        # that are given a token budget.
        def self.build(request, provider: "anthropic", images: true)
          history = Transform.history(request.messages, provider: provider, api: API, model: request.model,
                                                       images: images) do |id, _|
            id.gsub(/[^a-zA-Z0-9_-]/, "_")[0, 64].to_s
          end
          messages = messages(history)
          cache_last(messages)
          system = request.system_prompt.to_s
          cache_key = request.prompt_cache_key&.strip
          cache_key = nil if cache_key&.empty?
          {
            model: request.model, messages: messages, max_tokens: request.max_tokens, stream: true,
            system: system.empty? ? nil : [{ type: "text", text: clean(system), cache_control: CACHE }],
            tools: request.tools.empty? ? nil : tools(request.tools),
            metadata: cache_key ? { user_id: cache_key } : nil
          }.compact.merge(Effort.anthropic(request.thinking, request.model, spec: request.listed,
                                                                          max_tokens: request.max_tokens))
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
          ordered = tools.sort_by(&:name)
          ordered.map.with_index(1) do |tool, number|
            { name: tool.name, description: tool.description, eager_input_streaming: true,
              input_schema: tool.parameters, cache_control: number == ordered.size ? CACHE : nil }.compact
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

        private_class_method :messages, :user, :assistant, :block, :thinking, :tool_results, :tool_result,
                             :without_images, :input_content, :input_block, :tools, :cache_last, :clean
      end
    end
  end
end
