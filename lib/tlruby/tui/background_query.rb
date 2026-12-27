# frozen_string_literal: true

require "io/console"

module TLRuby
  module TUI
    # Asks the terminal for its background colour before the screen's own
    # reader exists, which would take the answer for keys. With it goes the
    # question whether it is set to dark or light (mode 2031), which a terminal
    # that tells of changes answers. Both are followed by the one for the device
    # attributes, which every terminal answers, and answers come in order: with
    # the attributes, the others have come or never will.
    module BackgroundQuery
      # What the terminal said: +colour+ is that of its background, +scheme+
      # what it says it is set to, each :dark, :light or nil. +typed+ is what was
      # typed while it was asked.
      Answer = Data.define(:colour, :scheme, :typed)

      class Answer
        # @dynamic initialize, colour, scheme, typed
        # The ground, by the colour where it came.
        def background = colour || scheme

        def how = colour ? :asked : :reported

        # Whether the terminal can tell of changes.
        def reports? = !scheme.nil?
      end

      # The report of the colour scheme, 1 for dark and 2 for light, as Pi
      # reads it (packages/tui/src/terminal-colors.ts, MIT, see NOTICE).
      SCHEMES = { "\e[?997;1n" => :dark, "\e[?997;2n" => :light }.freeze
      QUESTION = "\e]11;?\a\e[?996n\e[c"
      ATTRIBUTES = /\e\[\?[0-9;]*c/n
      COLOR = %r{\A11;rgba?:(\h{1,4})/(\h{1,4})/(\h{1,4})(?:/\h{1,4})?\z}
      # A sequence of the terminal or of a special key, or what was typed.
      TOKEN = /
        \e\](?<command>[^\a\e]*)(?<ending>\a|\e\\)? |
        \e\[[0-?]*[ -\/]*[@-~]? |
        \eO.? |
        \e[P^_X].*?(?:\e\\|\z) |
        \e.? |
        (?<typed>[^\x00-\x1f\x7f]+) |
        .
      /mnx
      # Only a terminal that answers nothing at all takes this long.
      SECONDS = 1.0
      DRAIN_SECONDS = 0.1
      # What is looked at of what comes; the rest is read and dropped.
      LIMIT = 4096
      # As much of one read is kept beside the next, to find attributes that
      # the two share.
      CARRIED = 64
      # A background of this luminance is as far from black as from white.
      EVEN_LUMINANCE = 0.179
      # TIOCGPGRP: which group of processes the terminal listens to.
      GROUP_QUESTION = RUBY_PLATFORM.include?("darwin") ? 0x40047477 : 0x540F

      # Asks on +tty+, waiting at most +seconds+, and leaves its modes as they
      # were. Returns nil where the terminal is not ours to read.
      def self.ask(tty, seconds: SECONDS)
        return unless foreground?(tty)

        heard = tty.raw { exchange(tty, seconds) }
        if block_given? && (attributes = ATTRIBUTES.match(heard.first.to_s))
          yield attributes[0].to_s
        end
        understood(heard)
      end

      def self.foreground?(tty)
        group = [0].pack("i")
        tty.ioctl(GROUP_QUESTION, group)
        group.unpack1("i") == Process.getpgrp
      rescue SystemCallError
        false
      end

      # What came, up to the limit, and what followed the attributes when more
      # came than that.
      def self.exchange(tty, seconds)
        deadline = now + seconds
        kept = +"".b
        recent = +"".b
        total = 0
        tty.write_nonblock(QUESTION) if tty.wait_writable(seconds)
        until (found = ATTRIBUTES.match(recent))
          chunk = read(tty, deadline)
          # Time is up: what is there already is still taken off the terminal.
          chunk ||= read(tty, deadline + DRAIN_SECONDS) if tty.wait_readable(0)
          break unless chunk

          total += chunk.bytesize
          kept << chunk.byteslice(0, LIMIT - kept.bytesize).to_s
          recent = recent.byteslice(-CARRIED, CARRIED).to_s if recent.bytesize > CARRIED
          recent += chunk
        end
        found && total > LIMIT ? [kept, found.post_match] : [kept]
      end

      # The next bytes, or nil when none come before +until_time+.
      def self.read(tty, until_time)
        left = until_time - now
        return unless left.positive? && tty.wait_readable(left)

        chunk = tty.read_nonblock(512, exception: false)
        chunk if chunk.is_a?(String)
      end

      def self.understood(heard)
        colour = scheme = nil #: Symbol?
        typed = +"".b
        heard.each do |bytes|
          bytes.scan(TOKEN) do
            token = Regexp.last_match or next
            colour ||= shade(token[:command].to_s) if token[:ending]
            scheme ||= SCHEMES[token[0].to_s]
            typed << token[:typed].to_s
          end
        end
        Answer.new(colour: colour, scheme: scheme, typed: typed.force_encoding(Encoding::UTF_8).scrub(""))
      end

      # :dark or :light for a well formed colour, by its relative luminance.
      def self.shade(text)
        colour = COLOR.match(text) or return
        parts = colour.captures.map do |hex|
          value = hex.to_s.to_i(16).fdiv((16**hex.to_s.size) - 1)
          value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055)**2.4
        end
        light = (0.2126 * parts.fetch(0)) + (0.7152 * parts.fetch(1)) + (0.0722 * parts.fetch(2))
        light > EVEN_LUMINANCE ? :light : :dark
      end

      def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      private_class_method :foreground?, :exchange, :read, :understood, :now
    end
  end
end
