# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "message"

module TLRuby
  module LLM
    # Incrementally extracts tool calls embedded in plain text streams (e.g.,
    # DeepSeek/Qwen XML or marker-based tool calls), strips protocol wrapper
    # tags (<version>, <message>, <tool>, <tool_call>), and suppresses
    # hallucinated <result>/<error> blocks that follow a tool call.
    class TextToolParser
      OPEN_TAGS = %w[
        <version>
        <message>
        <tool>
        <tool_call>
        <｜tool▁calls▁begin｜>
        <｜tool▁call▁begin｜>
        <|python_tag|>
        <|tool_call>
        <start_of_turn>call:
        <function=
        [TOOL_CALLS]
        ```tool_code
        call:
      ].freeze

      TRIGGER_CHARS = "<[`c"

      POST_TOOL_SUPPRESS = %w[
        <result>
        <error>
        </tool>
        </tool_call>
        </message>
        <｜tool▁calls▁end｜>
        <|eom_id|>
        <|eot_id|>
        <end_of_turn>
      ].freeze

      SELF_CLOSING_NOISE = %w[
        </tool>
        </tool_call>
        </message>
        <｜tool▁calls▁end｜>
        <|eom_id|>
        <|eot_id|>
        <end_of_turn>
      ].freeze

      attr_reader :tool_calls_count

      def initialize(on_text:, on_tool_start:, on_tool_delta:, on_tool_end:)
        @on_text = on_text
        @on_tool_start = on_tool_start
        @on_tool_delta = on_tool_delta
        @on_tool_end = on_tool_end
        @state = :text #: Symbol
        @buf = +""
        @suppress_end = nil #: String?
        @tool_end = nil #: String?
        @tool_alt_ends = [] #: Array[String]
        @tool_started = false
        @tool_id = nil #: String?
        @tool_name = nil #: String?
        @saw_tool = false
        @tool_calls_count = 0
      end

      def push(piece)
        return if piece.nil? || piece.empty?

        @buf << piece
        process
      end

      def finish
        case @state
        when :text, :message
          emit_text(@buf) unless @buf.empty?
        when :tool
          finalize_tool(truncated: true)
        end
        @buf.clear
      end

      private

      def process
        loop do
          before_len = @buf.length
          case @state
          when :text
            break if step_text == :wait
          when :message then step_message
          when :suppress then step_suppress
          when :tool then step_tool
          end
          break if @buf.empty? || @buf.length == before_len
        end
      end

      def step_text
        idx = next_trigger_index
        unless idx
          emit_text(@buf)
          @buf.clear
          return
        end

        if idx.positive?
          emit_text(@buf.byteslice(0, idx).to_s)
          @buf = +@buf.byteslice(idx..).to_s
        end

        candidates = @saw_tool ? OPEN_TAGS + POST_TOOL_SUPPRESS : OPEN_TAGS
        matched = candidates.find { |tag| @buf.start_with?(tag) }
        if matched
          return :wait if handle_open_tag(matched) == :wait
          return
        end

        # If @buf is a strict prefix of any candidate tag, wait for more data.
        return if candidates.any? { |tag| tag.start_with?(@buf) }

        # Not a recognized tag: emit the trigger character and continue scanning.
        emit_text(@buf.byteslice(0, 1).to_s)
        @buf = +@buf.byteslice(1..).to_s
        nil
      end

      def next_trigger_index
        best = nil #: Integer?
        TRIGGER_CHARS.each_char do |ch|
          pos = @buf.byteindex(ch)
          best = pos if pos && (!best || pos < best)
        end
        best
      end

      def handle_open_tag(tag)
        @buf = +@buf.byteslice(tag.bytesize..).to_s
        case tag
        when "<version>"
          @state = :suppress
          @suppress_end = "</version>"
        when "<message>"
          @state = :message
        when "<result>"
          @state = :suppress
          @suppress_end = "</result>"
        when "<error>"
          @state = :suppress
          @suppress_end = "</error>"
        when *SELF_CLOSING_NOISE
          # Stray closing tag after a tool call: discard and stay in :text.
          @state = :text
        when "<｜tool▁calls▁begin｜>"
          @saw_tool = true
          @state = :text
        when "<tool>"
          start_tool_block("</tool>")
        when "<tool_call>"
          start_tool_block("</tool_call>")
        when "<｜tool▁call▁begin｜>"
          start_tool_block("<｜tool▁call▁end｜>")
        when "<|python_tag|>"
          start_tool_block("<|eom_id|>", alt_ends: ["<|eot_id|>"])
        when "<|tool_call>"
          start_tool_block("<tool_call|>")
        when "<start_of_turn>call:"
          @buf = +"call:#{@buf}"
          start_tool_block("<end_of_turn>")
        when "call:"
          # Only treat bare "call:" as a tool call when followed by identifier + "{".
          if @buf.match?(/\A[a-zA-Z0-9_.-]+\{/)
            @buf = +"call:#{@buf}"
            start_tool_block("}", alt_ends: ["<end_of_turn>", "<tool_call|>"], include_end: true)
          elsif @buf.match?(/\A[a-zA-Z0-9_.-]*\z/)
            @buf = +"call:#{@buf}"
            return :wait
          else
            emit_text("call:")
          end
        when "<function="
          @buf = +"<function=#{@buf}"
          start_tool_block("</function>")
        when "[TOOL_CALLS]"
          start_tool_block("<|eos|>", alt_ends: ["\n\n"])
        when "```tool_code"
          start_tool_block("```")
        end
        nil
      end

      def step_message
        end_tag = "</message>"
        idx = @buf.byteindex("<")
        unless idx
          emit_text(@buf)
          @buf.clear
          return
        end

        if idx.positive?
          emit_text(@buf.byteslice(0, idx).to_s)
          @buf = +@buf.byteslice(idx..).to_s
        end

        if @buf.start_with?(end_tag)
          @buf = +@buf.byteslice(end_tag.bytesize..).to_s
          @state = :text
          return
        end

        return if end_tag.start_with?(@buf)

        emit_text("<")
        @buf = +@buf.byteslice(1..).to_s
      end

      def step_suppress
        end_tag = @suppress_end or return
        idx = @buf.byteindex(end_tag)
        if idx
          @buf = +@buf.byteslice((idx + end_tag.bytesize)..).to_s
          @suppress_end = nil
          @state = :text
          return
        end

        # Keep only enough tail that could be a partial prefix of end_tag.
        keep = end_tag.bytesize - 1
        @buf = +@buf.byteslice(-keep, keep).to_s.scrub("") if @buf.bytesize > keep
      end

      def start_tool_block(end_tag, alt_ends: [], include_end: false)
        @state = :tool
        @tool_end = end_tag
        @tool_alt_ends = alt_ends
        @tool_include_end = include_end
        @tool_started = false
        @tool_id = "call_#{SecureRandom.hex(12)}"
        @tool_name = nil
      end

      def step_tool
        end_tag = @tool_end or return
        try_start_tool_early
        ends = [end_tag, *@tool_alt_ends]
        hit_idx = nil #: Integer?
        hit_tag = nil #: String?
        ends.each do |candidate|
          pos = @buf.byteindex(candidate)
          if pos && (!hit_idx || pos < hit_idx)
            hit_idx = pos
            hit_tag = candidate
          end
        end
        return unless hit_idx && hit_tag

        take = @tool_include_end && hit_tag == "}" ? hit_idx + hit_tag.bytesize : hit_idx
        body = @buf.byteslice(0, take).to_s
        @buf = +@buf.byteslice((hit_idx + hit_tag.bytesize)..).to_s
        finalize_tool(body: body, truncated: false)
        @saw_tool = true
        @state = :text
      end

      def try_start_tool_early
        return if @tool_started

        name = extract_tool_name(@buf)
        return unless name && !name.empty?

        @tool_name = name
        @tool_started = true
        @on_tool_start.call(@tool_id, name)
      end

      def extract_tool_name(body)
        if (m = body.match(%r{<name>\s*([^<\s]+)\s*</name>}m))
          return m[1]
        end
        if (m = body.match(/<function=([^>\s]+)>/))
          return m[1]
        end
        if (m = body.match(/"name"\s*:\s*"([^"]+)"/))
          return m[1]
        end
        if (m = body.match(/function<｜tool▁sep｜>([^\s\n`]+)/))
          return m[1]
        end
        if (m = body.match(/\A\s*call:([a-zA-Z0-9_.-]+)\{/))
          return m[1]
        end
        if (m = body.match(/\A\s*([a-zA-Z0-9_.-]+)\(/))
          return m[1]
        end
        nil
      end

      def finalize_tool(body: @buf, truncated: false)
        # Handle [TOOL_CALLS] [...] JSON array with multiple calls.
        stripped = body.strip
        if stripped.start_with?("[")
          calls = parse_json_array(stripped)
          if calls
            calls.each do |entry|
              next unless entry.is_a?(Hash)

              n = (entry["name"] || entry.dig("function", "name")).to_s
              next if n.empty?

              a = entry["arguments"] || entry["parameters"] || entry["input"] || entry.dig("function", "arguments") || {}
              a = parse_json_args(a) if a.is_a?(String)
              emit_complete_tool(n, a.is_a?(Hash) ? a : {})
            end
            return
          end
        end

        name, args = parse_tool_body(body)
        name ||= @tool_name
        return unless name && !name.empty?

        unless @tool_started
          @tool_name = name
          @tool_started = true
          @on_tool_start.call(@tool_id, name)
        end

        json = JSON.generate(args)
        @on_tool_delta.call(json) unless json.empty?
        @on_tool_end.call
        @tool_calls_count += 1
      ensure
        @tool_started = false
        @tool_id = nil
        @tool_name = nil
        @tool_end = nil
        @tool_alt_ends = []
        @tool_include_end = false
      end

      def emit_complete_tool(name, args)
        id = "call_#{SecureRandom.hex(12)}"
        @on_tool_start.call(id, name)
        json = JSON.generate(args)
        @on_tool_delta.call(json) unless json.empty?
        @on_tool_end.call
        @tool_calls_count += 1
      end

      def parse_tool_body(body)
        stripped = body.strip

        # 1. DeepSeek marker format: function<｜tool▁sep｜>name\n```json\n{...}\n```
        if (m = stripped.match(/\A(?:function)?<｜tool▁sep｜>([^\s\n`]+)\s*(?:```(?:json)?\s*)?(\{.*\})\s*(?:```)?\z/m))
          return [m[1], parse_json_args(m[2].to_s)]
        end

        # 2. Gemma call:name{...}
        if (m = stripped.match(/\Acall:([a-zA-Z0-9_.-]+)(\{.*\})\z/m))
          return [m[1], parse_gemma_object(m[2].to_s)]
        end

        # 3. Llama <function=name>{...}</function>
        if (m = stripped.match(/\A<function=([^>\s]+)>(\{.*\})<\/function>\z/m))
          return [m[1], parse_json_args(m[2].to_s)]
        end

        # 4. JSON object inside <tool_call>...</tool_call> or <|python_tag|>...
        if stripped.start_with?("{")
          parsed = parse_json_object(stripped)
          if parsed
            name = parsed["name"] || parsed.dig("function", "name")
            args = parsed["arguments"] || parsed["parameters"] || parsed["input"] ||
                   parsed.dig("function", "arguments") || {}
            args = parse_json_args(args) if args.is_a?(String)
            return [name.to_s, args.is_a?(Hash) ? args : {}]
          end
        end

        # 5. Qwen3-Coder <function=name><parameter=key>val</parameter></function>
        if (m = stripped.match(/\A<function=([^>\s]+)>(.*)<\/function>\z/m))
          args = {} #: Hash[String, untyped]
          m[2].to_s.scan(%r{<parameter=([^>\s]+)>(.*?)</parameter>}m) do |key, val|
            args[key.to_s] = coerce_value(val.to_s.strip)
          end
          return [m[1], args]
        end

        # 6. Pythonic call: name(k="v", n=42) (Llama <|python_tag|> / Gemma tool_code)
        if (m = stripped.match(/\A([a-zA-Z0-9_.-]+)\((.*)\)\z/m))
          return [m[1], parse_python_kwargs(m[2].to_s)]
        end

        # 7. XML <name>tool</name><arg>val</arg>... (plus unclosed trailing tag if truncated)
        name = nil #: String?
        args = {} #: Hash[String, untyped]
        last_end = 0
        stripped.scan(%r{<([a-zA-Z0-9_.-]+)>(.*?)</\1>}m) do |tag, val|
          last_end = Regexp.last_match&.end(0) || last_end
          if tag == "name"
            name = val.to_s.strip
          else
            args[tag.to_s] = coerce_value(val.to_s.strip)
          end
        end
        tail = stripped[last_end..].to_s
        if name && (m = tail.match(/\A\s*<([a-zA-Z0-9_.-]+)>(.+)\z/m))
          tag = m[1].to_s
          args[tag] = coerce_value(m[2].to_s.strip) unless tag == "name"
        end
        [name, args]
      end

      def parse_json_array(text)
        parsed = JSON.parse(text)
        parsed if parsed.is_a?(Array)
      rescue JSON::ParserError
        nil
      end

      def parse_gemma_object(text)
        normalized = text
                     .gsub(/<escape>(.*?)<escape>/m) { JSON.generate(Regexp.last_match(1).to_s) }
                     .gsub(/<\|"\|>(.*?)<\|"\|>/m) { JSON.generate(Regexp.last_match(1).to_s) }
                     .gsub(/([{,]\s*)([a-zA-Z0-9_.-]+)\s*:/) { "#{Regexp.last_match(1)}#{JSON.generate(Regexp.last_match(2))}:" }
        parse_json_args(normalized)
      end

      def parse_python_kwargs(text)
        args = {} #: Hash[String, untyped]
        text.scan(/([a-zA-Z0-9_]+)\s*=\s*("(?:\\.|[^"])*"|'(?:\\.|[^'])*'|\[[^\]]*\]|\{[^}]*\}|[^,\s)]+)/m) do |k, v|
          raw = v.to_s
          val = if (raw.start_with?('"') && raw.end_with?('"')) || (raw.start_with?("'") && raw.end_with?("'"))
                  raw[1...-1].to_s.gsub('\\"', '"').gsub("\\'", "'")
                else
                  coerce_value(raw)
                end
          args[k.to_s] = val
        end
        args
      end

      def parse_json_object(text)
        parsed = JSON.parse(text)
        return parsed if parsed.is_a?(Hash)

        nil
      rescue JSON::ParserError
        repaired = ToolJSON.partial(text)
        repaired if repaired.is_a?(Hash) && !repaired.empty?
      end

      def parse_json_args(text)
        parse_json_object(text) || {}
      end

      def coerce_value(val)
        return true if val == "true"
        return false if val == "false"
        return val.to_i if val.match?(/\A-?(?:0|[1-9]\d*)\z/)
        return val.to_f if val.match?(/\A-?(?:0|[1-9]\d*)\.\d+\z/)

        if (val.start_with?("{") && val.end_with?("}")) || (val.start_with?("[") && val.end_with?("]"))
          begin
            return JSON.parse(val)
          rescue JSON::ParserError
            # Keep as string when not valid JSON.
          end
        end
        val
      end

      def emit_text(text)
        return if text.empty?

        # Trim leading newlines immediately after suppressed wrapper tags when no text was emitted yet.
        @on_text.call(text.dup)
      end
    end
  end
end
