# frozen_string_literal: true

# Adapted from Pi's Chat Completions client
# (packages/ai/src/api/openai-completions.ts and openai-completions-reasoning.ts
# at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require "securerandom"
require_relative "text_tool_parser"
require "uri"
require_relative "effort"
require_relative "http"
require_relative "message"
require_relative "openrouter"
require_relative "sse"
require_relative "transform"

module TLRuby
  module LLM
    # Guesses what Pi's model catalog says about an OpenAI model, from its name,
    # until tlruby has a catalog of its own.
    module OpenAIModels
      # The o series, and GPT from 5 on except its chat models.
      REASONING = /\A(?:o\d|gpt-(?:[5-9]|\d\d))(?!.*-chat)/
      # What Pi allows a model it knows nothing of to write.
      UNKNOWN_OUTPUT_LIMIT = 16_384

      def self.reasoning?(id) = id.match?(REASONING)

      def self.output_limit(id, asked) = reasoning?(id) || asked < UNKNOWN_OUTPUT_LIMIT ? asked : UNKNOWN_OUTPUT_LIMIT
    end

    # What the two OpenAI protocols share: the request, the event stream and how
    # a failure is told. A subclass builds the body and reads the events.
    class OpenAIClient
      DEFAULT_BASE_URL = "https://api.openai.com/v1"
      VERSION = "0.1.0"
      # A subclass names its protocol and path, builds the body, reads the
      # events and words a refusal.
      # @dynamic api, path, payload, read, status_error

      # +images+ is false for a model that cannot read them.
      def initialize(api_key:, http:, base_url: DEFAULT_BASE_URL, images: true, provider: "openai")
        @provider = provider
        @api_key = api_key.to_s.strip
        @base_url = base_url.chomp("/")
        @uri = URI.parse("#{@base_url}/#{path}")
        @openrouter = OpenRouter.serves?(@uri)
        @http = http
        @images = images
      end

      # @dynamic provider
      attr_reader :provider

      # An answer of this provider with nothing in it yet.
      def blank(model) = AssistantMessage.new(model: model, provider: provider, api: api)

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
        body = payload(request)
        request.on_payload&.call(body)
        request.retries.post(@http, @uri, headers(request), JSON.generate(body), signal: request.signal,
                                                                        refusal: ->(refused) { http_error(refused) }) do |response|
          emit.call(Event.new(type: "start", message: message))
          read(response, message, &emit)
        end
      end

      def check_key
        raise "No API key for provider: #{provider}" if @api_key.empty?
        raise "#{provider.upcase}_API_KEY must be a single line" if @api_key.match?(/[\r\n]/)
      end

      # An uncompressed stream arrives as the server writes it.
      def headers(request = nil)
        base = { "content-type" => "application/json", "accept" => "application/json", "accept-encoding" => "identity",
                 "authorization" => "Bearer #{@api_key}", "user-agent" => "tlruby/#{VERSION}" }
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

      def http_error(response)
        body = response.read_body.to_s.dup.force_encoding(Encoding::UTF_8).scrub("").strip
        status_error(response.code, body.empty? ? "status code (no body)" : body[0, 4000].to_s)
      end

      # The JSON of each event, up to the marker some servers end with.
      def each_event(response)
        decoder = SSEDecoder.new
        done = false
        take = lambda do |sse|
          done ||= sse.data.start_with?("[DONE]")
          next if done

          event = parse(sse.data)
          failure = event["error"] if event.is_a?(Hash)
          raise failure_text(failure) if failure

          yield event
        end
        response.read_body { |chunk| decoder.push(chunk).each(&take) }
        decoder.finish.each(&take)
      end

      def parse(data)
        JSON.parse(data)
      rescue JSON::ParserError
        # The parser's own words quote the data, maybe only part of a key.
        raise "The server sent an event that is not JSON: #{data[0, 500]}"
      end

      def failure_text(error)
        return error.to_s unless error.is_a?(Hash)

        message = error["message"]
        text = message.is_a?(String) ? message : JSON.generate(error)
        metadata = error["metadata"]
        raw = metadata["raw"] if metadata.is_a?(Hash)
        raw ? "#{text}\n#{raw}" : text
      end

      def history(request, &normalize)
        Transform.history(request.messages, provider: provider, api: api, model: request.model, images: @images,
                          &normalize)
      end

      def clean(text) = text.scrub("")

      def data_url(image) = "data:#{image.mime_type};base64,#{image.data}"

      # Pi's shortHash, so that the ids tlruby makes are the ids Pi makes.
      def short_hash(text)
        first = 0xdeadbeef
        second = 0x41c6ce57
        text.encode(Encoding::UTF_16LE).unpack("v*").each do |unit|
          first = ((first ^ unit.to_i) * 2_654_435_761) & 0xffffffff
          second = ((second ^ unit.to_i) * 1_597_334_677) & 0xffffffff
        end
        first = mix(first, second)
        second = mix(second, first)
        second.to_s(36) + first.to_s(36)
      end

      def mix(one, other)
        (((one ^ (one >> 16)) * 2_246_822_507) ^ ((other ^ (other >> 13)) * 3_266_489_909)) & 0xffffffff
      end

      def reasons?(request)
        spec = request.listed
        spec ? spec.reasoning? : OpenAIModels.reasoning?(request.model)
      end

      # The effort to ask for, or nil to say nothing.
      def effort_of(request)
        level = request.thinking or return
        spec = request.listed
        spec ? spec.effort(level) : Effort.openai(level, request.model)
      end

      # A listed model's limit is its own; another's goes by its name.
      def limit_of(request)
        request.listed ? request.max_tokens : OpenAIModels.output_limit(request.model, request.max_tokens)
      end
    end

    # A client of the Chat Completions protocol, which most servers speak.
    class OpenAICompletions < OpenAIClient
      API = "openai-completions"
      # The fields a server streams reasoning in, in the order Pi prefers them.
      REASONING_FIELDS = %w[reasoning_content reasoning reasoning_text].freeze
      # Servers that refuse `store`, and those that only know `max_tokens`, as
      # Pi tells them by their address.
      NO_STORE = %w[
        integrate.api.nvidia.com cerebras.ai api.x.ai api.together.ai api.together.xyz chutes.ai deepseek.com
        api.z.ai open.bigmodel.cn api.moonshot. opencode.ai api.cloudflare.com gateway.ai.cloudflare.com
        api.ant-ling.com
      ].freeze
      OLD_TOKEN_FIELD = %w[
        chutes.ai deepseek.com api.moonshot. gateway.ai.cloudflare.com api.together.ai api.together.xyz
        integrate.api.nvidia.com api.ant-ling.com api.z.ai open.bigmodel.cn
      ].freeze

      def api = API

      private

      def path = "chat/completions"

      def status_error(status, body) = "#{status}: #{body}"

      def read(response, message, &emit)
        reply = Reply.new(message, openrouter: @openrouter, &emit)
        each_event(response) { |chunk| reply.chunk(chunk) }
        reply.finish
      end

      def at?(hosts) = hosts.any? { |host| @base_url.downcase.include?(host) }

      # Every server is asked with `reasoning_effort`. Not sent yet: the other
      # fields Pi's thinkingFormat names, `reasoning` for OpenRouter and
      # `thinking` for DeepSeek.
      def payload(request)
        system = request.system_prompt.to_s
        # Only OpenAI's own server is sure to know the developer role.
        role = reasons?(request) && at?(["api.openai.com"]) ? "developer" : "system"
        messages = system.empty? ? [] : [{ role: role, content: clean(system) }] #: Array[Hash[Symbol, json]]
        messages.concat(messages_of(history(request) { |id, _| call_id(id) }))
        cache_key = request.prompt_cache_key&.strip
        cache_key = nil if cache_key&.empty?
        host = @uri.hostname.to_s.downcase
        cache_key = nil unless %w[api.openai.com api.mistral.ai 127.0.0.1 localhost ::1].include?(host)
        body = {
          model: request.model, messages: messages, stream: true, stream_options: { include_usage: true },
          prompt_cache_key: cache_key,
          store: at?(NO_STORE) ? nil : false, tools: request.tools.empty? ? nil : tools(request.tools)
        }.compact
        effort = effort_of(request)
        body[:reasoning_effort] = effort if effort
        field = at?(OLD_TOKEN_FIELD) ? :max_tokens : :max_completion_tokens
        body.merge(field => limit_of(request))
      end

      # At most 40 characters, and one id per call also for ids of the Responses
      # protocol, "call|item".
      def call_id(id)
        return id[0, 40].to_s unless id.include?("|")

        call, item = id.split("|", 2).map { |part| part.gsub(/[^a-zA-Z0-9_-]/, "_") }
        combined = item.to_s.empty? ? call.to_s : "#{call}_#{item}"
        return combined if combined.length <= 40

        hash = short_hash(id)[0, 8].to_s
        "#{call.to_s[0, 39 - hash.length]}_#{hash}"
      end

      def messages_of(history)
        groups = history.chunk_while { |a, b| a.is_a?(ToolResultMessage) && b.is_a?(ToolResultMessage) }
        groups.flat_map do |group|
          first = group.first
          case first
          when UserMessage then [user(first)].compact
          when AssistantMessage then [assistant(first)].compact
          else results(group)
          end
        end
      end

      def user(turn)
        content = turn.content
        return { role: "user", content: clean(content) } if content.is_a?(String)

        parts = content.filter_map { |block| part(block) }
        { role: "user", content: parts } unless parts.empty?
      end

      def part(block)
        case block
        when Text then { type: "text", text: clean(block.text) } unless block.text.empty?
        when Image then { type: "image_url", image_url: { url: data_url(block) } }
        end
      end

      def assistant(turn)
        texts = turn.content.filter_map { |block| block.text if block.is_a?(Text) && !block.text.strip.empty? }
        calls = turn.content.filter_map { |block| function_call(block) if block.is_a?(ToolCall) }
        return if texts.empty? && calls.empty?

        message = { role: "assistant", content: texts.empty? ? nil : clean(texts.join) } #: Hash[Symbol, json]
        message.merge!(reasoning(turn.content.filter_map { |block| block if block.is_a?(Thinking) }))
        message[:tool_calls] = calls unless calls.empty?
        # DeepSeek wants the field on every answer of a model that reasons.
        message[:reasoning_content] ||= "" if at?(["deepseek.com"])
        message
      end

      def function_call(call)
        { id: call.id, type: "function",
          function: { name: call.name, arguments: JSON.generate(call.arguments) } }
      end

      # Reasoning goes back as it came: OpenRouter's details, or the text in the
      # field the server used.
      def reasoning(blocks)
        details = blocks.filter_map { |block| Reply.details(block.signature) }.first
        return { reasoning_details: details } if details

        said = blocks.reject { |block| block.thinking.strip.empty? }
        field = said.first&.signature
        return {} unless field && REASONING_FIELDS.include?(field)

        { field.to_sym => clean(said.map(&:thinking).join("\n")) }
      end

      # The images of all the results follow them in a message of the user's.
      def results(group)
        images = [] #: Array[Image]
        messages = group.filter_map do |result|
          next unless result.is_a?(ToolResultMessage)

          attached = result.content.filter_map { |block| block if block.is_a?(Image) }
          images.concat(attached)
          text = result.content.filter_map { |block| block.text if block.is_a?(Text) }.join("\n")
          text = attached.empty? ? "(no tool output)" : "(see attached image)" if text.strip.empty?
          { role: "tool", content: clean(text), tool_call_id: result.tool_call_id } #: Hash[Symbol, json]
        end
        return messages if images.empty?

        note = { type: "text", text: "Attached image(s) from tool result:" }
        messages << { role: "user", content: [note, *images.map { |image| part(image) }] }
      end

      def tools(tools)
        tools.sort_by(&:name).map do |tool|
          { type: "function",
            function: { name: tool.name, description: tool.description, parameters: tool.parameters } }
        end
      end

      # Turns the chunks into the message and Pi's events.
      class Reply
        # OpenRouter's reasoning_details in a stored signature, or nil.
        def self.details(signature)
          return unless signature&.start_with?("[")

          parsed = JSON.parse(signature)
          parsed if parsed.is_a?(Array) && !parsed.empty? && parsed.all? { |detail| detail?(detail) }
        rescue JSON::ParserError
          # Not this format, as Pi reads it.
          nil
        end

        def self.detail?(detail)
          return false unless detail.is_a?(Hash)

          key = { "reasoning.summary" => "summary", "reasoning.encrypted" => "data",
                  "reasoning.text" => "text" }[detail["type"]]
          !key.nil? && detail[key].is_a?(String)
        end

        def initialize(message, openrouter: false, &emit)
          @openrouter = openrouter
          @message = message
          @emit = emit
          @text = nil
          @thinking = nil
          @details = []
          @by_index = {}
          @by_id = {}
          @closed_tools = {}
          @parsed_tool = nil
          @text_parser = TextToolParser.new(
            on_text: ->(piece) { emit_text(piece) },
            on_thinking: ->(piece) { emit_thinking(piece) },
            on_tool_start: ->(id, name) { start_parsed_tool(id, name) },
            on_tool_delta: ->(json) { delta_parsed_tool(json) },
            on_tool_end: -> { end_parsed_tool }
          )
          @finished = false
        end

        def chunk(chunk)
          return unless chunk.is_a?(Hash)

          identify(chunk)
          counts = chunk["usage"]
          usage(counts) if counts
          choice = chunk["choices"]&.first
          return unless choice

          # Moonshot puts the counts in the choice.
          usage(choice["usage"]) if !counts && choice["usage"]
          stop(choice["finish_reason"]) if choice["finish_reason"]
          delta(choice["delta"]) if choice["delta"]
        end

        def finish
          @text_parser.finish
          @message.content.each { |block| close(block) unless @closed_tools.key?(block) }
          if @text_parser.tool_calls_count.positive? && %w[stop length].include?(@message.stop_reason)
            @message.stop_reason = "toolUse"
          end
          raise @message.error_message.to_s if @message.stop_reason == "error"
          raise "Stream ended without finish_reason" unless @finished
        end

        private

        def identify(chunk)
          @message.response_id ||= chunk["id"]
          model = chunk["model"]
          return unless model.is_a?(String) && !model.empty? && model != @message.model

          @message.response_model ||= model
        end

        # The cached tokens are part of the prompt's count.
        def usage(sent)
          counts = Usage.counted(sent)
          details = counts["prompt_tokens_details"] || {}
          read = details["cached_tokens"] || counts["prompt_cache_hit_tokens"] || counts["cached_tokens"] || 0
          write = details["cache_write_tokens"] || 0
          usage = @message.usage
          # What OpenRouter cannot say is unknown, not the part it does say.
          usage.billed = (@openrouter ? OpenRouter.charged(sent) : Usage.billed_from(sent)) || usage.billed
          usage.input = [0, (counts["prompt_tokens"] || 0) - read - write].max
          usage.output = counts["completion_tokens"] || 0
          usage.cache_read = read
          usage.cache_write = write
          usage.reasoning = counts.dig("completion_tokens_details", "reasoning_tokens") ||
                            counts["reasoning_tokens"] || 0
        end

        def stop(reason)
          @finished = true
          @message.raw_stop_reason = reason
          @message.stop_reason = case reason
                                 when "stop", "end" then "stop"
                                 when "length" then "length"
                                 when "function_call", "tool_calls" then "toolUse"
                                 else
                                   @message.error_message = "Provider finish_reason: #{reason}"
                                   "error"
                                 end
        end

        # Reasoning comes first: a server may put it and the answer in one chunk.
        def delta(delta)
          field = REASONING_FIELDS.find { |name| delta[name].is_a?(String) && !delta[name].empty? }
          think(field, delta[field]) if field
          add_details(delta["reasoning_details"])
          say(delta["content"])
          delta["tool_calls"]&.each { |call| tool_call(call) }
        end

        def think(field, piece)
          block = (@thinking ||= open(Thinking.new("", signature: field), "thinking_start"))
          block.append(piece)
          emit("thinking_delta", block, delta: piece)
        end

        def say(piece)
          return unless piece.is_a?(String) && !piece.empty?

          @text_parser.push(piece)
        end

        def emit_text(piece)
          block = (@text ||= open(Text.new(""), "text_start"))
          block.append(piece)
          emit("text_delta", block, delta: piece)
        end

        def start_parsed_tool(id, name)
          @parsed_tool = open(ToolCall.new(id: id.to_s, name: name), "toolcall_start")
        end

        def emit_thinking(piece)
          return if piece.empty?

          block = @thinking ||= open(Thinking.new(""), "thinking_start")
          block.thinking << piece
          emit("thinking_delta", block, delta: piece)
        end

        def delta_parsed_tool(json)
          block = @parsed_tool or return
          block.append(json)
          emit("toolcall_delta", block, delta: json)
        end

        def end_parsed_tool
          block = @parsed_tool or return
          @parsed_tool = nil
          @closed_tools[block] = true
          close(block)
        end

        # Pieces of one entry are joined; entries are told apart by their index.
        def add_details(details)
          return unless details.is_a?(Array)

          details.each do |detail|
            next unless detail.is_a?(Hash)

            # A piece may carry only the signature of a text.
            detail = detail.merge("text" => "") if detail["type"] == "reasoning.text" && !detail["text"]
            next unless Reply.detail?(detail)

            @thinking ||= open(Thinking.new("", signature: ""), "thinking_start")
            join(detail)
          end
        end

        def join(detail)
          last = @details.last
          key = { "reasoning.text" => "text", "reasoning.summary" => "summary" }[detail["type"]]
          same = last && key && last["type"] == detail["type"] &&
                 (!detail["index"] || !last["index"] || detail["index"] == last["index"])
          return @details << detail.dup unless same

          last[key] += detail[key]
          %w[signature id format index].each do |name|
            last[name] = detail[name] if last[name].to_s.empty? && detail[name]
          end
        end

        # A call is found by its index, else by its id. A server may leave out
        # either.
        def tool_call(piece)
          index = piece["index"]
          id = piece["id"].to_s
          function = piece["function"] || {}
          block = (index && @by_index[index]) || (!id.empty? && @by_id[id]) ||
                  open(ToolCall.new(id: id, name: function["name"].to_s), "toolcall_start")
          @by_index[index] ||= block if index
          @by_id[id] = block unless id.empty?
          block.id = id if block.id.empty?
          block.name = function["name"].to_s if block.name.empty?
          arguments = function["arguments"].to_s
          block.append(arguments) unless arguments.empty?
          emit("toolcall_delta", block, delta: arguments)
        end

        def open(block, type)
          @message.content << block
          emit(type, block)
          block
        end

        def close(block)
          case block
          when Text then emit("text_end", block, content: block.text)
          when Thinking
            block.signature = JSON.generate(@details) unless @details.empty?
            emit("thinking_end", block, content: block.thinking)
          when ToolCall
            # Without an id a result could not name its call.
            block.id = "call_#{SecureRandom.hex(12)}" if block.id.empty?
            block.finish
            emit("toolcall_end", block, tool_call: block)
          end
        end

        def emit(type, block, delta: nil, content: nil, tool_call: nil)
          @emit.call(Event.new(type: type, message: @message, content_index: @message.content.index(block),
                               delta: delta, content: content, tool_call: tool_call))
        end
      end
    end
  end
end
