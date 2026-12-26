# frozen_string_literal: true

# The commands a user runs with `!` and `!!`: how a line is read, what is kept
# of the output and the record in the session follow Pi
# (packages/coding-agent/src/modes/interactive/interactive-mode.ts,
# core/bash-executor.ts, core/agent-session.ts and utils/ansi.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE. The patterns of
# escape sequences come from ansi-regex by way of Pi, MIT License,
# Copyright (c) Sindre Sorhus.

require_relative "llm/message"
require_relative "modes/print"
require_relative "session/entry"
require_relative "tools/bash"
require_relative "tui/history"

module TLRuby
  # A line of input that starts with `!` runs as a command, without the model.
  # Nothing here draws or reads keys.
  module ShellLine
    # A command that cannot be run. Its message is for the user.
    class Error < StandardError
    end

    # +excluded+ for `!!`: the model is not told.
    Line = Data.define(:command, :excluded)

    LEAD = /\A[[:space:]]*(!!?)/
    LABELS = { shell: "Shell", private_shell: "Shell, not sent to the model" }.freeze
    BUSY = "A command is already running. Press Esc to stop it first."
    # How long a program that took over the screen may stay silent.
    FULL_SCREEN_SECONDS = 3.0
    FULL_SCREEN = "Stopped: this program takes over the whole screen, and ! runs without a terminal. " \
                  "Run it in another terminal."
    PASSWORD = "If it asked for a password: ! runs without a terminal, so none can be typed. " \
               "Run it in another terminal."
    ASKS_PASSWORD = /(?:\A|[;&|(\n])[ \t]*(?:sudo|doas|su)(?:[ \t\n]|\z)/

    # :shell for `!…`, :private_shell for `!!…`, else nil. Looks at the start of
    # +text+ only, so it can be asked at every key.
    def self.state(text)
      case text[LEAD, 1]
      when "!" then :shell
      when "!!" then :private_shell
      end
    end

    # The words that say the state where colour cannot.
    def self.label(state) = state && LABELS.fetch(state)

    # The command of +text+, or nil when it is a message, as `!` alone is.
    def self.parse(text)
      state = state(text) or return
      excluded = state == :private_shell
      command = TUI::History.trim(TUI::History.trim(text).delete_prefix(excluded ? "!!" : "!"))
      Line.new(command: command, excluded: excluded) unless command.empty?
    end

    # The output of a command as Pi keeps it: without escape sequences, control
    # characters and carriage returns, both in memory and in the file.
    class Output < Tools::OutputAccumulator
      CSI_START = /(?:(?:\e\[|\u009B)[<=>]|[\e\u009B][\[\]()\#;?]*)(?:\d{1,4}(?:[;:]\d{0,4})*)?/
      # Unlike Pi's, it does not reach over the start of the next one, so that
      # many without an end are not scanned again and again.
      OPERATING_SYSTEM = /\e\](?:[^\a\e\u009C]|\e(?![\\\]]))*/
      ESCAPE = /#{OPERATING_SYSTEM}(?:\a|\e\\|\u009C)|#{CSI_START}[\dA-PR-TZcf-nq-uy=><~]/
      UNFINISHED = /(?:#{OPERATING_SYSTEM}|#{CSI_START})\z/
      CONTROLS = /[\x00-\x08\x0B-\x1F\uFFF9-\uFFFB]/
      # A longer unfinished sequence is not waited for.
      HELD_CHARACTERS = 256
      SCREEN = /\e\[\?(?:1049|1047|47)([hl])/

      # The accumulator's own append, for what is clean already.
      # @dynamic accumulate
      alias accumulate append
      private :accumulate

      def initialize(dir:, prefix:)
        super
        @partial = "".b
        @sequence = +""
        @full_screen = false
        @wrote = now
      end

      def append(bytes)
        read = @partial + bytes
        cut = whole_length(read)
        @partial = read.byteslice(cut, read.bytesize - cut).to_s
        accumulate(clean(read.byteslice(0, cut).to_s))
        @wrote = now
      end

      def finish
        accumulate(clean(@partial, last: true))
        @partial = "".b
        super
      end

      # Whether a program took over the screen and has written nothing for
      # +seconds+: it waits for what nobody can type.
      def stuck?(seconds) = @full_screen && now - @wrote >= seconds

      private

      # What +bytes+ say as Pi keeps it, holding back an escape sequence that
      # the next read may finish.
      def clean(bytes, last: false)
        text = @sequence + bytes.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
        split = (unfinished(text) unless last) || text.length
        @sequence = text[split..].to_s
        text = text[0, split].to_s
        screen = text.scan(SCREEN).last
        @full_screen = screen == ["h"] if screen
        text.gsub(ESCAPE, "").gsub(CONTROLS, "").b
      end

      def unfinished(text)
        from = [text.length - HELD_CHARACTERS, 0].max.to_i
        found = text[from..].to_s.index(UNFINISHED)
        found && (from + found)
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Cancels for the user, and for a program that only waits.
    class Watch
      def initialize(signal, output, stall)
        @signal = signal
        @output = output
        @stall = stall
      end

      def aborted? = cancelled? || stuck?

      def cancelled? = @signal&.aborted? == true

      def stuck? = @output.stuck?(@stall)
    end

    # The bash tool's way of running a command: a session of its own without the
    # terminal, ended with all it started when it is cancelled.
    class Command < Tools::Bash
      def stream(command, output, signal, &partial) = follow(command, nil, output, signal, &partial)
    end

    # A command that was run, as the session keeps it. +hints+ are said on the
    # screen only.
    class Execution
      # @dynamic command, output, exit_code, cancelled, truncated, full_output_path, full_output_error
      attr_reader :command, :output, :exit_code, :cancelled, :truncated, :full_output_path, :full_output_error
      # @dynamic timestamp, excluded, hints
      attr_reader :timestamp, :excluded, :hints

      # The execution that the message of a session entry records, or nil.
      def self.read(message)
        return unless message.is_a?(Hash) && message["role"] == "bashExecution"

        command, output, code = message.values_at("command", "output", "exitCode")
        path, failure, time = message.values_at("fullOutputPath", "fullOutputError", "timestamp")
        return unless command.is_a?(String) && output.is_a?(String)

        new(command: command, output: output, exit_code: (code if code.is_a?(Integer)),
            cancelled: message["cancelled"] == true, truncated: message["truncated"] == true,
            full_output_path: (path if path.is_a?(String)), full_output_error: (failure if failure.is_a?(String)),
            timestamp: (time if time.is_a?(Integer)), excluded: message["excludeFromContext"] == true)
      end

      def initialize(command:, output:, exit_code:, cancelled:, truncated:, full_output_path:, full_output_error:,
                     timestamp:, excluded:, hints: [])
        @command = command
        @output = output
        @exit_code = exit_code
        @cancelled = cancelled
        @truncated = truncated
        @full_output_path = full_output_path
        @full_output_error = full_output_error
        @timestamp = timestamp
        @excluded = excluded
        @hints = hints
      end

      # Pi's BashExecutionMessage, its fields in Pi's order.
      def to_h
        { "role" => "bashExecution", "command" => command, "output" => output, "exitCode" => exit_code,
          "cancelled" => cancelled, "truncated" => truncated, "fullOutputPath" => full_output_path,
          "fullOutputError" => full_output_error, "timestamp" => timestamp,
          "excludeFromContext" => excluded }.compact
      end

      def entry = { "type" => "message", "message" => to_h }

      # What the model is told, nothing for `!!`.
      def messages = Session::Entry.context([entry]).first

      def title = "$ #{Modes::Print.clean(command)}"

      def shown = Modes::Print.clean(output)

      # What the screen puts under the command, and whether that is a failure.
      def result
        said = [shown, *notes].reject(&:empty?).join("\n")
        Tools::Result.new([LLM::Text.new(said)], is_error: cancelled || ![nil, 0].include?(exit_code))
      end

      # What is said under the output.
      def notes = [*hints, ending, ("(no output)" if output.empty?), cut].compact

      private

      def ending
        return "(cancelled)" if cancelled

        "(exit #{exit_code})" if exit_code && exit_code != 0
      end

      def cut
        return unless truncated
        return "Output cut. Full output: #{full_output_path}" if full_output_path

        failure = full_output_error
        failure ? "Output cut. Could not save the full output: #{failure}" : "Output cut."
      end
    end

    # Runs one command at a time.
    class Runner
      def initialize(cwd: Dir.pwd, tmp_dir: Dir.tmpdir, stall: FULL_SCREEN_SECONDS)
        @cwd = cwd
        @tmp_dir = tmp_dir
        @stall = stall
        @command = Command.new(cwd: cwd, tmp_dir: tmp_dir)
        @running = false
      end

      def running? = @running

      # Runs +line+ and returns its Execution. Yields the end of the output, safe
      # to draw, as it grows. +signal+ cancels, as Agent::Cancel does.
      def run(line, signal: nil, &shown)
        refuse(line.command)
        @running = true
        begin
          execute(line, signal, &shown)
        rescue SystemCallError => error
          raise Error, "Could not run the command: #{Modes::Print.clean(error.message)}"
        ensure
          @running = false
        end
      end

      # Kills what cancelled commands left running.
      def close = @command.close

      private

      def refuse(command)
        raise Error, BUSY if @running
        raise Error, "The command holds a NUL byte, so it cannot be run." if command.include?("\0")
        return if File.directory?(@cwd)

        raise Error, "Working directory does not exist: #{Modes::Print.clean(@cwd)}"
      end

      def execute(line, signal)
        output = Output.new(dir: @tmp_dir, prefix: "tlruby-bash")
        watch = Watch.new(signal, output, @stall)
        run = @command.stream(line.command, output, watch) do |partial|
          text = partial.content.filter_map { |part| part.text if part.is_a?(LLM::Text) }.join
          yield Modes::Print.clean(text) if block_given? && !text.empty?
        end
        record(line, run, output, watch)
      end

      def record(line, run, output, watch)
        cancelled = run.ending == :aborted
        code = (run.exit_code unless cancelled)
        cut = output.snapshot
        Execution.new(command: line.command, output: cut.content, exit_code: code, cancelled: cancelled,
                      truncated: cut.truncated, full_output_path: output.path,
                      full_output_error: (output.error if cut.truncated), timestamp: LLM.now_ms,
                      excluded: line.excluded, hints: hints(line.command, code, cancelled && !watch.cancelled?))
      end

      def hints(command, code, stopped)
        said = [] #: Array[String]
        said << "bash was not found, so the command ran with sh." if File.basename(Tools::Bash::SHELL) != "bash"
        said << FULL_SCREEN if stopped
        said << PASSWORD if code && code != 0 && command.match?(ASKS_PASSWORD)
        said
      end
    end

    # What ran while the model was working is held until the run ends, so that
    # it never comes between a tool call and its result, as in Pi.
    class Pending
      # +record+ takes an Execution into the session and the conversation.
      def initialize(&record)
        @record = record
        @held = [] #: Array[Execution]
      end

      # Holds +execution+ until #flush, which is called when the model can be
      # told: between two runs, in a wait for a limit, or after the run.
      def add(execution)
        @held << execution
      end

      # What cannot be recorded stays for the next time, and the error is raised.
      def flush
        while (execution = @held.first)
          @record.call(execution)
          @held.shift
        end
      end

      def empty? = @held.empty?

      # Gives up what is still held and returns it: the conversation it ran in
      # is left, and it goes into no other.
      def drop = @held.shift(@held.size)
    end
  end
end
