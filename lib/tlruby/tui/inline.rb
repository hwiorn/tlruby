# frozen_string_literal: true

require "io/console"
require "ratatui"
require_relative "transcript"

module TLRuby
  module TUI
    # A memory terminal lays out the same widgets as full screen. Only finished
    # conversation rows scroll the primary terminal. Its origin is unknown:
    # never address a primary row absolutely, or erase beyond our own lines.
    class Inline
      class Failure < StandardError; end

      COLORS = %w[Black Red Green Yellow Blue Magenta Cyan Gray DarkGray LightRed LightGreen LightYellow
                  LightBlue LightMagenta LightCyan White].freeze
      MODIFIERS = { bold: 1, dim: 2, italic: 3, underlined: 4, reversed: 7, crossed_out: 9 }.freeze
      RESET = "\e[0m"
      ERASE = "\r\e[2K"
      # The most rows a picture has.
      PICTURE_ROWS = 6
      MAX_CELLS = 262_144

      # A memory terminal has no cursor getter. Record the last placement in
      # this fiber's frame only. Never retain a native frame after #draw.
      def self.cursor(frame, x, y)
        current = Thread.current[:tlruby_inline]
        current.cursor = [x, y] if current.is_a?(Inline)
        frame.set_cursor_position(x, y)
      end

      # @dynamic cursor=, transcript=
      attr_writer :cursor, :transcript

      def initialize
        @console = @mode = @terminal = @transcript = nil
        @viewer = @alternate = @more = false
        @pictures = [] #: Array[[Integer, Integer, String]]
        @painted = [] #: Array[[Integer, Integer, String]]
        @width = @height = @at = 0
        @lines = []
        @placed = @cursor = @gap = nil
        @pens = {}
      end

      def open? = !@console.nil?
      def more? = @more
      def viewer? = @viewer

      def open
        io = IO.console or raise Failure, "No console for regular terminal mode."
        @mode = io.console_mode
        @console = io
        io.raw!
        surface
        emit("\r\n\e[?2004h")
        switch(true) if @viewer
      rescue StandardError => error
        close
        raise Failure, "Cannot open regular terminal mode (#{error.class})."
      end

      # On normal exit there will be no next frame to emit queued history.
      # Never run after a write failure: some bytes may already be visible.
      def finish
        transcript = @transcript
        return unless transcript && open?

        self.viewer = false if @viewer
        surface
        loop do
          more = transcript.inline(@width, true, final: true) { |rows| commit(rows) }
          break unless more
        end
      end

      # Keep the logical viewer choice through an editor visit or job stop.
      # Close even when a failed transition may have partially written.
      def close
        io = @console or return
        begin
          emit("#{@alternate ? "\e[?1049l" : blank}#{RESET}\e[?2004l\e[?25h")
        ensure
          mode = @mode
          @console = @mode = nil
          @alternate = false
          @lines.clear
          @at = 0
          begin
            io.console_mode = mode if mode
          ensure
            @terminal&.close
            @terminal = nil
          end
        end
      end

      def viewer=(enabled)
        return if enabled == @viewer

        switch(enabled) if open?
        @viewer = enabled
      end

      # Remove unoccupied vertical space between conversation and editor.
      def gap(first, limit)
        @gap = first...limit if !@viewer && limit > first
      end

      def draw
        terminal = surface
        @more = @transcript&.inline(@width, !@viewer) { |rows| commit(rows) } == true
        @cursor = @gap = nil
        previous = Thread.current[:tlruby_inline]
        begin
          Thread.current[:tlruby_inline] = self
          terminal.draw { |frame| yield frame }
        ensure
          Thread.current[:tlruby_inline] = previous
        end
        paint(snapshot(terminal.buffer))
      end

      private

      def surface
        io = @console or raise Failure, "The regular terminal is closed."
        height, width = io.winsize
        unless height.positive? && width.positive? && height * width <= MAX_CELLS
          raise Failure, "Unsupported regular terminal size."
        end
        terminal = @terminal
        return terminal if terminal && @width == width && @height == height

        # After reflow, no assumption about old primary row numbers is safe.
        if terminal
          emit(@viewer ? "\e[H\e[2J" : "#{movement(@lines.size - @at - 1)}\r\n")
          terminal.close
          @terminal = nil
        end
        @width, @height = width, height
        @at = 0
        @lines.clear
        @terminal = Ratatui::Terminal.test(width, height)
      end

      def switch(enabled)
        if enabled
          @alternate = true
          emit("#{blank}\e[?1049h\e[H")
        else
          emit("\e[?1049l")
          @alternate = false
        end
        @at = 0
        @lines.clear
      rescue Failure
        raise Failure, "Cannot switch the regular terminal history screen."
      end

      def movement(distance)
        return "" if distance.zero?

        "\e[#{distance.abs}#{distance.negative? ? "A" : "B"}"
      end

      def blank
        return "" if @lines.empty?

        last = @lines.size - 1
        "#{movement(-@at)}#{ERASE}#{"\e[B#{ERASE}" * last}#{movement(-last)}"
      end

      def commit(rows)
        output = +blank
        rows.each do |runs|
          runs.each do |text, style|
            output << pen(Cells.style(style)) << Cells.terminal_text(text).gsub(/[\x00-\x1f\u007f-\u009f]/, "")
          end
          output << RESET << "\r\n"
          if output.bytesize >= 32_768
            emit(output)
            output.clear
          end
        end
        emit(output) unless output.empty?
        @lines.clear
        @at = 0
      end

      def snapshot(buffer)
        lines = [] #: Array[String]
        @pictures = []
        buffer.content.each_slice(@width).with_index do |row, y|
          next if @gap&.cover?(y)

          line = +""
          style = nil #: Ratatui::Style?
          skip = 0
          row.each_with_index do |cell, x|
            if skip.positive?
              skip -= 1
              next
            end
            next_style = cell.style
            if next_style != style
              line << pen(next_style)
              style = next_style
            end
            symbol = cell.symbol
            # Only ratatui-image says how the cells of a picture are compared,
            # so no text can pass for one.
            if symbol.start_with?("\e") && cell.diff_option == "width"
              line << picture(symbol, x, y)
              next
            end
            line << symbol.delete("\u0000-\u001f\u007f-\u009f")
            skip = Cells.width(symbol) - 1 unless symbol.ascii_only?
          end
          lines << line
        end
        lines
      end

      # What the line holds for the first cell of a picture. A sixel one reaches
      # over the lines below, which would erase it, so it waits for them.
      def picture(symbol, x, y)
        return symbol unless symbol.start_with?("\eP")

        @pictures << [x, y, symbol]
        " "
      end

      def paint(lines)
        pictures = @pictures.reject do |one|
          @painted.include?(one) && lines[one[1], PICTURE_ROWS] == @lines[one[1], PICTURE_ROWS]
        end
        @painted = @pictures
        output = +""
        at = @at
        [@lines.size, lines.size].max.to_i.times do |y|
          line = lines[y]
          next if line == @lines[y]

          if y.positive? && y >= @lines.size
            output << movement(y - 1 - at) << "\r\n"
          else
            output << movement(y - at)
          end
          output << ERASE << line.to_s << RESET << "\r"
          at = y
        end
        cursor = @cursor
        gap = @gap
        x, y = cursor || [0, 0]
        y -= gap.size.to_i if gap && y >= gap.end
        y = y.clamp(0, lines.size - 1)
        position = (cursor && [x, y]) #: [Integer, Integer]?
        return if output.empty? && pictures.empty? && position == @placed

        pictures.each { |left, top, sixel| output << "\e7\e[#{top + 1};#{left + 1}H#{sixel}\e8" }
        output << movement(y - at) << "\r"
        output << "\e[#{x}C" if x.positive?
        output << (cursor ? "\e[?25h" : "\e[?25l")
        emit("\e[?25l#{output}")
        @at = y
        @placed = position
        @lines = lines
      end

      def pen(style)
        @pens.clear if @pens.size >= 256
        @pens[style] ||= begin
          codes = ["0", color(style.fg, 38), color(style.bg, 48)].compact
          MODIFIERS.each { |name, code| codes << code.to_s if style.has_modifier?(name) }
          "\e[#{codes.join(";")}m"
        end
      end

      def color(value, code)
        name = value.to_s
        if name.match?(/\A#[0-9a-fA-F]{6}\z/)
          "#{code};2;#{name.delete_prefix("#").chars.each_slice(2).map { |pair| pair.join.hex }.join(";")}"
        elsif name.match?(/\A\d{1,3}\z/) && name.to_i <= 255
          "#{code};5;#{name}"
        elsif (index = COLORS.index(name))
          "#{code};5;#{index}"
        end
      end

      def emit(bytes)
        io = @console or raise Failure, "The regular terminal is closed."
        Inline.transmit(io, bytes, Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.0)
      end

      # Control sequences and frames share the same short-write loop.
      def self.transmit(io, bytes, deadline)
        offset = 0
        Fiber.blocking do
          while offset < bytes.bytesize
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise Failure, "The regular terminal stopped responding." unless remaining.positive?

            begin
              size = io.write_nonblock(bytes.byteslice(offset, bytes.bytesize).to_s, exception: false)
              if size == :wait_writable
                io.wait_writable(remaining)
              elsif size.is_a?(Integer) && size.positive?
                offset += size
              else
                raise Failure, "Incomplete regular terminal write."
              end
            rescue Errno::EINTR
              next
            end
          end
        end
      rescue IOError, SystemCallError
        raise Failure, "Cannot write to the regular terminal."
      end
    end
  end
end
