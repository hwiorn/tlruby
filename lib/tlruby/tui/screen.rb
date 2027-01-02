# frozen_string_literal: true

# Suspending and the external editor follow Pi's interactive mode
# (packages/coding-agent/src/modes/interactive at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "io/console"
require "ratatui"
require "tmpdir"
require_relative "../tools/process_group"
require_relative "background_query"
require_relative "screen_input"
require_relative "graphics"
require_relative "inline"

module TLRuby
  module TUI
    # The terminal of the screen: opened, closed, lent to another program and
    # given back. Closing it leaves the shell as it was.
    class Screen
      # A terminal that never answers is given up on by the gem after 2 s; one
      # that answers half hangs the call for good, which this ends.
      WATCHDOG_SECONDS = 5.0
      SKIP_VARIABLE = "TLRUBY_NO_KEYBOARD_QUERY"
      UNANSWERED = "Error: the terminal did not answer the keyboard query.\n" \
                   "Set #{SKIP_VARIABLE}=1 to start without it; Shift+Enter is then not told from Enter.".freeze
      SIGNALS = %w[INT TERM HUP TSTP CONT WINCH].freeze
      SHOW_CURSOR = "\e[?25h"
      # Mode 2031: whether the terminal says when it turns dark or light. Pi
      # sets it too (packages/tui/src/tui.ts, MIT, see NOTICE).
      REPORTS_ON = "\e[?2031h"
      GROUND_QUESTION = "\e]11;?\a"
      GROUND_ANSWER = /\e\]11;[^\a\e]*(?:\a|\e\\)/n
      # How long after the question the end waits for its answer.
      GROUND_SECONDS = 0.3
      REPORTS_OFF = "\e[?2031l"
      # Enable basic (X10/VT200 ?1000 + button-event drag ?1002 + any-event
      # hover ?1003) and extended (URXVT ?1015 + SGR ?1006) mouse reporting.
      MOUSE_ON = "\e[?1000h\e[?1002h\e[?1003h\e[?1015h\e[?1006h"
      MOUSE_OFF = "\e[?1006l\e[?1015l\e[?1003l\e[?1002l\e[?1000l"

      # +mouse+ is whether the pointer is asked for, as the settings say, and
      # +log+ the error log, told when the terminal does not answer.
      def initialize(env, mouse: false, log: nil, regular: false)
        @inline = regular ? Inline.new : nil
        @env = env
        @graphics = Graphics.new(env) { |bytes| write(bytes) }
        @mouse = mouse
        @log = log
        @terminal = nil #: Ratatui::Terminal?
        @lost = @asked = @enhanced = @answered = @reports = @follow = @owed = false
        @background = nil #: Symbol?
        @how = :asked
        @typed = ""
        @returns = 0
        @close_deadline = nil #: Float?
        # When the colour of the background was asked for, until it is told.
        @ground_asked = nil #: Float?
        @remote = @query = false
        @decoder = nil #: KeyDecoder?
        @framer = nil #: TerminalReports?
        @transfer = nil #: TerminalClipboard?
        @farewell = -> { "" } #: ^() -> String
      end

      # What is written each time before the terminal is given back, such as
      # what takes back the title and the progress.
      # @dynamic farewell=
      attr_writer :farewell

      # @dynamic inline
      attr_reader :inline

      def primary?
        inline = @inline
        !inline.nil? && !inline.viewer?
      end

      def viewer=(enabled)
        @graphics.clear
        @inline&.viewer = enabled
      end

      def open? = !@terminal.nil? || @inline&.open? == true

      # How often the terminal came back from another program or a stop.
      # @dynamic returns, graphics
      attr_reader :returns, :graphics

      # :dark or :light as the terminal said when it was last asked, else nil,
      # and whether that was its colour (:asked) or its setting (:reported).
      # @dynamic background, how
      attr_reader :background, :how

      # Whether an answer about the background may still come, given once.
      def take_owed
        owed = @owed
        @owed = false
        owed
      end

      # Has the terminal say when it turns dark or light, where it can, until it
      # is closed.
      def follow
        @follow = true
        write(REPORTS_ON) if @reports
      end

      # Whether changes of the terminal are being told.
      def following? = @follow && @reports && open?

      # What was typed while the terminal was asked, given once.
      def take_typed
        typed = @typed
        @typed = ""
        typed
      end

      # Whether the terminal speaks the enhanced keyboard protocol, which also
      # tells a held key from one that is pressed again.
      def enhanced? = @enhanced

      # Whether the terminal was found gone, as after its window is closed.
      def lost? = @lost

      # Yields a reader of the names of the signals that come, one a line.
      def trapping
        reader, writer = IO.pipe
        before = SIGNALS.to_h { |name| [name, trap(name) { writer.write_nonblock("#{name}\n") }] }
        begin
          yield reader
        ensure
          before.each { |name, handler| trap(name, handler) }
          writer.close
          reader.close
        end
      end

      def open
        cooked = IO.console&.console_mode
        ask_background(cooked) unless @remote || @asked || !@env[SKIP_VARIABLE].to_s.empty?
        if (inline = @inline)
          inline.open
          start_input if @remote
          write(REPORTS_ON) if @follow && @reports
          return
        end
        terminal = @terminal = Ratatui::Terminal.new
        opened = false
        begin
          # Before anything else reads or draws.
          if @remote
            start_input
          elsif @env[SKIP_VARIABLE].to_s.empty?
            ask_keyboard(terminal, cooked)
          end
          terminal.enable_bracketed_paste
          write(REPORTS_ON) if @follow && @reports
          # Not every ratatui-rb can ask; closing the terminal undoes it.
          if @mouse
            terminal.enable_mouse(motion: :all) if terminal.respond_to?(:enable_mouse)
            write(MOUSE_ON)
          end
          opened = true
        ensure
          close unless opened
        end
      end

      def close
        # All optional output shares one budget, leaving tty restoration
        # and the input decoder independent of a full terminal queue.
        @close_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.1
        if (inline = @inline)
          return unless inline.open?

          @graphics.clear
          discard_output if gone?
          begin
            write("#{REPORTS_OFF if @follow && @reports}#{@farewell.call}")
          ensure
            begin
              stop_input if @remote
              take_ground
            ensure
              inline.close
            end
          end
          return
        end
        terminal = @terminal or return
        @graphics.clear
        # With the fiber blocking, as Ruby warns about IO::Buffer otherwise.
        Fiber.blocking { write("#{MOUSE_OFF if @mouse}#{REPORTS_OFF if @follow && @reports}#{@farewell.call}") }
        @terminal = nil
        discard_output if gone?
        begin
          # What the pointer sent and was not read would reach the shell.
          if @remote
            stop_input
          else
            Ratatui::Events.read while @mouse && !@lost && Ratatui::Events.poll(0)
          end
          take_ground
        ensure
          terminal.close
        end
      rescue Inline::Failure
        raise unless @lost
      rescue RuntimeError, IOError, SystemCallError
        # The terminal is gone, as after a hang-up: nothing is left to restore.
      ensure
        @close_deadline = nil
      end

      # Sends +sequence+ to the terminal as it is, such as one that sets its
      # clipboard.
      def write(sequence)
        io = IO.console or return
        deadline = @close_deadline || (Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.0)
        Inline.transmit(io, sequence, deadline)
      rescue Inline::Failure
        # Best-effort controls: a stalled queue must not prevent cleanup.
        @log&.note("screen", "could not write terminal control") unless @close_deadline
      end

      # Asks for the colour of the background; the answer comes as an event.
      def ask_ground
        @ground_asked = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        write(GROUND_QUESTION)
      end

      def ground_told
        @ground_asked = nil
      end

      # Forces a full terminal repaint on the next frame to eliminate any stale
      # diff cells left by terminal/unicode width mismatches.
      def clear
        return unless open?
        return if @inline

        @terminal&.clear
      end

      # One synchronized frame, or nothing while the terminal is lent.
      def draw(synchronized: true)
        return unless open?

        @graphics.start
        paint = lambda do |frame|
          yield frame
          @graphics.remove_stale
          @graphics.place(frame) unless primary?
        end #: ^(Ratatui::Frame) -> void
        if (inline = @inline)
          inline.draw(&paint)
        else
          @terminal&.draw(synchronized: synchronized, &paint)
        end
        @graphics.present unless primary?
      end

      # Gives a stopped and continued terminal its modes again, and asks for
      # its background again.
      def reopen
        @returns += 1
        close
        forget_answer
        open
      end

      # Stops the job, as Ctrl+Z does in a shell, and comes back with it.
      def suspend
        outside do
          Process.kill(:TSTP, 0)
          # The stop takes hold before this returns.
          sleep 0.05
        end
      end

      # Has the user change +text+ in their editor. Returns the text they left
      # and nil, or nil and why there is none.
      def edit(text)
        command = [@env["VISUAL"], @env["EDITOR"]].compact.reject(&:empty?).first || "nano"
        Dir.mktmpdir("tlruby-editor") do |folder|
          path = File.join(folder, "prompt.md")
          # Reading or writing in the reactor makes Ruby warn about IO::Buffer.
          Fiber.blocking { File.write(path, text) }
          ran = nil #: bool?
          outside do
            Fiber.blocking do
              IO.console&.write("Launching external editor: #{command}\ntlruby will resume when the editor exits.\n")
            end
            # With the path there are always two words or more, so no shell reads them.
            ran = system(*command.split, path)
          end
          next [nil, "Failed to launch external editor: #{command}"] if ran.nil?
          next [nil, "External editor exited with code #{Process.last_status&.exitstatus}; prompt unchanged"] unless ran

          [Fiber.blocking { File.read(path) }.scrub.delete_prefix("\uFEFF").chomp, nil]
        end
      rescue SystemCallError => error
        [nil, "External editor failed: #{error.message}; prompt unchanged"]
      end

      private

      # A terminal whose other end has closed: Linux refuses to tell its size,
      # macOS tells it still and refuses what is written, so both are asked. The
      # cursor is shown, as closing the screen does anyway.
      def gone?
        console = IO.console
        console&.winsize
        Fiber.blocking { console&.write_nonblock(SHOW_CURSOR, exception: false) }
        false
      rescue SystemCallError, IOError
        true
      end

      # Reads the answer that is still to come off the terminal, or the shell
      # would be given it as typed.
      def take_ground
        asked = @ground_asked or return
        @ground_asked = nil
        return if @lost

        tty = IO.console or return
        heard = +"".b
        Fiber.blocking do
          while (left = asked + GROUND_SECONDS - Process.clock_gettime(Process::CLOCK_MONOTONIC)).positive?
            break if heard.match?(GROUND_ANSWER)
            break unless tty.wait_readable(left)

            heard << tty.read_nonblock(512, exception: false).to_s
          end
        end
      rescue IOError, SystemCallError
        # A terminal that is gone has no answer either.
      end

      # The gem says on stderr what it could not restore, and ends the process
      # with a crash when that cannot be written either.
      def discard_output
        @lost = true
        STDERR.reopen(File::NULL)
        STDOUT.reopen(File::NULL)
      end

      # Lends the terminal: an interrupt at it is then the other program's, and
      # a stop takes both.
      def outside
        close
        before = { "INT" => trap("INT") { nil }, "TSTP" => trap("TSTP", "SYSTEM_DEFAULT"),
                   "CONT" => trap("CONT", "SYSTEM_DEFAULT") }
        begin
          yield
        ensure
          before.each { |name, handler| trap(name, handler) }
          @returns += 1
          forget_answer
          open
        end
      end

      # A terminal that answered before is asked again when it is opened next:
      # its theme may have changed while it was away.
      def forget_answer
        @asked = false if @answered
      end

      # Asks for the extended keyboard protocol.
      def ask_keyboard(terminal, cooked)
        @enhanced = watched(cooked) { terminal.enable_keyboard_enhancement }
      end

      # Asks for the background, before the gem's reader can take the answer
      # for keys: at first, and again when the terminal comes back.
      def ask_background(cooked)
        @asked = true
        tty = IO.console or return
        # A read on the reactor warns about IO::Buffer.
        answer = watched(cooked) do
          Fiber.blocking { BackgroundQuery.ask(tty) { |response| @graphics.attributes(response) } }
        end
        return unless answer

        @typed += answer.typed
        @owed = answer.colour.nil?
        return unless (background = answer.background)

        # A terminal that is slow to answer this time can still tell of changes.
        @reports = answer.reports?
        @answered = true
        @background = background
        @how = answer.how
      rescue SystemCallError, IOError
        # A terminal that cannot be asked keeps the colours of an unknown one.
      end

      # Runs the block under a watch that gives the shell its terminal back
      # should the question never return.
      def watched(cooked)
        answered = Thread::Queue.new
        lock = Thread::Mutex.new
        returned = false
        watchdog = Thread.new do
          next if answered.pop(timeout: WATCHDOG_SECONDS)

          lock.synchronize { give_up(cooked) unless returned }
        end
        begin
          yield
        ensure
          # Set under the lock, so the watch cannot fire into a running screen.
          lock.synchronize { returned = true }
          answered << true
          watchdog.join
        end
      end

      def give_up(cooked)
        # First, so that a terminal which takes no more output cannot keep the
        # commands alive. exit! runs none of their cleanup.
        Tools::ProcessGroup.end_owned
        console = IO.console
        @close_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.1
        write("#{REPORTS_OFF if @follow && @reports}\e[?2004l#{"\e[?1049l" unless @inline}\e[?25h")
        console.console_mode = cooked if console && cooked
        write("#{UNANSWERED}\n")
      ensure
        @log&.note("screen", "the terminal did not answer; tlruby ended")
        # The thread that asked is stuck in the gem and runs no exit handler.
        exit!(1)
      end
    end
  end
end
