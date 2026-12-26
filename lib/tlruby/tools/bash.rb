# frozen_string_literal: true

# Adapted from Pi's bash tool (packages/coding-agent/src/core/tools/bash.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "tmpdir"
require_relative "../output_files"
require_relative "output_accumulator"
require_relative "pipeline"
require_relative "process_group"
require_relative "search"
require_relative "truncate"

module TLRuby
  module Tools
    class Bash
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
      # What a timer of the original can hold.
      MAX_TIMEOUT_SECONDS = 2_147_483.647
      # The shortest time between two partial results.
      UPDATE_SECONDS = 0.1
      SHELL = File.executable?("/bin/bash") ? "/bin/bash" : Search.program("bash") || "sh"

      # How a command ended: +ending+ is :exited, :timed_out or :aborted, and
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
        def initialize(cwd: Dir.pwd)
          @cwd = cwd
        end

        def name = "bash"

        def apply(context)
          tool = Bash.new(cwd: @cwd)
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

      def initialize(cwd: Dir.pwd, tmp_dir: Dir.tmpdir)
        @cwd = cwd
        @tmp_dir = tmp_dir
        @leftovers = Leftovers.new
      end

      # Kills what cancelled commands left running.
      def close = @leftovers.close

      def name = "bash"

      def description = DESCRIPTION

      def parameters = PARAMETERS

      # What a command changes cannot be known, so as in Pi it waits for no
      # file and runs beside edits and writes of the same turn.
      def changed_path(_arguments) = nil

      def execute(arguments, signal:, &on_partial)
        timeout = timeout_of(arguments["timeout"])
        raise "Command aborted" if signal&.aborted?
        unless File.directory?(@cwd)
          raise "Working directory does not exist: #{@cwd}\nCannot execute bash commands."
        end

        output = OutputAccumulator.new(dir: @tmp_dir, prefix: OutputFiles::PREFIX)
        run = follow(arguments["command"].to_s, timeout, output, signal, &on_partial)
        answer(run, timeout, output)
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
      def follow(command, timeout, output, signal)
        updates = Thread::Queue.new
        stop = false
        stopped = -> { stop || signal&.aborted? == true }
        partials = block_given? ? updates : nil
        worker = Thread.new do
          Thread.current.report_on_exception = false
          run(command, timeout, output, stopped, partials)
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

      def run(command, timeout, output, stopped, partials)
        partials&.push(Result.new([]))
        owned = nil #: ProcessGroup?
        begin
          # tlruby ending, as by Ctrl+C, kills this thread. A kill between the
          # start of the command and the handle on it would leave the command
          # running, so it waits until the handle is kept.
          group = Thread.handle_interrupt(Object => :never) do
            owned = ProcessGroup.new([SHELL, "-c", command], cwd: @cwd, env: command_environment)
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
      def command_environment = (Bundler.original_env if defined?(Bundler))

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
        case run.ending
        when :aborted then raise append(report(output, empty: "").first, "Command aborted")
        when :timed_out then raise append(report(output, empty: "").first, timed_out(run, timeout.to_f))
        end

        text, details = report(output, empty: "(no output)")
        return Result.text(text, details: details) if run.exit_code == 0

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

      def append(text, status) = text.empty? ? status : "#{text}\n\n#{status}"
    end
  end
end
