# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require "tmpdir"

require_relative "timer_command"

module TLRuby
  module TUI
    # /loop <interval> <prompt> | <N>x <prompt> | status | stop:
    # schedules recurring interval loops or bounded N-iteration loops.
    module LoopCommand
      DESCRIPTION = "Run a recurring or bounded loop (<N|Nx> <prompt> or <interval> <prompt>)"
      MIN_SECONDS = 5
      MAX_SECONDS = 86_400
      MAX_COUNT = 100

      def self.run(argument, host)
        trimmed = argument.to_s.strip
        return show_status(host) if trimmed.empty? || trimmed == "status"
        return stop_loop(host) if trimmed == "stop"

        parsed = parse(trimmed)
        unless parsed
          host.notice("Usage: /loop <1..#{MAX_COUNT}>[x] <prompt> | /loop <5s|5min|1h> [N] <prompt> | status | stop", :error)
          return
        end

        mode, value, label, prompt, max_count = parsed
        record = {
          "mode" => mode.to_s,
          "value" => value,
          "label" => label,
          "prompt" => prompt,
          "max_iterations" => max_count,
          "state" => "running",
          "started_at" => Time.now.utc.iso8601
        }
        write_state(state_path(host), record)

        if mode == :interval
          limit_note = max_count ? ", max #{max_count} iterations" : ""
          instruction = "Recurring loop (every #{label}, #{value}s#{limit_note}): #{prompt}\nAfter completing this check, use the timer tool with seconds=#{value} to schedule the next check unless the goal is done, #{max_count ? "#{max_count} iterations have completed, " : ""}or the user stops the loop."
          host.send_prompt(instruction)
          host.notice("Loop started (every #{label}#{limit_note}): #{prompt}")
        else
          instruction = "Bounded loop (#{value} iterations max): #{prompt}\nTrack progress with todo and stop early once verified or after #{value} iterations."
          host.send_prompt(instruction)
          host.notice("Bounded loop started (#{label}): #{prompt}")
        end
      end

      def self.parse(text)
        if (m = text.match(/\A(\S+)\s+(\d+)[xX]?\s+(.+)\z/m))
          duration = TimerCommand.parse_duration(m[1], min_seconds: MIN_SECONDS, max_seconds: MAX_SECONDS)
          count = m[2].to_i
          prompt = m[3].to_s.strip
          if duration && !prompt.empty? && count >= 1 && count <= MAX_COUNT
            seconds, label = duration
            return [:interval, seconds, label, prompt, count]
          end
        end

        if (m = text.match(/\A(\d+)[xX]?\s+(.+)\z/m))
          count = m[1].to_i
          prompt = m[2].to_s.strip
          return nil if prompt.empty? || count < 1 || count > MAX_COUNT

          return [:bounded, count, "#{count}x", prompt, count]
        end

        if (m = text.match(/\A(\S+)\s+(.+)\z/m))
          duration = TimerCommand.parse_duration(m[1], min_seconds: MIN_SECONDS, max_seconds: MAX_SECONDS)
          prompt = m[2].to_s.strip
          return nil if !duration || prompt.empty?

          seconds, label = duration
          return [:interval, seconds, label, prompt, nil]
        end

        nil
      end

      def self.state_path(host)
        session = host.session
        id = safe_id(session ? session.id : "default")
        path = session&.path
        return File.join(File.dirname(path), "#{id}.loop.json") if path

        dir = File.join(Dir.tmpdir, "tlruby-#{Process.uid}")
        FileUtils.mkdir_p(dir, mode: 0o700)
        File.join(dir, "loop-#{id}.json")
      end

      def self.safe_id(raw)
        cleaned = raw.to_s.gsub(/[^A-Za-z0-9._-]/, "_").sub(/\A\.+/, "")
        cleaned.empty? ? "default" : cleaned
      end

      def self.show_status(host)
        path = state_path(host)
        unless File.exist?(path)
          host.notice("No active loop in this session.")
          return
        end

        data = JSON.parse(File.read(path))
        lines = [
          "Mode: #{data["mode"]}",
          "Schedule: #{data["label"]}",
          "State: #{data["state"]}",
          "Prompt: #{data["prompt"]}",
          "Started: #{data["started_at"]}"
        ]
        host.open_popup("Loop", lines.join("\n"))
      rescue JSON::ParserError, SystemCallError => error
        host.notice("Loop state error: #{error.message}", :error)
      end

      def self.stop_loop(host)
        path = state_path(host)
        unless File.exist?(path)
          host.notice("No active loop to stop.")
          return
        end

        data = JSON.parse(File.read(path))
        data["state"] = "stopped"
        data["stopped_at"] = Time.now.utc.iso8601
        write_state(path, data)
        host.notice("Loop stopped.")
      rescue JSON::ParserError, SystemCallError => error
        host.notice("Loop state error: #{error.message}", :error)
      end

      def self.write_state(path, data)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, JSON.generate(data))
      end

      @label_cache = {} #: Hash[String, [Time?, String?]]

      def self.active_label(host)
        path = state_path(host)
        unless File.exist?(path)
          @label_cache.delete(path)
          return nil
        end

        mtime = File.mtime(path)
        cached = @label_cache[path]
        return cached[1] if cached && cached[0] == mtime

        data = JSON.parse(File.read(path))
        label = data["state"] == "running" ? "↻ #{data["label"]}" : nil
        @label_cache[path] = [mtime, label]
        label
      rescue JSON::ParserError, SystemCallError
        nil
      end

      private_class_method :safe_id, :show_status, :stop_loop, :write_state
    end
  end
end
