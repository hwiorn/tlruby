# frozen_string_literal: true

# The message and event shapes, and the JSON repair rules, are adapted from Pi
# (packages/ai/src/types.ts, utils/json-parse.ts and utils/streaming-json.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require "strscan"
require_relative "retry"

module TLRuby
  module LLM
    def self.now_ms = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)

    class Text
      # @dynamic text, text=, signature, signature=
      attr_accessor :text, :signature

      # +signature+ is what the server said about the block, to be sent back:
      # Pi's textSignature.
      def initialize(text, signature: nil)
        @text = +text
        @signature = signature
      end

      def append(piece)
        @text << piece
      end

      def to_h = { type: "text", text: @text, textSignature: @signature }.compact
    end

    class Thinking
      # @dynamic thinking, thinking=, signature, signature=, redacted
      attr_accessor :thinking, :signature
      attr_reader :redacted

      def initialize(thinking, signature: nil, redacted: false)
        @thinking = +thinking
        @signature = signature && +signature
        @redacted = redacted
      end

      def append(piece)
        @thinking << piece
      end

      def sign(piece)
        @signature = "#{@signature}#{piece}"
      end

      def to_h
        { type: "thinking", thinking: @thinking, thinkingSignature: @signature,
          redacted: @redacted || nil }.compact
      end
    end

    class ToolCall
      # @dynamic id, id=, name, name=, arguments_error
      attr_accessor :id, :name
      attr_reader :arguments_error

      def initialize(id:, name:, arguments: {})
        @id = id
        @name = name
        @arguments = arguments
      end

      def with_id(id) = ToolCall.new(id: id, name: @name, arguments: arguments)

      # The arguments' JSON text as far as it has arrived.
      def json = @partial.to_s

      # Puts +text+ in place of the pieces so far.
      def json=(text)
        @partial = +text
      end

      # Takes the next piece of the arguments' JSON text.
      def append(piece)
        (@partial ||= +"") << piece
      end

      # While the arguments stream in, what has arrived so far. It is read only
      # when asked for, so a stream costs no parsing until the call ends.
      def arguments
        partial = @partial
        partial ? ToolJSON.partial(partial) : @arguments
      end

      def finish
        partial = @partial
        return unless partial

        @arguments, @arguments_error = ToolJSON.parse_arguments(partial)
        @partial = nil
      end

      def to_h
        { type: "toolCall", id: @id, name: @name, arguments: arguments, argumentsError: @arguments_error }.compact
      end
    end

    class Image
      # @dynamic data, mime_type
      attr_reader :data, :mime_type

      def initialize(data:, mime_type:)
        @data = data
        @mime_type = mime_type
      end

      def to_h = { type: "image", data: @data, mimeType: @mime_type }
    end

    # Token counts, and what they cost where the provider or the price of the
    # model tells.
    class Usage
      NO_COST = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 }.freeze

      # @dynamic input, input=, output, output=, cache_read, cache_read=, cache_write, cache_write=
      # @dynamic cache_write_1h, cache_write_1h=, reasoning, reasoning=
      attr_accessor :input, :output, :cache_read, :cache_write, :cache_write_1h, :reasoning

      # In dollars, as Pi records it; nil when the price is not known.
      # @dynamic cost, cost=
      attr_accessor :cost

      # The dollars the provider said it charged, when it did.
      # @dynamic billed, billed=
      attr_accessor :billed

      # @dynamic estimated, estimated=
      # Set when the provider sent no counts and these are guessed.
      attr_accessor :estimated

      def initialize
        @input = @output = @cache_read = @cache_write = 0
      end

      # A provider's counts with nil for what is no number to add up, such as
      # 1e999, which reads as Infinity, or a number written as a text.
      def self.counted(value)
        case value
        when Hash then value.to_h { |key, member| [key, counted(member)] }
        when Integer then value
        when Float then value if value.finite?
        end
      end

      # Extracts protocol-reported dollar cost from a provider's usage payload
      # (OpenRouter, LiteLLM, Anthropic/OpenAI-compatible billing proxies, etc.).
      def self.billed_from(sent)
        return unless sent.is_a?(Hash)

        raw = if sent["is_byok"] == true
                sent.dig("cost_details", "upstream_inference_cost")
              end
        raw ||= begin
          c = sent["cost"]
          c.is_a?(Hash) ? (c["total"] || c["total_cost"]) : c
        end
        raw ||= sent["total_cost"] || sent["cost_usd"] || sent["total_cost_usd"] ||
                sent.dig("cost_details", "total") || sent.dig("cost_details", "upstream_inference_cost") ||
                sent["estimated_cost"]
        value = raw.is_a?(String) && raw.match?(/\A\d+(?:\.\d+)?\z/) ? raw.to_f : raw
        value.to_f if value.is_a?(Numeric) && value.finite? && value >= 0
      end

      # Sets +cost+: what the provider charged, else the listed price of the
      # tokens by +spec+; with neither it stays unknown. The parts are those of
      # the listed price, and a charged total is marked, both as in Pi.
      def price(spec)
        listed = spec&.cost_of(self)
        charged = billed
        self.cost = charged ? (listed || NO_COST).merge(total: charged, totalFromProvider: true) : listed
      end

      # Adds what another request counted. The charges have a sum only while the
      # charge of every request that counted anything is known.
      def add(other)
        return if other.empty?

        charged = other.billed
        so_far = billed
        self.billed = empty? ? charged : so_far && charged && (so_far + charged)
        self.input += other.input
        self.output += other.output
        self.cache_read += other.cache_read
        self.cache_write += other.cache_write
      end

      # Whether it holds neither a count nor a charge.
      def empty? = !billed && [input, output, cache_read, cache_write].all?(&:zero?)

      def to_h
        effective_cost = cost || (billed ? NO_COST.merge(total: billed, totalFromProvider: true) : NO_COST)
        { input: input, output: output, cacheRead: cache_read, cacheWrite: cache_write, cacheWrite1h: cache_write_1h,
          reasoning: reasoning, estimated: estimated, totalTokens: input + output + cache_read + cache_write,
          cost: effective_cost }.compact
      end
    end

    class UserMessage
      # @dynamic content, timestamp, origin, prompt_source, queue_op_id, queue_seq
      attr_reader :content, :timestamp, :origin, :prompt_source, :queue_op_id, :queue_seq

      def initialize(content:, timestamp: LLM.now_ms, origin: nil, prompt_source: nil,
                     queue_op_id: nil, queue_seq: nil)
        @content = content
        @timestamp = timestamp
        @origin = origin
        @prompt_source = prompt_source
        @queue_op_id = queue_op_id
        @queue_seq = queue_seq
      end

      # The message as a session records it, in Pi's shape.
      def to_h
        content = @content
        content = content.map(&:to_h) unless content.is_a?(String)
        { role: "user", content: content, timestamp: @timestamp }
      end
    end

    class ToolResultMessage
      # @dynamic tool_call_id, tool_name, content, is_error, timestamp, details
      attr_reader :tool_call_id, :tool_name, :content, :is_error, :timestamp, :details

      # +details+ is for the screen and the session, never for the model.
      def initialize(tool_call_id:, tool_name:, content:, is_error: false, timestamp: LLM.now_ms, details: {})
        @tool_call_id = tool_call_id
        @tool_name = tool_name
        @content = content
        @is_error = is_error
        @timestamp = timestamp
        @details = details
      end

      def with_id(id)
        ToolResultMessage.new(tool_call_id: id, tool_name: tool_name, content: content, is_error: is_error,
                              timestamp: timestamp, details: details)
      end

      # The message as a session records it, in Pi's shape.
      def to_h
        { role: "toolResult", toolCallId: @tool_call_id, toolName: @tool_name, content: @content.map(&:to_h),
          details: (@details unless @details.empty?), isError: @is_error, timestamp: @timestamp }.compact
      end
    end

    class AssistantMessage
      # @dynamic content, content=, response_model, response_model=, response_id, response_id=
      # @dynamic stop_reason, stop_reason=, raw_stop_reason, raw_stop_reason=, error_message, error_message=
      # @dynamic duration_ms, duration_ms=, api, provider, model, usage, timestamp
      attr_accessor :content, :response_model, :response_id, :stop_reason, :raw_stop_reason, :error_message,
                    :duration_ms
      attr_reader :api, :provider, :model, :usage, :timestamp

      # What the server answered with when it refused the request, for the run to
      # decide by. It is no part of the session record.
      # @dynamic failure, failure=
      attr_accessor :failure

      def initialize(model:, content: [], stop_reason: "pending", provider: "anthropic", api: "anthropic-messages")
        @model = model
        @content = content
        @stop_reason = stop_reason
        @provider = provider
        @api = api
        @usage = Usage.new
        @timestamp = LLM.now_ms
      end

      def with_content(content)
        copy = dup
        copy.content = content
        copy
      end

      def to_h
        { role: "assistant", content: content.map(&:to_h), api: api, provider: provider, model: model,
          responseModel: response_model, responseId: response_id, usage: usage.to_h, stopReason: stop_reason,
          rawStopReason: raw_stop_reason, errorMessage: error_message, timestamp: timestamp,
          durationMs: duration_ms }.compact
      end
    end

    class Event
      # @dynamic type, message, content_index, delta, content, tool_call, reason
      attr_reader :type, :message, :content_index, :delta, :content, :tool_call, :reason

      def initialize(type:, message:, content_index: nil, delta: nil, content: nil, tool_call: nil, reason: nil)
        @type = type
        @message = message
        @content_index = content_index
        @delta = delta
        @content = content
        @tool_call = tool_call
        @reason = reason
      end

      def to_h
        key = { "done" => :message, "error" => :error }.fetch(type, :partial)
        fields = { type: type, contentIndex: content_index, delta: delta, content: content,
                   toolCall: tool_call&.to_h, reason: reason }.compact
        fields.merge(key => message.to_h)
      end
    end

    class Request
      # What a reply may take where nothing says more: the smallest output
      # limit of current Claude models.
      MAX_TOKENS = 64_000

      # @dynamic model, messages, system_prompt, tools, max_tokens, on_payload, thinking, signal, retries, spec, prompt_cache_key
      attr_reader :model, :messages, :system_prompt, :tools, :max_tokens
      # A client calls this with the body it is about to send.
      attr_reader :on_payload
      # Pi's thinking level, or nil to send nothing about thinking.
      attr_reader :thinking
      # What cancels the request, and whether a refused one is sent again.
      attr_reader :signal, :retries
      # What the model catalog says of the model, or nil.
      attr_reader :spec
      # Stable routing key for provider prompt caching (e.g. OpenAI Responses), or nil.
      attr_reader :prompt_cache_key

      def initialize(model:, messages:, system_prompt: nil, tools: [], max_tokens: MAX_TOKENS, on_payload: nil,
                     thinking: nil, signal: nil, retries: Retry.new, spec: nil, prompt_cache_key: nil)
        @spec = spec
        @model = model
        @messages = messages
        @system_prompt = system_prompt
        @tools = tools
        @max_tokens = max_tokens
        @on_payload = on_payload
        @thinking = thinking
        @signal = signal
        @retries = retries
        @prompt_cache_key = prompt_cache_key
      end

      # The spec of a model the catalog lists. One it does not list keeps the
      # rules of its name.
      def listed
        spec = @spec
        spec if spec && !spec.note
      end
    end

    # Repairs and reads the JSON a model writes, including unfinished JSON.
    module ToolJSON
      STRING = /"(?:[^"\\]|\\.)*"/m
      STRING_PIECE = /"(?:[^"\\]|\\.)*"?/m
      # A cheap test that skips the repair for the usual, already valid text.
      NEEDS_REPAIR = /\\(?![u"\\\/bfnrt])|\\u(?!\h{4})|[\x00-\x1f]/
      LITERALS = { "true" => true, "false" => false, "null" => nil }.freeze
      NOTHING = Object.new
      # Deeper arguments could not be written again once a message, a request or
      # an event holds them: JSON.generate stops at 100.
      MAX_DEPTH = 64

      # Escapes raw control characters and doubles the backslash of an invalid
      # escape inside strings. Ruby's parser reads "\H" as "H" without it.
      def self.repair(text)
        return text unless text.match?(NEEDS_REPAIR)

        text.gsub(STRING_PIECE) do |string|
          string.gsub(/\\(u\h{4}|["\\\/bfnrt])?|[\x00-\x1f]/) { |hit| escape(hit) }
        end
      end

      # Returns the arguments of a finished tool call and, when they cannot be
      # read, no arguments and the reason.
      def self.parse_arguments(text)
        return [{}, nil] if text.strip.empty?

        value = JSON.parse(repair(text), max_nesting: MAX_DEPTH)
        return failed("Tool arguments must be a JSON object", text) unless value.is_a?(Hash)
        return failed("Tool arguments hold a number too large for JSON", text) unless finite?(value)

        [value, nil]
      rescue JSON::ParserError => error
        failed(error.message, text)
      end

      # What can be read of unfinished arguments, up to the first part that
      # cannot be. Never raises on bad text.
      def self.partial(text)
        scanner = StringScanner.new(text)
        return object(scanner, 1) if scanner.skip(/\s*\{/)

        empty = {} #: Hash[String, json]
      end

      # A number such as 1e999 is read as Infinity, which JSON cannot hold.
      def self.finite?(value)
        case value
        when Hash then value.each_value.all? { |member| finite?(member) }
        when Array then value.all? { |member| finite?(member) }
        when Float then value.finite?
        else true
        end
      end

      def self.escape(hit)
        return hit if hit.length > 1

        hit == "\\" ? "\\\\" : JSON.generate(hit).delete_prefix('"').delete_suffix('"')
      end

      def self.failed(reason, text) = [{}, "#{reason}\n\nReceived arguments:\n#{text}"]

      def self.value(scanner, depth)
        scanner.skip(/[\s,:]*/)
        read = if scanner.skip(/\{/) then depth < MAX_DEPTH ? object(scanner, depth + 1) : NOTHING
               elsif scanner.skip(/\[/) then depth < MAX_DEPTH ? array(scanner, depth + 1) : NOTHING
               elsif scanner.skip(/"/) then string(scanner)
               elsif (digits = scanner.scan(/-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/)) then number(digits)
               else
                 literal(scanner.scan(/[a-z]+/).to_s)
               end
        # Nothing after what cannot be read belongs where it seems to.
        scanner.terminate if read.equal?(NOTHING)
        read
      end

      def self.object(scanner, depth)
        result = {} #: Hash[String, json]
        loop do
          scanner.skip(/[\s,]*/)
          break if scanner.skip(/\}/)

          # A member whose key or value has not arrived is left out.
          key = scanner.scan(STRING) or break
          name = decode(key.delete_prefix('"').delete_suffix('"'))
          if name.equal?(NOTHING)
            scanner.terminate
            break
          end

          member = value(scanner, depth)
          break if member.equal?(NOTHING)

          result[name] = member
        end
        result
      end

      def self.array(scanner, depth)
        result = [] #: Array[json]
        loop do
          scanner.skip(/[\s,]*/)
          break if scanner.skip(/\]/)

          element = value(scanner, depth)
          break if element.equal?(NOTHING)

          result << element
        end
        result
      end

      def self.string(scanner)
        body = scanner.scan(/(?:[^"\\]|\\.)*/m).to_s
        return decode(body) if scanner.skip(/"/)

        # An escape cut off at the end, and the first half of a character
        # written as two, wait for the rest.
        decode(body.sub(/(?<!\\)(?:\\\\)*\K(?:\\u[dD][89abAB]\h\h)?(?:\\u\h{0,3})?\z/, ""))
      end

      def self.number(digits)
        read = JSON.parse(digits)
        read.is_a?(Float) && !read.finite? ? NOTHING : read
      rescue JSON::ParserError
        NOTHING
      end

      def self.literal(word)
        name = LITERALS.keys.find { |literal| !word.empty? && literal.start_with?(word) }
        name ? LITERALS[name] : NOTHING
      end

      def self.decode(body)
        JSON.parse(repair("\"#{body}\""))
      rescue JSON::ParserError
        NOTHING
      end

      private_class_method :finite?, :escape, :failed, :value, :object, :array, :string, :number, :literal, :decode
    end
  end
end
