# frozen_string_literal: true

module TLRuby
  module TUI
    # How things move on this terminal, decided once at the start.
    class Motion
      # Effects are drawn this often, and over SSH nothing but an answer to a
      # key is drawn more often than the second.
      FRAMES_PER_SECOND = 20
      SSH_FRAMES_PER_SECOND = 10
      # The least time between two frames that answer a key or a change.
      FRAME_SECONDS = 0.016
      # Drawing effects takes at most one part in this many of the time.
      LOAD = 4
      TRUECOLOR = %w[truecolor 24bit].freeze
      # Terminals that show 24 bit colour whether or not COLORTERM came along.
      TRUECOLOR_TERMS = %w[alacritty foot wezterm xterm-ghostty xterm-kitty].freeze
      SSH_VARIABLES = %w[SSH_CONNECTION SSH_CLIENT SSH_TTY].freeze
      # What asks the system about motion, and the answer that asks for less.
      SYSTEM = if RUBY_PLATFORM.include?("darwin")
                 [%w[defaults read com.apple.universalaccess reduceMotion].freeze, "1"]
               else
                 [%w[gsettings get org.gnome.desktop.interface enable-animations].freeze, "false"]
               end.freeze #: [Array[String], String]
      SYSTEM_SECONDS = 1.0

      def initialize(env, strength: "subtle")
        @strength = strength
        @truecolor = truecolor_in?(env)
        @indexed = env["NO_COLOR"].to_s.empty? && env["TERM"].to_s.b.include?("256color")
        @background = @terminal = background_in(env)
        @remote = SSH_VARIABLES.any? { |name| !env[name].to_s.empty? }
        @reduced = false
      end

      def truecolor? = @truecolor

      # How many colours are drawn: :truecolor, :indexed for 256 of them, else
      # :basic for sixteen.
      def depth
        return :truecolor if @truecolor

        @indexed ? :indexed : :basic
      end

      # The ground of the theme on the screen, :dark or :light, or nil where it
      # is not known. It is the terminal's own with the system theme.
      # @dynamic background, background=
      attr_accessor :background

      # The ground of the terminal itself, where it says or has said.
      # @dynamic terminal, terminal=
      attr_accessor :terminal

      # Whether anything moves at all. Full has nothing over subtle yet.
      def moves? = @strength != "off" && !@reduced

      # The least time between two frames that show what a run has done.
      def change_seconds = @remote ? 1.0 / SSH_FRAMES_PER_SECOND : FRAME_SECONDS

      # The time from a frame to the next one of an effect, longer when drawing
      # it took +cost+ seconds and that is much.
      def frame_seconds(cost)
        [1.0 / (@remote ? SSH_FRAMES_PER_SECOND : FRAMES_PER_SECOND), cost * LOAD].max.to_f
      end

      # Asks the system, once, whether it wants less motion. No answer within
      # +seconds+ is no wish.
      def ask_system(seconds: SYSTEM_SECONDS)
        return unless moves?

        command, less = SYSTEM
        @reduced = answer(command, seconds) == less
      end

      private

      def truecolor_in?(env)
        return false unless env["NO_COLOR"].to_s.empty?

        term = env["TERM"].to_s
        TRUECOLOR.include?(env["COLORTERM"].to_s) || TRUECOLOR_TERMS.include?(term) || term.end_with?("-direct")
      end

      # COLORFGBG ends with the palette number of the background, as in "15;0".
      def background_in(env)
        case Integer(env["COLORFGBG"].to_s.split(";").last.to_s, 10, exception: false)
        when 0..6, 8 then :dark
        when 7, 15 then :light
        end
      end

      # What +command+ printed, or nil when it cannot be run or takes too long.
      def answer(command, seconds)
        IO.pipe do |reader, writer|
          pid = spawn(*command, in: File::NULL, out: writer, err: File::NULL)
          writer.close
          waiter = Process.detach(pid)
          begin
            next unless waiter.join(seconds)

            # A read on the reactor warns about IO::Buffer, even one that does
            # not wait.
            Fiber.blocking { reader.read_nonblock(64, exception: false) }.to_s.strip
          ensure
            Process.kill(:KILL, pid) if waiter.alive?
          end
        end
      rescue SystemCallError
        # A system without the command has nothing to say about motion.
        nil
      end
    end
  end
end
