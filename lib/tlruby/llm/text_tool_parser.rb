# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "message"

module TLRuby
  module LLM
    # Incrementally extracts tool calls and inline thinking blocks embedded in
    # plain text streams (DeepSeek DSML / V3 markers, Qwen, Llama, Gemma,
    # Mistral, GLM, Kimi-K2, MiniMax, OpenAI Harmony, Anthropic XML), strips
    # protocol wrapper and model special tokens, and suppresses hallucinated
    # <result>/<error> blocks that follow a tool call.
    class TextToolParser
      OPEN_TAGS = %w[
        <version>
        <message>
        <tool>
        <tool_call>
        <tool_command>
        <tool_use>
        <content>
        <parameter
        <｜DSML｜
        <|DSML|
        </｜DSML｜
        </|DSML|
        <｜tool▁calls▁begin｜>
        <｜tool▁call▁begin｜>
        <|tool_calls_section_begin|>
        <|tool_call_begin|>
        <|tool_call|>
        <|python_tag|>
        <|tool_call>
        <|channel|>analysis<|message|>
        <|channel|>commentary
        <|channel|>final<|message|>
        <start_of_turn>call:
        <function_calls>
        <antml:function_calls>
        <minimax:tool_call>
        <seed:tool_call>
        <function=
        <think>
        <thought>
        <seed:think>
        <｜thought｜>
        <｜think｜>
        <|thought|>
        <|think|>
        [THINK]
        [TOOL_CALLS]
        \[tool_use
        ```tool_code
        call:
      ].freeze

      ALWAYS_NOISE = %w[
        <｜begin▁of▁sentence｜>
        <｜end▁of▁sentence｜>
        <｜User｜>
        <｜Assistant｜>
        <｜tool▁calls▁end｜>
        <｜tool▁outputs▁begin｜>
        <｜tool▁outputs▁end｜>
        <｜tool▁output▁begin｜>
        <｜tool▁output▁end｜>
        </｜DSML｜function_calls>
        </|DSML|function_calls>
        </｜DSML｜invoke>
        </|DSML|invoke>
        </｜DSML｜parameter>
        </|DSML|parameter>
        <|tool_calls_section_end|>
        <|start|>assistant
        <|return|>
        <|end|>
        <|end_of_text|>
      ].freeze

      TRIGGER_CHARS = "<[`c"
      DYNAMIC_TOOL_OPEN_RE = %r{\A<tool[\s_-]+(command|commands|cmd|call|calls|use|uses)(?:\s[^>\n]*)?>}i
      DYNAMIC_TOOL_CLOSE_RE = %r{</tool(?:[\s_-]+(?:command|commands|cmd|call|calls|use|uses))?\s*>}i
      DYNAMIC_OUTPUT_OPEN_RE = %r{\A<tool[\s_-]+(?:output|outputs|result|results|response|responses)(?:\s[^>\n]*)?>}i
      DYNAMIC_STRAY_CLOSE_RE = %r{\A</tool[\s_-]+(?:command|commands|cmd|call|calls|use|uses|output|outputs|result|results|response|responses)\s*>}i
      DYNAMIC_TOOL_PREFIX_RE = %r{\A</?tool[\s_-][a-zA-Z0-9_\s="-]{0,40}\z}i

      POST_TOOL_SUPPRESS = %w[
        <result>
        <error>
        <tool_response>
        <tool_output>
        </tool>
        </tool_call>
        </tool_command>
        </tool_use>
        </tool_output>
        </seed:tool_call>
        </message>
        </function_calls>
        </antml:function_calls>
        </minimax:tool_call>
        <｜tool▁calls▁end｜>
        <|eom_id|>
        <|eot_id|>
        <end_of_turn>
      ].freeze

      SELF_CLOSING_NOISE = (%w[
        </tool>
        </tool_call>
        </tool_command>
        </tool_use>
        </tool_output>
        </seed:tool_call>
        </message>
        </function_calls>
        </antml:function_calls>
        </minimax:tool_call>
        <｜tool▁calls▁end｜>
        <|eom_id|>
        <|eot_id|>
        <end_of_turn>
      ] + ALWAYS_NOISE).uniq.freeze

      DSML_PIPE = "[｜|]"
      DSML_PREFIX_RE = /(?:[｜|]DSML[｜|]\s*)/
      INVOKE_RE = %r{<(?:(?:[｜|]DSML[｜|]\s*)|antml:)?invoke\s+name=["']([^"']+)["'][^>]*>(.*?)(?:</(?:(?:[｜|]DSML[｜|]\s*)|antml:)?invoke>|\z)}m
      PARAM_RE = %r{<(?:(?:[｜|]DSML[｜|]\s*)|antml:)?parameter\s+name=["']([^"']+)["'](?:\s+string=["'](true|false)["'])?[^>]*>(.*?)</(?:(?:[｜|]DSML[｜|]\s*)|antml:)?parameter>}m
      TRUNCATED_PARAM_RE = %r{<(?:(?:[｜|]DSML[｜|]\s*)|antml:)?parameter\s+name=["']([^"']+)["'](?:\s+string=["'](true|false)["'])?[^>]*>(.+)\z}m
      DSML_CALLS_END_RE = %r{</[｜|]DSML[｜|]\s*(?:function_)?calls>}
      DSML_INVOKE_END_RE = %r{</[｜|]DSML[｜|]\s*invoke>}
      DSML_ORPHAN_END_RE = %r{</[｜|]DSML[｜|]\s*(?:invoke|(?:function_)?calls)>}

      # @dynamic tool_calls_count
      attr_reader :tool_calls_count

      def initialize(on_text:, on_tool_start:, on_tool_delta:, on_tool_end:, on_thinking: nil)
        @on_text = on_text
        @on_thinking = on_thinking
        @on_tool_start = on_tool_start
        @on_tool_delta = on_tool_delta
        @on_tool_end = on_tool_end
        @state = :text #: Symbol
        @buf = +""
        @suppress_end = nil #: String?
        @suppress_alt_ends = [] #: Array[String]
        @thinking_ends = [] #: Array[String]
        @tool_end = nil #: String?
        @tool_end_re = nil #: Regexp?
        @tool_alt_ends = [] #: Array[String]
        @tool_multi = false
        @tool_include_end = false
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
        when :thinking
          emit_thinking(@buf) unless @buf.empty?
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
          when :thinking then step_thinking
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

        candidates = @saw_tool ? OPEN_TAGS + ALWAYS_NOISE + POST_TOOL_SUPPRESS : OPEN_TAGS + ALWAYS_NOISE
        matched = candidates.find { |tag| @buf.start_with?(tag) }
        if matched
          return :wait if handle_open_tag(matched) == :wait
          return
        end

        dyn = try_dynamic_tool_tag
        return dyn if dyn

        # If @buf is a strict prefix of any candidate tag, wait for more data.
        return if candidates.any? { |tag| tag.start_with?(@buf) } || @buf.match?(DYNAMIC_TOOL_PREFIX_RE)

        # Not a recognized tag: emit the trigger character and continue scanning.
        emit_text(@buf.byteslice(0, 1).to_s)
        @buf = +@buf.byteslice(1..).to_s
        nil
      end

      def try_dynamic_tool_tag
        if (m = @buf.match(DYNAMIC_TOOL_OPEN_RE))
          @buf = +@buf.byteslice(m[0].to_s.bytesize..).to_s
          kind = m[1].to_s.downcase
          default = kind.start_with?("command", "cmd") ? "bash" : nil
          @saw_tool = true
          start_tool_block("</tool_command>", end_re: DYNAMIC_TOOL_CLOSE_RE, default_tool: default)
          return :handled
        elsif @saw_tool && (m = @buf.match(DYNAMIC_OUTPUT_OPEN_RE))
          @buf = +@buf.byteslice(m[0].to_s.bytesize..).to_s
          start_suppress("</tool_output>", alt_ends: ["</tool_outputs>", "</tool_result>", "</tool_response>"])
          return :handled
        elsif @saw_tool && (m = @buf.match(DYNAMIC_STRAY_CLOSE_RE))
          @buf = +@buf.byteslice(m[0].to_s.bytesize..).to_s
          return :handled
        end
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
        return @state = :text if SELF_CLOSING_NOISE.include?(tag)

        case tag
        when "<version>"
          start_suppress("</version>")
        when "<message>"
          @state = :message
        when "<result>"
          start_suppress("</result>")
        when "<error>"
          start_suppress("</error>")
        when "<tool_response>"
          start_suppress("</tool_response>")
        when "<tool_output>"
          start_suppress("</tool_output>")
        when "<｜tool▁calls▁begin｜>", "<|tool_calls_section_begin|>"
          @saw_tool = true
          @state = :text
        when "<|channel|>final<|message|>"
          @state = :text
        when "<think>"
          start_thinking(["</think>"])
        when "<thought>"
          start_thinking(["</thought>"])
        when "<seed:think>"
          start_thinking(["</seed:think>"])
        when "[THINK]"
          start_thinking(["[/THINK]"])
        when "<｜thought｜>"
          start_thinking(["</｜thought｜>", "<｜/thought｜>"])
        when "<｜think｜>"
          start_thinking(["</｜think｜>", "<｜/think｜>"])
        when "<|thought|>"
          start_thinking(["</|thought|>", "<|/thought|>"])
        when "<|think|>"
          start_thinking(["</|think|>", "<|/think|>"])
        when "<|channel|>analysis<|message|>"
          start_thinking(["<|end|>", "<|start|>"])
        when "<｜DSML｜", "<|DSML|"
          return handle_dsml_open(tag)
        when "</｜DSML｜", "</|DSML|"
          # Stray closing DSML tag (e.g. "</｜DSML｜ invoke>", "</｜DSML｜ calls>"): wait for ">" and drop.
          gt = @buf.byteindex(">")
          unless gt
            @buf = +"#{tag}#{@buf}"
            return :wait
          end
          @buf = +@buf.byteslice((gt + 1)..).to_s
          @state = :text
        when "<function_calls>"
          start_tool_block("</function_calls>", multi: true)
        when "<antml:function_calls>"
          start_tool_block("</antml:function_calls>", multi: true)
        when "<minimax:tool_call>"
          start_tool_block("</minimax:tool_call>", multi: true)
        when "<seed:tool_call>"
          start_tool_block("</seed:tool_call>")
        when "<|tool_call|>"
          start_tool_block("<|end_of_text|>", alt_ends: ["</|tool_call|>", "\n\n"])
        when "<tool>"
          start_tool_block("</tool>")
        when "<tool_call>"
          start_tool_block("</tool_call>")
        when "<tool_command>"
          start_tool_block("</tool_command>", end_re: DYNAMIC_TOOL_CLOSE_RE, default_tool: "bash")
        when "<tool_use>"
          start_tool_block("</tool_use>", end_re: DYNAMIC_TOOL_CLOSE_RE)
        when "<content>"
          return handle_content_open
        when "<parameter"
          return handle_bare_parameter_open
        when "<｜tool▁call▁begin｜>"
          start_tool_block("<｜tool▁call▁end｜>")
        when "<|tool_call_begin|>"
          start_tool_block("<|tool_call_end|>")
        when "<|channel|>commentary"
          start_tool_block("<|call|>", alt_ends: ["<|end|>"])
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
          start_tool_block("<|eos|>", alt_ends: ["[TOOL_CALLS]", "</s>", "\n\n"], keep_end: ["[TOOL_CALLS]"])
        when "[tool_use"
          if @buf.match?(/\A\s+[a-zA-Z0-9_.-]+\s+\{/)
            start_tool_block("}]", alt_ends: ["\n\n"], include_end: true)
          elsif @buf.match?(/\A(?:\s+[a-zA-Z0-9_.-]*\s*)?\z/)
            @buf = +"[tool_use#{@buf}"
            return :wait
          else
            emit_text("[tool_use")
          end
        when "```tool_code"
          start_tool_block("```")
        end
        nil
      end

      def handle_content_open
        stripped = @buf.lstrip
        if stripped.empty?
          @buf = +"<content>#{@buf}"
          return :wait
        end
        if stripped.match?(/\A<(?:(?:[｜|]DSML[｜|]\s*)|antml:)?(?:invoke|parameter)\b/i)
          @saw_tool = true
          start_tool_block("</content>", multi: true, alt_ends: ["</invoke>", "</function_calls>", "</tool_call>"])
          return :handled
        end
        prefix = "<"
        if stripped.start_with?(prefix) &&
           %w[<parameter <invoke <｜DSML｜ <|DSML| <antml:invoke <antml:parameter].any? { |t| t.start_with?(stripped) }
          @buf = +"<content>#{@buf}"
          return :wait
        end
        emit_text("<content>")
        nil
      end

      def handle_bare_parameter_open
        if @buf.match?(/\A\s+name=["']/)
          @buf = +"<parameter#{@buf}"
          @saw_tool = true
          start_tool_block("</content>", multi: true, alt_ends: ["</invoke>", "</function_calls>", "</tool_call>"])
          return :handled
        end
        rest = @buf.lstrip
        if rest.empty? || (@buf.match?(/\A\s/) && (%w[name=" name='].any? { |p| p.start_with?(rest) }))
          @buf = +"<parameter#{@buf}"
          return :wait
        end
        emit_text("<parameter")
        nil
      end

      def handle_dsml_open(tag)
        # Wait until we have the DSML keyword and its delimiter (space, attribute, or '>').
        unless @buf.match?(/\A\s*[a-zA-Z0-9_]+[\s>]/)
          if @buf.match?(/\A\s*[a-zA-Z0-9_]*\z/)
            @buf = +"#{tag}#{@buf}"
            return :wait
          end
        end

        if (m = @buf.match(/\A\s*(function_calls|calls)\s*>/))
          @buf = +@buf.byteslice(m[0].to_s.bytesize..).to_s
          start_tool_block(nil, multi: true, end_re: DSML_CALLS_END_RE)
        elsif @buf.match?(/\A\s*invoke[\s>]/)
          @buf = +"#{tag}#{@buf}"
          start_tool_block(nil, end_re: DSML_INVOKE_END_RE)
        elsif @buf.match?(/\A\s*parameter[\s>]/)
          @buf = +"#{tag}#{@buf}"
          start_tool_block(nil, multi: true, end_re: DSML_ORPHAN_END_RE)
        elsif (m = @buf.match(/\A\s*(function_results|results|result|error)\s*>/))
          kind = m[1]
          @buf = +@buf.byteslice(m[0].to_s.bytesize..).to_s
          start_suppress("</｜DSML｜#{kind}>", alt_ends: ["</｜DSML｜ #{kind}>", "</|DSML|#{kind}>", "</|DSML| #{kind}>"])
        else
          gt = @buf.byteindex(">")
          unless gt
            @buf = +"#{tag}#{@buf}"
            return :wait
          end
          @buf = +@buf.byteslice((gt + 1)..).to_s
          @state = :text
        end
        nil
      end

      def start_suppress(end_tag, alt_ends: [])
        @state = :suppress
        @suppress_end = end_tag
        @suppress_alt_ends = alt_ends
      end

      def start_thinking(end_tags)
        @state = :thinking
        @thinking_ends = end_tags
      end

      def step_thinking
        first_chars = @thinking_ends.filter_map { |t| t.byteslice(0, 1) }.uniq
        idx = nil #: Integer?
        first_chars.each do |ch|
          pos = @buf.byteindex(ch)
          idx = pos if pos && (!idx || pos < idx)
        end
        unless idx
          emit_thinking(@buf)
          @buf.clear
          return
        end

        if idx.positive?
          emit_thinking(@buf.byteslice(0, idx).to_s)
          @buf = +@buf.byteslice(idx..).to_s
        end

        matched = @thinking_ends.find { |tag| @buf.start_with?(tag) }
        if matched
          # Keep <|start|> in buffer if it starts a new Harmony block.
          @buf = +@buf.byteslice(matched.bytesize..).to_s unless matched == "<|start|>"
          @thinking_ends = []
          @state = :text
          return
        end

        return if @thinking_ends.any? { |tag| tag.start_with?(@buf) }

        emit_thinking(@buf.byteslice(0, 1).to_s)
        @buf = +@buf.byteslice(1..).to_s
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
        ends = [end_tag, *@suppress_alt_ends]
        hit_idx = nil #: Integer?
        hit_tag = nil #: String?
        ends.each do |candidate|
          pos = @buf.byteindex(candidate)
          if pos && (!hit_idx || pos < hit_idx)
            hit_idx = pos
            hit_tag = candidate
          end
        end
        if hit_idx && hit_tag
          @buf = +@buf.byteslice((hit_idx + hit_tag.bytesize)..).to_s
          @suppress_end = nil
          @suppress_alt_ends = []
          @state = :text
          return
        end

        # Keep only enough tail that could be a partial prefix of any end tag.
        keep = ends.map(&:bytesize).max.to_i - 1
        @buf = +@buf.byteslice(-keep, keep).to_s.scrub("") if keep.positive? && @buf.bytesize > keep
      end

      def start_tool_block(end_tag, alt_ends: [], include_end: false, multi: false, keep_end: [], end_re: nil,
                           default_tool: nil)
        @state = :tool
        @tool_end = end_tag
        @tool_end_re = end_re
        @tool_alt_ends = alt_ends
        @tool_include_end = include_end
        @tool_keep_end = keep_end
        @tool_multi = multi
        @tool_default = default_tool
        @tool_started = false
        @tool_id = "call_#{SecureRandom.hex(12)}"
        @tool_name = nil
      end

      def step_tool
        end_tag = @tool_end
        end_re = @tool_end_re
        return unless end_tag || end_re

        try_start_tool_early unless @tool_multi || @tool_default
        hit_idx = nil #: Integer?
        hit_len = nil #: Integer?
        hit_tag = nil #: String?
        if end_re && (m = @buf.match(end_re))
          hit_idx = m.byteoffset(0).fetch(0)
          hit_len = m[0].to_s.bytesize
          hit_tag = m[0].to_s
        end
        ends = [end_tag, *@tool_alt_ends].compact
        ends.each do |candidate|
          pos = @buf.byteindex(candidate)
          if pos && (!hit_idx || pos < hit_idx)
            hit_idx = pos
            hit_len = candidate.bytesize
            hit_tag = candidate
          end
        end
        return unless hit_idx && hit_len && hit_tag

        take = if @tool_include_end && hit_tag == "}"
                 hit_idx + hit_len
               elsif @tool_include_end && hit_tag == "}]"
                 hit_idx + 1
               else
                 hit_idx
               end
        body = @buf.byteslice(0, take).to_s
        rest_from = @tool_keep_end&.include?(hit_tag) ? hit_idx : hit_idx + hit_len
        @buf = +@buf.byteslice(rest_from..).to_s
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
        if (m = body.match(/<(?:(?:[｜|]DSML[｜|]\s*)|antml:)?invoke\s+name=["']([^"']+)["']/))
          return m[1]
        end
        if (m = body.match(%r{<name>\s*([^<\s]+)\s*</name>}m))
          return m[1]
        end
        if (m = body.match(/<function=([^>\s]+)>/))
          return m[1]
        end
        if (m = body.match(/\A\s*([a-zA-Z0-9_.-]+)\[ARGS\]/))
          return m[1]
        end
        if (m = body.match(/\A\s*([a-zA-Z0-9_.-]+)\s*<arg_key>/))
          return m[1]
        end
        if (m = body.match(/\A\s*(?:functions\.)?([a-zA-Z0-9_.-]+?)(?::\d+)?<\|tool_call_argument_begin\|>/))
          return m[1]
        end
        if (m = body.match(/\bto=(?:functions\.)?([a-zA-Z0-9_.-]+)(?=[\s<])/))
          return m[1]
        end
        if (m = body.match(/"name"\s*:\s*"([^"]+)"/))
          return m[1]
        end
        if (m = body.match(/function<｜tool▁sep｜>([^\s\n`]+)(?=[\s\n`])/))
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
        stripped = body.strip

        # Handle DSML / Anthropic / MiniMax multi-invoke containers (<｜DSML｜invoke name="...">...)
        # as well as orphan DSML parameter blocks (<｜DSML｜ parameter name="...">...</｜DSML｜ parameter>).
        if @tool_multi || stripped.match?(/<(?:(?:[｜|]DSML[｜|]\s*)|antml:)?(?:invoke|parameter)\s+name=/)
          invokes = parse_invoke_blocks(stripped)
          invokes = parse_orphan_dsml_params(stripped) if invokes.empty?
          unless invokes.empty?
            invokes.each_with_index do |(inv_name, inv_args), idx|
              if idx.zero? && @tool_started
                json = JSON.generate(inv_args)
                @on_tool_delta.call(json) unless json.empty?
                @on_tool_end.call
                @tool_calls_count += 1
              else
                emit_complete_tool(inv_name, inv_args)
              end
            end
            return
          end
          return if stripped.match?(/<[｜|]DSML[｜|]/)
        end

        # Handle [TOOL_CALLS] [...] JSON array OR Llama [fn1(k=v), fn2(k=v)] Pythonic list.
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

          py_calls = parse_python_call_list(stripped)
          unless py_calls.empty?
            py_calls.each { |n, a| emit_complete_tool(n, a) }
            return
          end
        end

        if @tool_default == "bash"
          name, args = parse_tool_command_body(stripped)
        else
          name, args = parse_tool_body(body)
        end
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
        @tool_multi = false
        @tool_default = nil
        @tool_id = nil
        @tool_name = nil
        @tool_end = nil
        @tool_end_re = nil
        @tool_alt_ends = []
        @tool_include_end = false
      end

      def parse_orphan_dsml_params(text)
        # Arbitrary parsed JSON tool argument map.
        args = {} #: Hash[String, untyped]
        last_end = 0
        text.scan(PARAM_RE) do |key, str_flag, val|
          last_end = Regexp.last_match&.end(0) || last_end
          args[key.to_s] = coerce_dsml_param(val.to_s, str_flag)
        end
        tail = text[last_end..].to_s
        if (m = tail.match(TRUNCATED_PARAM_RE))
          args[m[1].to_s] = coerce_dsml_param(m[3].to_s, m[2])
        end
        return [] if args.empty?

        inferred = if args.key?("command") then "bash"
                   elsif args.key?("path") && (args.key?("old_text") || args.key?("old_string") || args.key?("new_text")) then "edit"
                   elsif args.key?("path") && args.key?("content") then "write"
                   elsif args.key?("path") then "read"
                   elsif args.key?("pattern") then "grep"
                   elsif args.key?("assignment") then "subagent"
                   end
        inferred ? [[inferred, args]] : []
      end

      def parse_invoke_blocks(text)
        # Parsed tool call tuples with arbitrary JSON argument maps.
        calls = [] #: Array[[String, Hash[String, untyped]]]
        text.scan(INVOKE_RE) do |name, inner|
          tool_name = name.to_s.strip
          next if tool_name.empty?

          # Arbitrary parsed JSON tool argument map.
        args = {} #: Hash[String, untyped]
          inner_str = inner.to_s
          last_end = 0
          inner_str.scan(PARAM_RE) do |key, str_flag, val|
            last_end = Regexp.last_match&.end(0) || last_end
            args[key.to_s] = coerce_dsml_param(val.to_s, str_flag)
          end
          tail = inner_str[last_end..].to_s
          if (m = tail.match(TRUNCATED_PARAM_RE))
            args[m[1].to_s] = coerce_dsml_param(m[3].to_s, m[2])
          end
          calls << [tool_name, args]
        end
        calls
      end

      def coerce_dsml_param(raw, str_flag)
        return raw if str_flag == "true"

        trimmed = raw.strip
        if str_flag == "false"
          begin
            return JSON.parse(trimmed)
          rescue JSON::ParserError
            repaired = ToolJSON.partial(trimmed)
            return repaired if repaired.is_a?(Hash) && !repaired.empty?
          end
        end
        coerce_value(trimmed)
      end

      def emit_complete_tool(name, args)
        id = "call_#{SecureRandom.hex(12)}"
        @on_tool_start.call(id, name)
        json = JSON.generate(args)
        @on_tool_delta.call(json) unless json.empty?
        @on_tool_end.call
        @tool_calls_count += 1
      end

      TOOL_ALIASES = {
        "Bash" => "bash",
        "Read" => "read",
        "Write" => "write",
        "Edit" => "edit",
        "Grep" => "grep",
        "Glob" => "find"
      }.freeze

      def parse_tool_command_body(stripped)
        return [nil, {}] if stripped.empty?

        if stripped.start_with?("{")
          parsed = parse_json_object(stripped)
          if parsed && (parsed["name"] || parsed.dig("function", "name"))
            n = (parsed["name"] || parsed.dig("function", "name")).to_s
            a = parsed["arguments"] || parsed["parameters"] || parsed["input"] ||
                parsed.dig("function", "arguments") || {}
            a = parse_json_args(a) if a.is_a?(String)
            return [normalize_tool_alias(n), a.is_a?(Hash) ? a : {}]
          end
        elsif stripped.match?(%r{\A<name>\s*[^<\s]+\s*</name>}m)
          n, a = parse_tool_body(stripped)
          return [normalize_tool_alias(n), a] if n && !n.empty?
        end
        ["bash", { "command" => stripped }]
      end

      def normalize_tool_alias(name)
        TOOL_ALIASES.fetch(name.to_s, name.to_s)
      end

      def parse_tool_body(body)
        stripped = body.strip

        # 0a. Kimi-K2: functions.name:0<|tool_call_argument_begin|>{...}
        if (m = stripped.match(/\A(?:functions\.)?([a-zA-Z0-9_.-]+?)(?::\d+)?<\|tool_call_argument_begin\|>(.*)\z/m))
          return [m[1], parse_json_args(m[2].to_s)]
        end

        # 0b. OpenAI Harmony commentary: to=functions.name ... <|message|>{...}
        if (m = stripped.match(/\bto=(?:functions\.)?([a-zA-Z0-9_.-]+).*?<\|message\|>(.*)\z/m))
          return [m[1], parse_json_args(m[2].to_s)]
        end

        # 0c. GLM-4.5/4.7: name<arg_key>k</arg_key><arg_value>v</arg_value>
        if (m = stripped.match(/\A([a-zA-Z0-9_.-]+)\s*(<arg_key>.*)\z/m))
          # Arbitrary parsed JSON tool argument map.
        args = {} #: Hash[String, untyped]
          m[2].to_s.scan(%r{<arg_key>(.*?)</arg_key>\s*<arg_value>(.*?)</arg_value>}m) do |k, v|
            args[k.to_s.strip] = coerce_value(v.to_s.strip)
          end
          return [m[1], args]
        end

        # 0d. Mistral / Devstral v11+: name[ARGS]{...}
        if (m = stripped.match(/\A([a-zA-Z0-9_.-]+)\[ARGS\]\s*(.*)\z/m))
          return [m[1], parse_json_args(m[2].to_s)]
        end

        # 0e. Bracketed tool_use: Name {...} (e.g. [tool_use Bash {"command":"..."}])
        if (m = stripped.match(/\A([a-zA-Z0-9_.-]+)\s+(\{.*\})\z/m))
          return [normalize_tool_alias(m[1].to_s), parse_json_args(m[2].to_s)]
        end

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
          # Arbitrary parsed JSON tool argument map.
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
        # Arbitrary parsed JSON tool argument map.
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

      def parse_python_call_list(text)
        inner = text.strip
        return [] unless inner.start_with?("[") && inner.end_with?("]")

        # Parsed tool call tuples with arbitrary JSON argument maps.
        calls = [] #: Array[[String, Hash[String, untyped]]]
        inner[1...-1].to_s.scan(/([a-zA-Z0-9_.-]+)\(([^)]*)\)/m) do |name, kwargs|
          calls << [name.to_s, parse_python_kwargs(kwargs.to_s)]
        end
        calls
      end

      def parse_python_kwargs(text)
        # Arbitrary parsed JSON tool argument map.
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

      def emit_thinking(text)
        return if text.empty?

        @on_thinking&.call(text.dup)
      end
    end
  end
end
