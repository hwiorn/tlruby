# frozen_string_literal: true

# Adapted from Pi's bash tool (packages/coding-agent/src/core/tools/bash.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "tmpdir"
require_relative "../output_files"
require_relative "output_accumulator"
require_relative "pipeline"
require_relative "process_group"
require_relative "sandbox"
require_relative "search"
require_relative "truncate"

module TLRuby
  module Tools
    class Bash
      include Spill::Source

      DESCRIPTION = "Execute a bash command in the current working directory. Returns stdout and stderr. Output is " \
                    "truncated to last #{Truncate::MAX_LINES} lines or #{Truncate::MAX_BYTES / 1024}KB (whichever " \
                    "is hit first). If truncated, full output is saved to a temp file. Optionally provide a " \
                    "timeout in seconds.".freeze
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "command" => { "type" => "string", "description" => "Shell command to execute" },
          "timeout" => { "type" => "number", "description" => "Timeout in seconds (optional, no default timeout)" }
        },
        "required" => ["command"]
      }.freeze
      JOB_PARAMETERS = {
        "type" => "object",
        "properties" => {
          "command" => { "type" => "string", "description" => "Shell command to execute" },
          "background" => { "type" => "boolean", "description" => "Start a supervised background task" },
          "timeout" => { "type" => "number", "description" => "Foreground seconds (default 120, maximum 600)" }
        },
        "required" => ["command"]
      }.freeze
      # What a timer of the original can hold.
      MAX_TIMEOUT_SECONDS = 2_147_483.647
      # The shortest time between two partial results.
      UPDATE_SECONDS = 0.1
      SHELL = if File.executable?("/bin/bash")
                "/bin/bash"
              else
                Search.program("bash") || Search.program("sh") || "sh"
              end
      # What a refused write makes a program say.
      DENIED = /permission denied|read-only file system|operation not permitted/i
      BOUNDARY = "The sandbox lets this command write only inside the work folder."
      RAN_OUTSIDE = "This command ran once more, outside the sandbox."
      MOVED = "Not run: the shell or the work folder changed after permission was given."

      # What running a command starts: the program and its arguments, the work
      # folder, and which files the program and that folder are at this moment.
      Launch = Data.define(:argv, :cwd, :executable, :directory)

      # The Launch of +command+ in +cwd+, or nil when either cannot be read.
      def self.with_session_id(session_id)
        raw = Thread.current[:tlruby_session_id]
        previous = raw.is_a?(String) ? raw : nil
        Thread.current[:tlruby_session_id] = session_id
        begin
          yield
        ensure
          Thread.current[:tlruby_session_id] = previous
        end
      end

      def self.launch(command, cwd)
        program = File.realpath(SHELL)
        folder = File.realpath(cwd)
        file = File.stat(program)
        place = File.stat(folder)
        return unless file.file? && file.executable? && place.directory?

        Launch.new(argv: [SHELL, "-c", command], cwd: folder,
                   executable: [program, file.dev, file.ino, file.size, file.mtime.to_r.to_s, file.ctime.to_r.to_s],
                   directory: [place.dev, place.ino])
      rescue SystemCallError
        nil
      end

      # How a command ended: +ending+ is :exited, :timed_out or :aborted, or
      # :moved when it never started, and
      # +exit_code+ and +exit_after+ are set once the shell itself has exited.
      class Run
        # @dynamic ending, exit_code, exit_after
        attr_reader :ending, :exit_code, :exit_after

        def initialize(ending, exit_code, exit_after)
          @ending = ending
          @exit_code = exit_code
          @exit_after = exit_after
        end
      end

      class Plugin
        # +sandbox+ and +outside+ are as Bash takes them.
        def initialize(cwd: Dir.pwd, sandbox: nil, outside: nil, session_id: nil)
          @cwd = cwd
          @sandbox = sandbox
          @outside = outside
          @session_id = session_id
        end

        def name = "bash"

        def apply(context)
          tool = Bash.new(cwd: @cwd, sandbox: @sandbox, outside: @outside, session_id: @session_id)
          context.tool(tool)
          # Old output files are removed beside the start, which waits for
          # nothing. A run that ends at once gives it a moment.
          sweeper = Thread.new { OutputFiles.sweep }
          context.on_dispose do
            sweeper.join(1)
            tool.close
          end
        end
      end

      # A command of +sandbox+ runs confined whenever the sandbox is available;
      # when it is not, whoever permits the command has to have asked for that.
      # +outside+ asks whether a command the sandbox stopped may run once more
      # without it.
      def initialize(cwd: Dir.pwd, tmp_dir: Dir.tmpdir, sandbox: nil, outside: nil, session_id: nil)
        @cwd = cwd
        @tmp_dir = tmp_dir
        @sandbox = sandbox
        @outside = outside
        @session_id = session_id
        @leftovers = Leftovers.new
      end

      # Kills what cancelled commands left running.
      def close = @leftovers.close

      def name = "bash"

      def description = DESCRIPTION

      def parameters = @sandbox ? JOB_PARAMETERS : PARAMETERS

      # What a command changes cannot be known, so as in Pi it waits for no
      # file and runs beside edits and writes of the same turn.
      def changed_path(_arguments) = nil

      # The schema coerces values for other tools. These settings authorize
      # a launch and must also be valid before a hook or a permission prompt.
      def validate_job(arguments, owner)
        if !owner&.enabled && arguments.fetch("background", false) != false
          raise Arguments::Invalid, "Background commands are disabled in this session."
        end
        return unless owner

        unless [true, false].include?(arguments.fetch("background", false))
          raise Arguments::Invalid, "Invalid background: expected true or false"
        end
        return unless arguments.key?("timeout")

        seconds = arguments["timeout"]
        unless seconds.is_a?(Numeric) && seconds.to_f.finite? && seconds.positive? && seconds <= 600
          raise Arguments::Invalid, "Invalid timeout: expected a positive number up to 600 seconds"
        end
      end

      def execute(arguments, signal:, tasks: nil, call_id: "", &on_partial)
        timeout = timeout_of(arguments["timeout"])
        raise "Command aborted" if signal&.aborted?
        explicit = arguments.fetch("background", false)
        unless explicit == false || (explicit == true && tasks&.enabled)
          raise "Background commands are disabled in this session."
        end
        timeout ||= 120.0 if tasks
        unless File.directory?(@cwd)
          raise "Working directory does not exist: #{@cwd}\nCannot execute bash commands."
        end

        output = OutputAccumulator.new(dir: @tmp_dir, prefix: OutputFiles::PREFIX)
        command = arguments["command"].to_s
        confined = @sandbox&.available? == true
        sandbox = @sandbox
        if tasks&.enabled && ((sandbox && confined) || unsandboxed_background_allowed?)
          argv = sandbox && confined ? sandbox.wrap([SHELL, "-c", command]) : [SHELL, "-c", command]
          job = tasks.reserve(call_id, command, @cwd, @tmp_dir, explicit == true)
          run = job.follow(argv, command_environment, timeout || 120.0, output, signal) do |partial|
            on_partial&.call(partial)
          end
          return run if run.is_a?(Result)
        else
          raise "Background commands require a sandbox." if explicit

          run = follow(command, timeout, output, signal, confined: confined, &on_partial)
        end
        result = answer(run, timeout, output)
        # What a command prints only decides whether to ask, never to run again.
        return result unless confined && result.is_error && output.snapshot.content.match?(DENIED)
        # Read before asking, so that the answer covers no later change.
        launch = Bash.launch(command, @cwd)
        return noted(result, BOUNDARY) unless launch && @outside&.call(command)
        raise "Command aborted" if signal&.aborted?

        again = OutputAccumulator.new(dir: @tmp_dir, prefix: OutputFiles::PREFIX)
        run = follow(command, timeout, again, signal, launch: launch, &on_partial)
        return noted(result, MOVED) if run.ending == :moved

        result.spool&.discard
        noted(answer(run, timeout, again), RAN_OUTSIDE)
      end

      private

      def timeout_of(value)
        return unless value

        unless value.is_a?(Numeric) && value.to_f.finite? && value.positive?
          raise "Invalid timeout: must be a finite number of seconds"
        end
        raise "Invalid timeout: maximum is #{MAX_TIMEOUT_SECONDS} seconds" if value > MAX_TIMEOUT_SECONDS

        value.to_f
      end

      # Runs the command in a thread, which does all the reading and writing,
      # and hands the partial results to the caller's own fiber. A caller that
      # is stopped makes the thread end the command before this returns.
      def follow(command, timeout, output, signal, confined: false, launch: nil)
        updates = Thread::Queue.new
        stop = false
        stopped = -> { stop || signal&.aborted? == true }
        partials = block_given? ? updates : nil
        env = command_environment
        worker = Thread.new do
          Thread.current.report_on_exception = false
          run(command, timeout, output, stopped, partials, confined, launch, env)
        ensure
          updates.close
        end
        begin
          while (partial = updates.pop)
            yield partial
          end
          worker.value
        ensure
          stop = true
          worker.join
        end
      end

      def run(command, timeout, output, stopped, partials, confined, launch, env = command_environment)
        partials&.push(Result.new([]))
        owned = nil #: ProcessGroup?
        begin
          # tlruby ending, as by Ctrl+C, kills this thread. A kill between the
          # start of the command and the handle on it would leave the command
          # running, so it waits until the handle is kept.
          argv = [SHELL, "-c", command]
          sandbox = @sandbox
          argv = sandbox.wrap(argv) if confined && sandbox
          # A run that was asked about starts only what the question showed,
          # looked at again as the last step before it starts.
          if launch
            return Run.new(:aborted, nil, nil) if stopped.call
            return Run.new(:moved, nil, nil) unless launch == Bash.launch(command, @cwd)

            argv = launch.argv
          end
          group = Thread.handle_interrupt(Object => :never) do
            owned = ProcessGroup.new(argv, cwd: launch ? launch.cwd : @cwd, env: env)
          end
          shown = 0.0
          changed = false
          take = lambda do |chunk|
            if chunk
              output.append(chunk)
              changed = true
            end
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            next unless partials && changed && now - shown >= UPDATE_SECONDS

            partials.push(partial(output))
            shown = now
            changed = false
          end
          ending = group.follow(timeout, stopped, &take)
          status = group.status
          code = status ? status.exitstatus || (128 + status.termsig.to_i) : nil
          exit_after = group.exit_after
          # A cancelled command is ended in the background, and what it still
          # writes is dropped.
          case ending
          when :timed_out then group.terminate(&take)
          when :aborted
            @leftovers.take(group)
            owned = nil
          end
          output.finish
          partials&.push(partial(output)) if changed
          Run.new(ending, code, exit_after)
        ensure
          owned&.close
        end
      end

      # The environment as it was before Bundler changed it for tlruby, so that
      # a command's own `bundle exec` finds its own Gemfile; nil, for tlruby's
      # environment as it is, when Bundler is not loaded.
      def unsandboxed_background_allowed?
        %w[OMNIA_MAGOS_ID OMNIA_SKITARI_ID OMNIA_SKITARI_ROLE].any? do |name|
          value = ENV[name]
          value && !value.strip.empty?
        end
      end

      def command_environment
        base = Bundler.original_env if defined?(Bundler)
        id = (@session_id || Thread.current[:tlruby_session_id] || ENV["TLRUBY_SESSION_ID"]).to_s
        return base if id.empty?

        (base ? base.dup : ENV.to_h).merge("TLRUBY_SESSION_ID" => id)
      end

      def partial(output)
        cut = output.snapshot
        Result.text(cut.content, details: details(cut, output))
      end

      def details(cut, output)
        return {} unless cut.truncated

        kept = output.error ? { fullOutputError: output.error } : { fullOutputPath: output.path }
        { truncation: cut.to_h, **kept }
      end

      # What the model is shown, with where the rest went when something was cut.
      def report(output, empty:)
        cut = output.snapshot
        text = cut.content.empty? ? empty : cut.content
        return [text, {}] unless cut.truncated

        full = output.error ? "Could not save the full output: #{output.error}" : "Full output: #{output.path}"
        ["#{text}\n\n[#{shown_part(cut, output)}. #{full}]", details(cut, output)]
      end

      def shown_part(cut, output)
        first = cut.total_lines - cut.output_lines + 1
        if cut.last_line_partial
          "Showing last #{Truncate.format_size(cut.content.bytesize)} of line #{first} " \
            "(line is #{Truncate.format_size(output.last_line_bytes)})"
        else
          limit = cut.truncated_by == "lines" ? "" : " (#{Truncate.format_size(Truncate::MAX_BYTES)} limit)"
          "Showing lines #{first}-#{cut.total_lines} of #{cut.total_lines}#{limit}"
        end
      end

      def answer(run, timeout, output)
        if @capture_output
          output.spill(Spill::LIMIT)
          if run.ending == :aborted
            text, details = report(output, empty: "")
            output.discard
            return Result.text(append(text, "Command aborted"), details: details, is_error: true)
          end
          if output.path || output.error
            status = if run.ending == :timed_out
                       timed_out(run, timeout.to_f)
                     elsif run.exit_code != 0
                       "Command exited with code #{run.exit_code}"
                     end
            inline = output.inline(Spill::LIMIT)
            output.discard if inline
            text = inline || output.snapshot.content
            result = Result.text(status ? append(text, status) : text, is_error: !status.nil?)
            result.spool = output unless inline
            result.status = status
            result.work = :checked unless status
            return result
          end
        end
        case run.ending
        when :aborted then raise append(report(output, empty: "").first, "Command aborted")
        when :timed_out then raise append(report(output, empty: "").first, timed_out(run, timeout.to_f))
        end

        text, details = report(output, empty: "(no output)")
        if run.exit_code == 0
          result = Result.text(text, details: details)
          result.work = :checked
          return result
        end

        Result.text(append(text, "Command exited with code #{run.exit_code}"), details: details, is_error: true)
      end

      def timed_out(run, timeout)
        message = "Command timed out after #{number(timeout)} seconds"
        exit_after = run.exit_after
        return message unless exit_after

        "#{message}. The shell exited with code #{run.exit_code} after #{number(exit_after.round(1))} seconds, " \
          "but background processes it started kept writing output until the timeout."
      end

      # A whole number of seconds without its ".0", as the original writes it.
      def number(seconds) = seconds == seconds.to_i ? seconds.to_i : seconds

      def noted(result, note)
        text = result.content.filter_map { |part| part.text if part.is_a?(LLM::Text) }.join
        annotated = Result.text("#{text}\n\n#{note}", details: result.details, is_error: result.is_error)
        annotated.spool = result.spool
        annotated.status = [result.status, note].compact.join("\n\n")
        annotated.work = result.work
        annotated
      end

      def append(text, status) = text.empty? ? status : "#{text}\n\n#{status}"
    end
  end
end
