# frozen_string_literal: true

# Adapted from Pi's clipboard access (packages/coding-agent/src/utils/
# clipboard.ts, clipboard-image.ts and clipboard-command.ts at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "io/wait"
require "tmpdir"
require "uri"

module TLRuby
  # The system clipboard, through the programs the system has for it. Each runs
  # without a shell or a terminal, for a limited time and with limited output,
  # in a thread of its own, so that a fiber scheduler keeps the screen going.
  class Clipboard
    # An image in the clipboard, as its bytes.
    class Picture
      # @dynamic data, mime_type
      attr_reader :data, :mime_type

      def initialize(data, mime_type)
        @data = data
        @mime_type = mime_type
      end
    end

    # Files that were copied, as their paths.
    class Files
      # @dynamic paths
      attr_reader :paths

      def initialize(paths)
        @paths = paths
      end
    end

    class Copied
      # @dynamic text
      attr_reader :text

      def initialize(text)
        @text = text
      end
    end

    # Why nothing was read.
    class Failed
      # @dynamic reason
      attr_reader :reason

      def initialize(reason)
        @reason = reason
      end
    end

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

    # A program that said it holds nothing of what was asked for.
    class Nothing < Broken
    end

    class Cancelled < StandardError
    end

    # One run of one program.
    class Program
      READ_BYTES = 64 * 1024
      # How long a wait lasts before a cancel is looked for.
      POLL_SECONDS = 0.02
      ERROR_BYTES = 4096
      REASON_CHARACTERS = 200
      NOTHING = /nothing is copied|no selection|not available|no suitable type/i

      def initialize(argv, env:, input:, bytes:)
        @name = File.basename(argv.first.to_s)
        @argv = argv
        @env = env
        @input = input
        @pending = input ? input.b : "".b
        @bytes = bytes
        @output = "".b
        @error = "".b
        @open = [] #: Array[IO]
      end

      # What the program wrote, once it has ended well.
      def finish(seconds, signal)
        stdin, output, errors = start
        deadline = now + seconds
        while @waiter&.alive?
          raise Cancelled if signal&.aborted?
          raise Broken, "#{@name} gave no answer in #{seconds} seconds" if now >= deadline

          pump(stdin, output, errors)
        end
        # A program that stays to serve the clipboard keeps the pipes open, so
        # only what is already in them is taken.
        nil while now < deadline && (take(output, @output) || take(errors, @error))
        ended
      ensure
        stop
        @open.each { |io| io.close unless io.closed? }
      end

      private

      # A program that writes the clipboard stays to serve it, so it gets no
      # pipe to write to: one closed under it would end it.
      def start
        output, output_end = reading? ? IO.pipe(binmode: true) : [nil, File.open(File::NULL, "wb")]
        errors, errors_end = reading? ? IO.pipe(binmode: true) : [nil, File.open(File::NULL, "wb")]
        input_end, stdin = IO.pipe(binmode: true)
        ends = [output_end, errors_end, input_end].compact
        @open = [output, errors, stdin, *ends].compact
        @waiter = Process.detach(spawn(input_end, output_end, errors_end))
        ends.each(&:close)
        stdin.close if @pending.empty?
        [stdin, output, errors]
      end

      def reading? = @input.nil?

      # Ruby's spawn can open no session, so this forks, and the child only calls
      # setsid and exec, as Tools::ProcessGroup does.
      def spawn(input, output, errors)
        started, failed = IO.pipe
        begin
          pid = fork do
            Process.setsid
            program = @argv.first.to_s
            # untyped: RBS declares the command as a String only, though exec takes
            # [path, name], which keeps even a single word away from a shell.
            command = [program, program] #: untyped
            exec(@env, command, *@argv.drop(1), in: input, out: output, err: errors, chdir: "/",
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

      # Moves what can be moved now, else waits a moment for the pipe in use.
      def pump(stdin, output, errors)
        fed = !stdin.closed? && feed(stdin)
        read = take(output, @output)
        read = take(errors, @error) || read
        return if fed || read

        if !stdin.closed? then stdin.wait_writable(POLL_SECONDS)
        elsif output && !output.closed? then output.wait_readable(POLL_SECONDS)
        else @waiter&.join(POLL_SECONDS)
        end
      end

      # Writes what the pipe takes, and answers whether it took any.
      def feed(stdin)
        written = stdin.write_nonblock(@pending, exception: false)
        took = written.is_a?(Integer)
        @pending = @pending.byteslice(written, @pending.bytesize - written) || "".b if written.is_a?(Integer)
        stdin.close if @pending.empty?
        took
      rescue Errno::EPIPE
        # The program ended without reading; its exit status says how it went.
        stdin.close
        false
      end

      # Adds what +io+ holds now to +into+, and answers whether it held any.
      def take(io, into)
        return false if !io || io.closed?

        read = io.read_nonblock(READ_BYTES, exception: false) #: String | Symbol | nil
        case read
        when String
          into << read unless into.equal?(@error) && into.bytesize >= ERROR_BYTES
          raise Broken, "#{@name} gave more than #{@bytes} bytes" if @output.bytesize > @bytes

          true
        when nil
          io.close
          false
        else
          false
        end
      end

      def ended
        status = @waiter&.value
        @waiter = nil
        return @output if status&.success?

        said = @error.dup.force_encoding(Encoding::UTF_8).scrub
        how = status&.exitstatus ? "exit status #{status.exitstatus}" : "signal #{status&.termsig}"
        reason = "#{@name} failed (#{how})"
        line = said.lines.first.to_s.gsub(/\p{Cc}/, "").strip
        reason = "#{reason}: #{line[0, REASON_CHARACTERS]}" if line.ascii_only? && !line.empty?
        raise said.match?(NOTHING) ? Nothing : Broken, reason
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

    LIST_SECONDS = 1.0
    SECONDS = 5.0
    BYTES = 50 * 1024 * 1024
    OSC52_CHARACTERS = 100_000
    IMAGE_TYPES = %w[image/png image/jpeg image/webp image/gif].freeze
    TEXT_TYPES = ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT"].freeze
    CHANGED = "The clipboard changed while it was read. Paste again."
    NO_PROGRAM = "No clipboard program was found, so the text was sent through the terminal (OSC 52), " \
                 "which not every terminal accepts. Install wl-clipboard or xclip."

    # Writes the image to the file named by its argument.
    MAC_IMAGE = <<~SCRIPT
      on run argv
        set target to open for access (POSIX file (item 1 of argv)) with write permission
        write (the clipboard as «class PNGf») to target
        close access target
      end run
    SCRIPT

    # One run, so that the clipboard cannot change between asking what it holds
    # and reading it. Base64 keeps the bytes and the letters as they are.
    WINDOWS_READ = <<~SCRIPT
      Add-Type -AssemblyName System.Windows.Forms
      Add-Type -AssemblyName System.Drawing
      [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
      $clipboard = [System.Windows.Forms.Clipboard]
      $image = $clipboard::GetImage()
      if ($image) {
        $stream = New-Object System.IO.MemoryStream
        $image.Save($stream, [System.Drawing.Imaging.ImageFormat]::Png)
        'image'
        [Convert]::ToBase64String($stream.ToArray())
      } elseif ($clipboard::ContainsFileDropList()) {
        'files'
        $clipboard::GetFileDropList()
      } elseif ($clipboard::ContainsText()) {
        'text'
        [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($clipboard::GetText()))
      } else {
        'empty'
      }
    SCRIPT

    WINDOWS_WRITE = "Set-Clipboard -Value ([System.Text.Encoding]::UTF8.GetString(" \
                    "[Convert]::FromBase64String([Console]::In.ReadToEnd())))"

    # +env+ and +platform+ say which system this is, and +which+ where a program
    # is, or nil when it is not installed.
    def initialize(env: ENV.to_h, platform: RUBY_PLATFORM, which: nil, list_seconds: LIST_SECONDS,
                   seconds: SECONDS, bytes: BYTES)
      @env = env
      @platform = platform
      @which = which || method(:installed)
      @list_seconds = list_seconds
      @seconds = seconds
      @bytes = bytes
    end

    # A forwarded display still has priority over terminal requests.
    def terminal_reader? = remote? && readers.empty?

    # What the clipboard holds: an image, else files, else text. Answers nil
    # when +signal+ was aborted.
    def read(signal: nil)
      reason = nil #: String?
      readers.each do |way|
        return send(:"read_#{way}", signal) || Failed.new("The clipboard is empty")
      rescue Broken => error
        reason = error.message
      end
      Failed.new(reason || nothing_to_read_with)
    rescue Cancelled
      nil
    end

    # Puts +text+ in the clipboard. Answers nil when +signal+ was aborted.
    def write(text, signal: nil)
      text = text.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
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
      sequence = osc52(text) if remote? || herdr? || !copied
      return Written.new(sequence: sequence) if copied || (sequence && (remote? || herdr?))
      return Written.new(sequence: sequence, note: NO_PROGRAM) if sequence && none

      reason ||= "the text is too large for the terminal (OSC 52)"
      Written.new(failure: "Clipboard unavailable: #{reason}")
    end

    # OSC 52 asks the terminal to take the text; many take only so much.
    def osc52(text)
      encoded = [text].pack("m0")
      "\e]52;c;#{encoded}\a" if encoded.length <= OSC52_CHARACTERS
    end

    def readers
      known = @readers
      return known if known

      ways = [] #: Array[Symbol]
      # Over SSH the system's own clipboard is that of the far machine, not the
      # one the user copied into; only a forwarded display reaches theirs.
      unless remote?
        ways << :mac if mac? && program?("osascript") && program?("pbpaste")
        ways << :windows if wsl? && program?("powershell.exe")
      end
      ways << :wayland if wayland? && program?("wl-paste")
      ways << :xclip if x11? && program?("xclip")
      ways << :xsel if x11? && program?("xsel")
      @readers = ways
    end

    # Each command with the variables it needs.
    def writers
      found = [] #: Array[[Array[String], Hash[String, String?]]]
      if mac? && program?("pbcopy")
        found << [["pbcopy"], { "LC_ALL" => nil, "LC_CTYPE" => "UTF-8", "LANG" => "en_US.UTF-8" }]
      end
      if wsl? && program?("powershell.exe")
        found << [["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", WINDOWS_WRITE], {}]
      end
      found << [["wl-copy", "--type", "text/plain"], {}] if wayland? && program?("wl-copy")
      found << [%w[xclip -selection clipboard], {}] if x11? && program?("xclip")
      found << [%w[xsel --clipboard --input], {}] if x11? && program?("xsel")
      found
    end

    def nothing_to_read_with
      return "Cannot read the clipboard over SSH. Paste with your terminal's paste key." if remote?
      return "Cannot read the clipboard: install wl-clipboard (wl-paste)." if wayland?
      return "Cannot read the clipboard: install xclip or xsel." if x11?

      "Cannot read the clipboard: no display was found. Paste with your terminal's paste key."
    end

    def mac? = @platform.include?("darwin")

    def wsl? = @platform.include?("linux") && (set?("WSL_DISTRO_NAME") || set?("WSLENV"))

    def wayland? = set?("WAYLAND_DISPLAY")

    def x11? = set?("DISPLAY")

    def remote? = %w[SSH_CONNECTION SSH_CLIENT SSH_TTY MOSH_CONNECTION].any? { |name| set?(name) }

    def herdr? = set?("HERDR_ENV") || set?("HERDR_PANE_ID") || @env["TERM_PROGRAM"] == "herdr"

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

    def run(argv, signal, input: nil, seconds: @seconds, bytes: @bytes, env: {})
      name = argv.first.to_s
      path = @which.call(name) or raise Broken, "#{name} is not installed"
      program = Program.new([path, *argv.drop(1)], env: @env.merge(env).compact, input: input, bytes: bytes)
      thread = Thread.new do
        Thread.current.report_on_exception = false
        program.finish(seconds, signal)
      end
      begin
        thread.value
      ensure
        # A caller that is stopped takes the program with it.
        thread.kill.join
      end
    end

    def text_of(data) = data.dup.force_encoding(Encoding::UTF_8).scrub

    def read_wayland(signal)
      types = listed(%w[wl-paste --list-types], signal) or return
      offered(types) { |type| run(["wl-paste", "--type", type, "--no-newline"], signal) }
    end

    def read_xclip(signal)
      command = %w[xclip -selection clipboard -t]
      types = listed([*command, "TARGETS", "-o"], signal) or return
      offered(types) { |type| run([*command, type, "-o"], signal) }
    end

    def read_xsel(signal)
      text = run(%w[xsel --clipboard --output], signal)
      raise Broken, "The clipboard holds no text. Install xclip to paste images." if text.empty?

      Copied.new(text_of(text))
    end

    # The types the clipboard offers, nil when it holds nothing.
    def listed(argv, signal)
      text_of(run(argv, signal, seconds: @list_seconds)).split("\n").map(&:strip)
    rescue Nothing
      nil
    end

    # Reads the best of +types+ with the block: an image, else files, else text.
    def offered(types)
      image = IMAGE_TYPES.find { |type| types.include?(type) } || types.find { |type| type.start_with?("image/") }
      if image
        data = yield(image)
        return Picture.new(data, image) unless data.empty?
      end
      if types.include?("text/uri-list")
        paths = uris(text_of(yield("text/uri-list")))
        return Files.new(paths) unless paths.empty?
      end
      kind = TEXT_TYPES.find { |type| types.include?(type) } || types.find { |type| type.start_with?("text/plain") }
      return unless kind

      text = yield(kind)
      Copied.new(text_of(text)) unless text.empty?
    rescue Nothing
      Failed.new(CHANGED)
    end

    def uris(list)
      list.lines.filter_map do |line|
        path = line.strip[%r{\Afile://(?:localhost)?(/.*)\z}, 1]
        URI.decode_uri_component(path).scrub if path
      end
    end

    def read_mac(signal)
      info = text_of(run(["osascript", "-e", "clipboard info"], signal))
      # A copied file brings its icon along as an image, so files come first here.
      if info.include?("«class furl»")
        path = run(["osascript", "-e", "POSIX path of (the clipboard as «class furl»)"], signal)
        Files.new([text_of(path).chomp])
      elsif info.match?(/«class PNGf»|«class 8BPS»|TIFF picture|JPEG picture|GIF picture/)
        mac_image(signal)
      else
        text = run(["pbpaste"], signal, env: { "LC_CTYPE" => "UTF-8" })
        Copied.new(text_of(text)) unless text.empty?
      end
    end

    def mac_image(signal)
      Dir.mktmpdir("tlruby-clipboard") do |folder|
        target = File.join(folder, "image.png")
        run(["osascript", "-e", MAC_IMAGE, target], signal)
        size = File.size?(target) or raise Broken, "osascript wrote no image"
        raise Broken, "osascript gave more than #{@bytes} bytes" if size > @bytes

        Picture.new(File.binread(target), "image/png")
      end
    rescue SystemCallError => error
      raise Broken, "Could not read the clipboard image: #{error.message}"
    end

    def read_windows(signal)
      command = ["powershell.exe", "-NoProfile", "-NonInteractive", "-STA", "-Command", WINDOWS_READ]
      # Base64 is a third longer than what it carries.
      said = text_of(run(command, signal, bytes: @bytes * 2))
      kind, *rest = said.split("\n").map(&:chomp)
      case kind
      when "image" then Picture.new(rest.join.unpack1("m").to_s, "image/png")
      when "text" then Copied.new(text_of(rest.join.unpack1("m").to_s))
      when "files" then Files.new(rest.reject(&:empty?).map { |path| wsl_path(path, signal) })
      when "empty" then nil
      else raise Broken, "powershell.exe gave an answer that could not be read"
      end
    end

    # A Windows path as this system names it, or as it is without wslpath.
    def wsl_path(path, signal)
      return path unless program?("wslpath")

      text_of(run(["wslpath", "-u", path], signal)).chomp
    end
  end
end
