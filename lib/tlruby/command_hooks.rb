# frozen_string_literal: true

require "json"
require "tmpdir"
require "shellwords"
require "digest"
require_relative "hooks"
require_relative "profile"
require_relative "tools/process_group"

module TLRuby
  # Commands consume a single JSON event. An allow is not a policy permit:
  # the caller must still check every other guard and the exact operation.
  class CommandHooks
    EVENTS = { "PreToolUse" => "tool_call", "Stop" => "agent_end", "SessionStart" => "session_start" }.freeze
    OUTPUT = 64 * 1024
    class Invalid < StandardError; end

    def self.parse(events, cwd:, origin:)
      raise Invalid, "hooks must be an object" unless events.is_a?(Hash)

      hooks = [] #: Array[CommandHooks]
      events.each do |event, groups|
        raise Invalid, "unsupported hook event" unless EVENTS.key?(event) && groups.is_a?(Array)

        groups.each do |group|
          raise Invalid, "expected a hook group" unless group.is_a?(Hash) && group["hooks"].is_a?(Array)

          matcher = group["matcher"]
          unless matcher.nil? || (matcher.is_a?(String) && !matcher.empty?)
            raise Invalid, "expected a tool name"
          end
          group["hooks"].each do |entry|
            raise Invalid, "expected a command hook" unless entry.is_a?(Hash) && entry["type"] == "command"

            command = entry["command"]
            timeout = entry.fetch("timeout", 10)
            unless command.is_a?(String) && !command.strip.empty? && !command.include?("\0") &&
                   timeout.is_a?(Numeric) && timeout.positive? && timeout <= 600
              raise Invalid, "expected a command and a timeout of up to 600 seconds"
            end

            hooks << new(event.to_s, command, timeout.to_f, matcher, cwd, origin)
          end
        end
      end
      hooks
    end

    def initialize(event, command, timeout, matcher, cwd, origin)
      @event = event
      @command = command
      @timeout = timeout
      @cwd = cwd
      @origin = origin
      @project = false
      @only = matcher.split("|") if event == "PreToolUse" && matcher && matcher != "*"
    end

    def description = clean(@command)

    # Project hooks use a fixed search path and no inherited credentials. Capture
    # a directly named script (or the script given to an interpreter) before
    # asking. A compound shell program belongs in a reviewable script file.
    def capture
      @project = true
      redirect = @command.match?(%r{\A(?:echo|printf) [\w. -]+ >>? /[\w./-]+\z})
      raise Invalid if !redirect && @command.match?(/[;|&$\x60<>\n*?()\[\]~]/)

      words = Shellwords.split(@command)
      first = words.fetch(0)
      index = %w[sh bash ruby python python3 node].include?(File.basename(first)) ? 1 : 0
      if index.zero? && !first.include?("/")
        # An indirect launcher (env, exec, source, ...) could select an
        # unrecorded project script. Only literal, self-contained builtins.
        raise Invalid unless %w[echo printf true false].include?(first)

        return "builtin"
      end

      target = words.fetch(index)
      raise Invalid if target.start_with?("-")
      if index == 1 && first.include?("/") && !%w[/bin /usr/bin /usr/local/bin].include?(File.dirname(first))
        raise Invalid
      end

      path = File.expand_path(target, @cwd)
      raise Invalid unless path.start_with?("#{@cwd}/")
      raise Invalid if index.zero? && !File.executable?(path)

      bytes = yield path
      @target = [words, index, bytes]
      Digest::SHA256.hexdigest(bytes)
    rescue ArgumentError, IndexError
      raise Invalid, "ambiguous project command"
    end

    def launch(folder)
      target = @target or return ["/bin/sh", "-c", @command]

      words, index, bytes = target
      path = File.join(folder, "command")
      File.binwrite(path, bytes)
      File.chmod(0o700, path)
      words.dup.tap { |argv| argv[index] = path }
    end

    def install(hooks, index, startup: "session_start")
      point = @event == "SessionStart" ? startup : EVENTS.fetch(@event)
      channel = "command:#{point}"
      hooks.around(channel, plugin: "Hook: #{clean(@command)}", at: [clean(@origin), index],
                            guard: true, limit: nil, only: @only) do |json, following|
        question = perform(json)
        rest = following.call
        question ? [question, *rest] : rest
      end
    end

    private

    def clean(text)
      shown = Profile.printable(Hooks.masked(text))
      shown.gsub(/(?:sk-|token=|bearer\s+)[^\s]+/i, "[redacted]")
    end

    def perform(json)
      raise Invalid, "Operation aborted" if Hooks.current_signal&.aborted?

      Dir.mktmpdir("tlruby-event") do |folder|
        path = File.join(folder, "event")
        File.open(path, "w+", 0o600) do |input|
          File.unlink(path)
          input.puts(json)
          input.rewind
          IO.pipe do |errors, writer|
            env = { "PATH" => "/usr/local/bin:/usr/bin:/bin" } if @project
            owner = Tools::ProcessGroup.new(launch(folder), cwd: @cwd, env: env, hook_io: [input, writer])
            begin
              writer.close
              finish(owner, errors)
            ensure
              owner.close
            end
          end
        end
      end
    rescue SystemCallError, IOError => error
      raise Invalid, "hook command unavailable (#{error.class})"
    end

    def finish(owner, errors)
      output = +"".b
      diagnostic = +"".b
      stopped = -> { Hooks.current_signal&.aborted? == true }
      state = owner.follow(@timeout, stopped) do |chunk|
        output << chunk if chunk
        read_error(errors, diagnostic)
        raise Invalid, "hook output exceeded the limit" if output.bytesize > OUTPUT
      end
      raise Invalid, "Operation aborted" if state == :aborted
      raise Invalid, "hook timed out" if state == :timed_out

      read_error(errors, diagnostic)
      unless owner.status&.success?
        # Some hooks (e.g. Claude/Omnia PreToolUse) emit structured JSON even on non-zero exit.
        unless output.strip.empty?
          begin
            parsed = JSON.parse(output, allow_duplicate_key: false)
            if parsed.is_a?(Hash)
              # Omnia CLI environment errors (e.g. missing host session env var) should not hard-block normal tool calls.
              return nil if parsed["schema_version"].to_s.start_with?("omnia.cli.error")

              return verdict(output)
            end
          rescue JSON::ParserError
            # Fall through to standard failure handling below.
          end
        end
        reason = clean(diagnostic).slice(0, 1024).to_s
        return nil if @event == "PreToolUse" && reason.include?("OMNIA_JEV_SESSION_STATE")

        raise Invalid, reason.empty? ? "hook command failed" : "hook command failed: #{reason}"
      end
      verdict(output)
    end

    def read_error(errors, diagnostic)
      chunk = errors.read_nonblock(OUTPUT, exception: false)
      return unless chunk.is_a?(String)

      diagnostic << chunk
      raise Invalid, "hook diagnostics exceeded the limit" if diagnostic.bytesize > OUTPUT
    end

    def verdict(output)
      return if output.strip.empty?

      result = JSON.parse(output, allow_duplicate_key: false)
      raise Invalid, "invalid hook answer" unless result.is_a?(Hash)

      unless @event == "PreToolUse"
        return if result.empty?
        raise Invalid, clean(result["reason"].to_s) if result["decision"] == "block"

        raise Invalid, "invalid hook answer"
      end

      return if result.empty?

      answer = result["hookSpecificOutput"]
      if answer
        unless answer.is_a?(Hash) &&
               (answer["hookEventName"].nil? || answer["hookEventName"] == @event) &&
               answer.fetch("permissionDecisionReason", "").is_a?(String)
          raise Invalid, "invalid hook verdict"
        end
        decision = answer["permissionDecision"]
        raw_reason = answer["permissionDecisionReason"].to_s
        return nil if decision.nil? && result["continue"] != false
      elsif result.key?("decision") || result.key?("permissionDecision")
        decision = (result["permissionDecision"] || result["decision"]).to_s
        raw_reason = (result["permissionDecisionReason"] || result["reason"]).to_s
      else
        return nil if result["continue"] == true

        raise Invalid, "invalid hook verdict"
      end

      reason = clean(raw_reason)[0, 1024].to_s
      case decision
      when "allow" then nil
      when "ask" then reason.empty? ? "A command hook asks for approval" : reason
      when "deny", "block" then raise Invalid, reason.empty? ? "hook denied" : reason
      else raise Invalid, "invalid hook verdict"
      end
    rescue JSON::ParserError
      raise Invalid, "invalid hook JSON"
    end
  end
end
