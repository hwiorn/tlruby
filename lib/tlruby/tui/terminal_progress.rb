# frozen_string_literal: true

# The title "name - folder", control characters in it turned into spaces and the
# indeterminate progress state follow Pi (packages/tui/src/terminal.ts and
# packages/coding-agent/src/modes/interactive/interactive-mode.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module TUI
    # The window title and the progress display (OSC 9;4) as strings for the
    # terminal. Nothing is written here: each method returns what to write, and
    # an empty string when nothing changed. A terminal that is not known gets
    # nothing, because some show OSC 9 as a notification.
    class TerminalProgress
      # Saves and gives back the title where the terminal keeps a stack of them.
      SAVE = "\e[22;0t"
      RESTORE = "\e[23;0t"
      WORKING = "\e]9;4;3\a"
      FAILED = "\e]9;4;2;100\a"
      CLEAR = "\e]9;4;0\a"
      # Ghostty clears a progress display that it has not heard of for 15s.
      KEEPALIVE_SECONDS = 10.0
      LETTERS = 80
      BYTES = 240
      TITLED = /\A(?:xterm|screen|tmux|rxvt|alacritty|foot|wezterm|ghostty|contour|konsole|vte|st-)/
      # Terminals that may carry the variables of the one they were started from.
      OTHERS = /\A(?:xterm-kitty|foot|alacritty|rxvt|st-)/
      BREAKS = /[[:cntrl:]\p{Zl}\p{Zp}]+/
      # What is not seen and may turn the text around, but not the joiner of emoji.
      HIDDEN = /[\p{Cf}&&[^\u200D]]/

      NOTIFY_PROGRAMS = %w[ghostty iTerm.app WezTerm Apple_Terminal vscode WarpTerminal herdr].freeze

      def initialize(env, title: true, progress: true, notify: true)
        @title = title && titled?(env)
        @progress = progress && progressing?(env)
        @notify = notify && titled?(env)
        @osc777 = %w[ghostty WezTerm].include?(env["TERM_PROGRAM"]) || env["VTE_VERSION"].to_i >= 5000
        @osc9 = env["TERM_PROGRAM"] == "iTerm.app" || env["LC_TERMINAL"] == "iTerm2"
        @tmux = present?(env["TMUX"])
        @forgets = %w[ghostty tmux].include?(env["TERM_PROGRAM"])
        # GNU screen cuts other letters into control bytes.
        @ascii = !present?(env["TMUX"]) && (present?(env["STY"]) || env["TERM"].to_s.start_with?("screen"))
        @named = nil #: String?
        @state = CLEAR
        @last_phase = nil #: Symbol?
        @told = 0.0
      end

      def title? = @title

      def progress? = @progress

      def notify? = @notify

      # Terminal bell / desktop notification (OSC 9 / OSC 777) when a turn
      # finishes, fails, or needs user input/approval.
      def alert(phase, folder:, session: nil)
        prev = @last_phase
        @last_phase = phase
        return "" unless @notify && phase != prev

        message = case phase
                  when :waiting then "Awaiting approval"
                  when :done then "Done" if prev == :working
                  when :failed then "Stopped with an issue" if prev == :working
                  end
        return "" unless message

        title = named(session, folder)
        if @osc777
          "\a\e]777;notify;#{plain(title)};#{message}\a"
        elsif @osc9
          "\a\e]9;#{plain(title)}: #{message}\a"
        else
          "\a"
        end
      end

      # Sends an immediate terminal notification (OSC 777 / OSC 9 / bell) for
      # high-priority events such as a doom-loop interrupt, regardless of phase.
      def notify_event(message, folder:, session: nil)
        return "" unless @notify && message && !message.empty?

        title = named(session, folder)
        body = plain(message)
        if @osc777
          "\a\e]777;notify;#{plain(title)};#{body}\a"
        elsif @osc9
          "\a\e]9;#{plain(title)}: #{body}\a"
        else
          "\a"
        end
      end

      # What to write for +phase+ of the activity at +at+: :working, :waiting,
      # :done, :failed or nil. The title names +session+ and the folder of +folder+.
      def show(phase, folder:, at:, session: nil)
        "#{retitled(session, folder) if @title}#{reported(phase, at) if @progress}"
      end

      # Takes back both, before the program ends, is suspended or hands the
      # terminal to another program. The next show writes them again.
      def leave
        written = +""
        written << CLEAR unless @state == CLEAR
        written << "\e]0;\a" << RESTORE if @named
        @state = CLEAR
        @named = nil
        written
      end

      # When show has to be called again though nothing changed, or nil.
      def due = (@told + KEEPALIVE_SECONDS if @forgets && @state == WORKING)

      private

      def retitled(session, folder)
        name = named(session, folder)
        return if name == @named

        save = SAVE unless @named
        @named = name
        seq = +"#{save}\e]0;#{name}\a"
        seq << "\e]2;#{name}\a\ePtmux;\e\e]0;#{name}\a\e\\" if @tmux
        seq
      end

      def reported(phase, at)
        state = case phase
                when :working, :waiting then WORKING
                when :failed then FAILED
                else CLEAR
                end
        again = due
        return if state == @state && !(again && at >= again)

        @told = at
        @state = state
      end

      def named(session, folder)
        parts = ["tlruby", plain(session.to_s), plain(File.basename(folder))]
        name = parts.reject(&:empty?).join(" - ")
        name = name.each_grapheme_cluster.map { |letter| letter.ascii_only? ? letter : "?" }.join if @ascii
        cut(name)
      end

      def plain(text)
        utf8 = text.dup.force_encoding(Encoding::UTF_8).scrub("")
        utf8.gsub(BREAKS, " ").gsub(HIDDEN, "").squeeze(" ").strip
      end

      def cut(name)
        kept = +""
        name.each_grapheme_cluster.first(LETTERS).each do |letter|
          break if kept.bytesize + letter.bytesize > BYTES

          kept << letter
        end
        kept.rstrip
      end

      def titled?(env)
        term = env["TERM"].to_s
        return false if term == "dumb"
        return true if !term.empty? && TITLED.match?(term)

        NOTIFY_PROGRAMS.include?(env["TERM_PROGRAM"]) ||
          present?(env["KITTY_WINDOW_ID"]) ||
          present?(env["WT_SESSION"]) ||
          env["ConEmuANSI"] == "ON"
      end

      def progressing?(env)
        return false unless titled?(env)

        term = env["TERM"].to_s
        program = env["TERM_PROGRAM"].to_s
        if present?(env["TMUX"]) || term.start_with?("tmux") || program == "tmux"
          return program == "tmux" && from?(env["TERM_PROGRAM_VERSION"], [3, 7])
        end
        return false if present?(env["STY"]) || term.start_with?("screen") || OTHERS.match?(term)
        return false if present?(env["ZELLIJ"]) || present?(env["KITTY_WINDOW_ID"])

        told?(program, env)
      end

      def told?(program, env)
        version = env["TERM_PROGRAM_VERSION"]
        case program
        when "ghostty" then from?(version, [1, 2, 0])
        when "WezTerm" then from?(version, [20_250_210])
        when "iTerm.app" then from?(version, [3, 6, 6])
        when "" then unnamed?(env)
        else false
        end
      end

      def unnamed?(env)
        return true if present?(env["WT_SESSION"]) || env["ConEmuANSI"] == "ON"
        # iTerm2 passes these two on over SSH.
        return from?(env["LC_TERMINAL_VERSION"], [3, 6, 6]) if env["LC_TERMINAL"] == "iTerm2"

        env["VTE_VERSION"].to_i >= 8000
      end

      def from?(version, wanted) = (version.to_s.split(/\D+/).reject(&:empty?).map(&:to_i) <=> wanted).to_i >= 0

      def present?(value) = !value.to_s.empty?
    end
  end
end
