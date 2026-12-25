# frozen_string_literal: true

# Adapted from Pi's clipboard access (packages/coding-agent/src/utils/
# clipboard.ts and clipboard-command.ts at 9d2e941), MIT License, Copyright (c)
# 2026 Earendil Inc. See NOTICE.

require "io/wait"

module TLRuby
  # The system clipboard, through the programs the system has for it. Each runs
  # without a shell or a terminal and for a limited time.
  class Clipboard
    # What writing came to. +sequence+ is for the terminal to be written with,
    # +note+ says what may not have worked and +failure+ why nothing did.
    class Written
      # @dynamic sequence, note, failure
      attr_reader :sequence, :note, :failure

      def initialize(sequence: nil, note: nil, failure: nil)
        @sequence = sequence
        @note = note
        @failure = failure
      end
    end

    # A way that did not work, with why; another may.
    class Broken < StandardError
    end

    class Cancelled < StandardError
    end

    # One run of one program, fed on its standard input. It gets no pipe to write
    # to: a program that writes the clipboard stays to serve it, and one closed
    # under it would end it.
    class Program
      # How long a wait lasts before a cancel is looked for.
      POLL_SECONDS = 0.02

      def initialize(argv, env:, input:)
        @name = File.basename(argv.first.to_s)
        @argv = argv
        @env = env
        @pending = input.b
      end

      # Feeds the program and waits for it to end well.
      def finish(seconds, signal)
        input, stdin = IO.pipe(binmode: true)
        begin
          wait(seconds, signal, input, stdin)
        ensure
          stop
          input.close
          stdin.close
        end
      end

      private

      def wait(seconds, signal, input, stdin)
        @waiter = Process.detach(spawn(input))
        input.close
        deadline = now + seconds
        while @waiter&.alive?
          raise Cancelled if signal&.aborted?
          raise Broken, "#{@name} gave no answer in #{seconds} seconds" if now >= deadline

          feed(stdin)
        end
        ended
      end

      # Writes what the pipe takes, or waits a moment for it or for the end.
      def feed(stdin)
        return @waiter&.join(POLL_SECONDS) if stdin.closed?

        written = @pending.empty? ? 0 : stdin.write_nonblock(@pending, exception: false)
        if written.is_a?(Integer)
          @pending = @pending.byteslice(written, @pending.bytesize - written) || "".b
          stdin.close if @pending.empty?
        else
          stdin.wait_writable(POLL_SECONDS)
        end
      rescue Errno::EPIPE
        # The program ended without reading; its exit status says how it went.
        stdin.close
      end

      # Ruby's spawn can open no session, so this forks, and the child only calls
      # setsid and exec, as Tools::ProcessGroup does.
      def spawn(input)
        started, failed = IO.pipe
        begin
          pid = fork do
            Process.setsid
            program = @argv.first.to_s
            # untyped: RBS declares the command as a String only, though exec takes
            # [path, name], which keeps even a single word away from a shell.
            command = [program, program] #: untyped
            exec(@env, command, *@argv.drop(1), in: input, out: File::NULL, err: File::NULL, chdir: "/",
                                                unsetenv_others: true, close_others: true)
          rescue SystemCallError => error
            failed.write(error.errno.to_s)
          ensure
            # Reached only when exec failed; the parent's exit handlers are not
            # the child's.
            exit!(127)
          end
          @pid = pid
          failed.close
          errno = started.read.to_s
          return pid if errno.empty?

          Process.wait(pid)
          raise Broken, "#{@name} could not be started: #{SystemCallError.new(nil, Integer(errno)).message}"
        ensure
          failed.close
          started.close
        end
      end

      def ended
        status = @waiter&.value
        @waiter = nil
        return if status&.success?

        how = status&.exitstatus ? "exit status #{status.exitstatus}" : "signal #{status&.termsig}"
        raise Broken, "#{@name} failed (#{how})"
      end

      # Ends the program and all it started, unless it has ended by itself.
      def stop
        waiter = @waiter or return

        begin
          Process.kill(:KILL, -@pid.to_i)
        rescue Errno::ESRCH, Errno::EPERM
          # It ended on its own meanwhile.
        end
        waiter.join
        @waiter = nil
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    SECONDS = 5.0
    OSC52_CHARACTERS = 100_000
    NO_PROGRAM = "No clipboard program was found, so the text was sent through the terminal (OSC 52), " \
                 "which not every terminal accepts. Install wl-clipboard or xclip."

    WINDOWS_WRITE = "Set-Clipboard -Value ([System.Text.Encoding]::UTF8.GetString(" \
                    "[Convert]::FromBase64String([Console]::In.ReadToEnd())))"

    # +env+ and +platform+ say which system this is, and +which+ where a program
    # is, or nil when it is not installed.
    def initialize(env: ENV.to_h, platform: RUBY_PLATFORM, which: nil, seconds: SECONDS)
      @env = env
      @platform = platform
      @which = which || method(:installed)
      @seconds = seconds
    end

    # Puts +text+ in the clipboard. Answers nil when +signal+ was aborted. It
    # waits for the program, so it is not for the thread that handles keys.
    def write(text, signal: nil)
      reason = nil #: String?
      found = writers
      copied = found.any? do |argv, extra|
        # PowerShell reads bytes in its own code page, so it is given Base64.
        input = argv.first == "powershell.exe" ? [text].pack("m0") : text
        run(argv, signal, input: input, env: extra)
        true
      rescue Broken => error
        reason = error.message
        false
      end
      outcome(text, copied, found.empty?, reason)
    rescue Cancelled
      nil
    end

    private

    def outcome(text, copied, none, reason)
      sequence = osc52(text) if remote? || !copied
      return Written.new(sequence: sequence) if copied || (sequence && remote?)
      return Written.new(sequence: sequence, note: NO_PROGRAM) if sequence && none

      reason ||= "the text is too large for the terminal (OSC 52)"
      Written.new(failure: "Clipboard unavailable: #{reason}")
    end

    # OSC 52 asks the terminal to take the text; many take only so much.
    def osc52(text)
      encoded = [text].pack("m0")
      "\e]52;c;#{encoded}\a" if encoded.length <= OSC52_CHARACTERS
    end

    # Each command with the variables it needs.
    def writers
      found = [] #: Array[[Array[String], Hash[String, String]]]
      found << [["pbcopy"], { "LC_CTYPE" => "UTF-8" }] if mac? && program?("pbcopy")
      if wsl? && program?("powershell.exe")
        found << [["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", WINDOWS_WRITE], {}]
      end
      found << [["wl-copy", "--type", "text/plain"], {}] if wayland? && program?("wl-copy")
      found << [%w[xclip -selection clipboard], {}] if x11? && program?("xclip")
      found << [%w[xsel --clipboard --input], {}] if x11? && program?("xsel")
      found
    end

    def mac? = @platform.include?("darwin")

    def wsl? = @platform.include?("linux") && (set?("WSL_DISTRO_NAME") || set?("WSLENV"))

    def wayland? = set?("WAYLAND_DISPLAY")

    def x11? = set?("DISPLAY")

    def remote? = %w[SSH_CONNECTION SSH_CLIENT SSH_TTY MOSH_CONNECTION].any? { |name| set?(name) }

    def set?(name) = !@env[name].to_s.empty?

    def program?(name) = !@which.call(name).nil?

    # Only absolute folders: a program of the working directory is not one the
    # system has.
    def installed(name)
      @env["PATH"].to_s.split(File::PATH_SEPARATOR).each do |folder|
        next unless File.absolute_path?(folder)

        path = File.join(folder, name)
        return path if File.file?(path) && File.executable?(path)
      end
      nil
    end

    def run(argv, signal, input:, env:)
      name = argv.first.to_s
      path = @which.call(name) or raise Broken, "#{name} is not installed"
      Program.new([path, *argv.drop(1)], env: @env.merge(env), input: input).finish(@seconds, signal)
    end
  end
end
