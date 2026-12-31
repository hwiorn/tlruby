# frozen_string_literal: true

module TLRuby
  module Agent
    # Detects streaming doom-loops common in quantized/local models:
    # 1. Consecutive repeated blocks inside thinking or text output.
    # 2. Runaway thinking monologue with no text output or tool calls.
    class DoomLoop
      MAX_WINDOW = 1600
      MIN_UNIT = 20
      MAX_UNIT = 240
      REPEAT_COUNT = 4
      CHECK_INTERVAL = 128
      MAX_THINKING_CHARS = 100_000
      LINE_LOOP_MIN_LINES = 18
      LINE_LOOP_MIN_REPEATS = 6
      LINE_LOOP_MAX_UNIQUE_RATIO = 0.72
      LINE_LOOP_MIN_TOP_TWO = 12
      LINE_LOOP_MAX_LINE_LENGTH = 80

      Verdict = Data.define(:kind, :reason)

      # @dynamic verdict
      attr_reader :verdict

      def initialize(repeat_count: REPEAT_COUNT, max_thinking_chars: MAX_THINKING_CHARS,
                     check_interval: CHECK_INTERVAL)
        @repeat_count = repeat_count
        @max_thinking_chars = max_thinking_chars
        @check_interval = check_interval
        reset!
      end

      def tripped? = !@verdict.nil?

      def reset!
        @thinking = +""
        @text = +""
        @thinking_chars = 0
        @text_chars = 0
        @saw_tool_call = false
        @since_check = 0
        @verdict = nil #: Verdict?
      end

      def feed_thinking(delta)
        return @verdict if tripped?
        return nil if delta.nil? || delta.empty?

        chunk = delta.to_s
        @thinking_chars += chunk.length
        append_window(@thinking, chunk)
        @since_check += chunk.length
        return trip(:runaway_thinking, "runaway thinking without output or tool calls (#{@thinking_chars} chars)") if
          !@saw_tool_call && @text_chars.zero? && @thinking_chars >= @max_thinking_chars

        check_window(:thinking, @thinking) if @since_check >= @check_interval
        @verdict
      end

      def feed_text(delta)
        return @verdict if tripped?
        return nil if delta.nil? || delta.empty?

        chunk = delta.to_s
        @text_chars += chunk.length
        append_window(@text, chunk)
        @since_check += chunk.length
        check_window(:text, @text) if @since_check >= @check_interval
        @verdict
      end

      def feed_tool_call
        @saw_tool_call = true
      end

      # One-shot helper for checking an already-accumulated buffer (e.g. subagent logs).
      def self.repeated?(text, repeat_count: REPEAT_COUNT)
        return false if text.nil? || text.empty?

        window = text.length > MAX_WINDOW ? text[-MAX_WINDOW, MAX_WINDOW].to_s : text
        !find_repeat(window, repeat_count).nil? || !find_line_loop(window).nil?
      end

      TABLE_PREFIXES = ["|", "│", "┌", "├", "└", "┬", "┼", "┴", "┤", "┐", "┘",
                        "╔", "║", "╠", "╚", "─", "━"].freeze
      STRUCTURAL_LINE = /\A(?:end|else|elsif|when|then|begin|rescue|ensure|return|self|super|this|break|next|continue|yield|redo|retry|pass|true|false|nil|none|ok|done|[^[:alnum:]]+)\z/i

      def self.table_line?(line)
        line.start_with?(*TABLE_PREFIXES)
      end

      def self.without_table_lines(window)
        window.each_line.reject { |raw| table_line?(raw.strip) }.join
      end

      # Detects interleaved short-line hesitation loops (e.g. alternating
      # "호출합니다.", "바로.", "지금.", "Calling.") that never form a single
      # contiguous 20+ char repeated block. Skips code fences and structural
      # syntax tokens (such as repeated `end` lines in Ruby/RBS).
      def self.find_line_loop(window)
        counts = Hash.new(0)
        total = 0
        in_fence = false
        window.each_line do |raw|
          line = raw.strip
          if line.start_with?("```", "~~~")
            in_fence = !in_fence
            next
          end
          next if in_fence
          next if line.length < 2 || line.length > LINE_LOOP_MAX_LINE_LENGTH
          next if line.length < 4 && !line.match?(/\p{Hangul}/)
          next if table_line?(line) || line.start_with?("📦 [ACP]", "📊 [ACP]", "💡 [ACP]")
          next if line.match?(STRUCTURAL_LINE)

          counts[line] = counts.fetch(line, 0) + 1
          total += 1
        end
        return nil if total < LINE_LOOP_MIN_LINES

        top_two = counts.values.max(2)
        top_count = top_two.first || 0
        top_line = counts.key(top_count)
        return nil if top_count < LINE_LOOP_MIN_REPEATS

        unique_ratio = counts.size.to_f / total
        return nil unless unique_ratio <= LINE_LOOP_MAX_UNIQUE_RATIO ||
                          (top_count.to_f / total) >= 0.20 ||
                          top_two.sum >= LINE_LOOP_MIN_TOP_TWO

        [top_line, top_count, total]
      end

      def self.find_repeat(window, repeat_count)
        filtered = without_table_lines(window)
        max_len = [MAX_UNIT, filtered.length / repeat_count].min.to_i
        return nil if max_len < MIN_UNIT

        tail_len = filtered.length
        (MIN_UNIT..max_len).each do |unit_len|
          start = tail_len - unit_len
          unit = filtered[start, unit_len].to_s
          next if unit.strip.length < 10

          matched = true
          (1...repeat_count).each do |k|
            prev_start = tail_len - ((k + 1) * unit_len)
            if filtered[prev_start, unit_len] != unit
              matched = false
              break
            end
          end
          return unit_len if matched
        end
        nil
      end

      private

      def append_window(buffer, chunk)
        buffer << chunk
        overflow = buffer.length - MAX_WINDOW
        buffer.slice!(0, overflow) if overflow.positive?
      end

      def check_window(kind, buffer)
        @since_check = 0
        if (unit_len = self.class.find_repeat(buffer, @repeat_count))
          return trip(:repetition, "repeated #{kind} loop detected (#{unit_len}-char block repeated #{@repeat_count}x)")
        end
        return unless (hit = self.class.find_line_loop(buffer))

        line, count, total = hit
        trip(:repetition, "repeated #{kind} line loop detected (#{line.inspect} #{count}/#{total} lines)")
      end

      def trip(kind, reason)
        @verdict = Verdict.new(kind: kind, reason: reason)
      end
    end
  end
end
