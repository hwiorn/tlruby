# frozen_string_literal: true

require "io/console"
require "json"
require "pty"
require "ratatui"

module TLRuby
  module TUI
    # The public Events API reads its controlling terminal. This isolated
    # decoder has only a private raw PTY; it cannot read the real terminal.
    # The separate pipe fences ordinary bytes before a following OSC packet.
    class KeyDecoder
      CHILD = <<~'RUBY'
        require "io/console"
        require "json"
        require "ratatui"
        fence = IO.for_fd(3)
        STDIN.raw!
        STDOUT.sync = true
        puts "ready"
        while fence.read(1)
          while Ratatui::Events.poll(4)
            event = Ratatui::Events.read
            symbols = event.keys.select { |key| event[key].is_a?(Symbol) }
            puts JSON.generate([event, symbols])
          end
          puts "end"
        end
      RUBY

      # The input queue of a terminal is as small as 1,024 bytes (macOS). More
      # than that at once would wait for the child, which waits for the fence.
      PIECE_BYTES = 512

      def initialize
        path = $LOADED_FEATURES.find { |name| name.end_with?("/ratatui.rb") } or raise "No terminal decoder"
        read, @fence = IO.pipe
        opened = false
        begin
          @reader, @writer, @pid = PTY.spawn({}, RbConfig.ruby, "--disable-gems", "-I", File.dirname(path),
                                             "-e", CHILD, { 3 => read, unsetenv_others: true, close_others: true, chdir: "/" })
          raise "Terminal decoder unavailable" unless line == "ready"
          opened = true
        ensure
          read.close
          close unless opened
        end
      end

      def decode(bytes, &)
        start = 0
        while start < bytes.bytesize
          size = (bytes.bytesize - start).clamp(1, PIECE_BYTES)
          # An ESC that ends a piece would be read as the key of that name.
          if start + size < bytes.bytesize
            size -= 1 while size > 1 && bytes.getbyte(start + size - 1) == 27
          end
          decode_piece(bytes.byteslice(start, size).to_s, &)
          start += size
        end
      end

      def close
        return if @fence.closed?

        @fence.close
        @writer&.close
        @reader&.close
        if @pid
          begin
            Process.kill(:KILL, @pid)
          rescue Errno::ESRCH
            # Already gone; the child must still be reaped.
          end
          Process.waitpid(@pid)
        end
      end

      private

      def decode_piece(bytes)
        @writer.write(bytes)
        @fence.write("!")
        while (record = line) != "end"
          event, symbols = JSON.parse(record, symbolize_names: true)
          symbols.each { |key| event[key.to_sym] = event[key.to_sym].to_sym }
          event[:modifiers]&.map!(&:to_sym)
          yield event
        end
      end

      def line
        raise "Terminal decoder timed out" unless @reader.wait_readable(3)

        @reader.gets(4096)&.chomp or raise "Terminal decoder closed"
      end
    end
  end
end
