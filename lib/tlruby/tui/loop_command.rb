# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require "tmpdir"

require_relative "picker"
require_relative "timer_command"

module TLRuby
  module TUI
    # /loop <interval> <prompt> | <N>x <prompt> | status | resume | stop:
    # schedules recurring interval loops or bounded N-iteration loops.
    module LoopCommand
      DESCRIPTION = "Run, inspect, resume, or stop a recurring or bounded loop"
      MIN_SECONDS = 5
      MAX_SECONDS = 86_400
      MAX_COUNT = 100

      def self.run(argument, host)
        trimmed = argument.to_s.strip
        return show_status(host) if trimmed.empty? || trimmed == "status"
        return stop_loop(host) if trimmed == "stop"
        return resume_loop(host) if trimmed == "resume"

        parsed = parse(trimmed)
        unless parsed
          host.notice("Usage: /loop <1..#{MAX_COUNT}>[x] <prompt> | /loop <5s|5min|1h> [N] <prompt> | status | resume | stop", :error)
          return
        end

        mode, value, label, prompt, max_count = parsed
        path = state_path(host)
        existing = read_state(path)
        if existing && existing["state"] == "running"
          return confirm_replace(existing, path, mode, value, label, prompt, max_count, host)
        end

        launch_loop(path, mode, value, label, prompt, max_count, host)
      end

      def self.confirm_replace(existing, path, mode, value, label, prompt, max_count, host)
        # Popup host methods are checked at runtime via respond_to?.
        # @type var popup_host: untyped
        popup_host = host
        unless popup_host.respond_to?(:ask_popup)
          host.notice("Loop already running (#{existing["label"]}); use /loop stop first.", :note)
          return
        end

        text = "An active loop (#{existing["label"]}) is already running:\n#{existing["prompt"]}\n\n" \
               "Stop the existing loop and start the new one?"
        choices = [
          Picker::Item.new(value: true, title: "Replace", description: "Stop existing loop and start the new one"),
          Picker::Item.new(value: false, title: "Keep", description: "Keep the existing loop")
        ]
        popup_host.ask_popup("Replace active loop?", text, choices, safe: false) do |replace|
          if replace == true
            launch_loop(path, mode, value, label, prompt, max_count, host)
          else
            host.notice("Kept existing loop (#{existing["label"]}).", :note)
          end
        end
      end

      def self.launch_loop(path, mode, value, label, prompt, max_count, host)
        record = {
          "mode" => mode.to_s,
          "value" => value,
          "label" => label,
          "prompt" => prompt,
          "max_iterations" => max_count,
          "state" => "running",
          "started_at" => Time.now.utc.iso8601
        }
        write_state(path, record)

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

      def self.state_path(host, create_dir: true)
        session = host.session
        id = safe_id(session ? session.id : "default")
        path = session&.path
        return File.join(File.dirname(path), "#{id}.loop.json") if path

        dir = File.join(Dir.tmpdir, "tlruby-#{Process.uid}")
        FileUtils.mkdir_p(dir, mode: 0o700) if create_dir
        File.join(dir, "loop-#{id}.json")
      end

      @safe_ids = {} #: Hash[String, String]

      def self.safe_id(raw)
        str = raw.to_s
        cached = @safe_ids[str]
        return cached if cached

        @safe_ids.clear if @safe_ids.size >= 128
        cleaned = str.gsub(/[^A-Za-z0-9._-]/, "_").sub(/\A\.+/, "")
        @safe_ids[str] = cleaned.empty? ? "default" : cleaned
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
        data = read_state(path)
        unless data
          host.notice("No active loop to stop.")
          return
        end

        data["state"] = "stopped"
        data["stopped_at"] = Time.now.utc.iso8601
        write_state(path, data)
        host.notice("Loop stopped.")
      rescue JSON::ParserError, SystemCallError => error
        host.notice("Loop state error: #{error.message}", :error)
      end

      def self.resume_loop(host)
        path = state_path(host)
        data = read_state(path)
        unless data
          host.notice("No loop state to resume.", :error)
          return
        end

        if data["state"] == "running"
          host.notice("Loop is already running (#{data["label"]}).", :note)
          return
        end

        mode = data["mode"].to_s == "interval" ? :interval : :bounded
        value = data["value"].to_i
        label = data["label"].to_s
        prompt = data["prompt"].to_s
        max_count = data["max_iterations"].is_a?(Integer) ? data["max_iterations"] : nil
        launch_loop(path, mode, value, label, prompt, max_count, host)
        host.notice("Loop resumed (#{label}): #{prompt}")
      rescue JSON::ParserError, SystemCallError => error
        host.notice("Loop state error: #{error.message}", :error)
      end

      def self.read_state(path)
        return nil unless File.exist?(path)

        data = JSON.parse(File.read(path))
        data.is_a?(Hash) ? data : nil
      rescue JSON::ParserError, SystemCallError
        nil
      end

      def self.write_state(path, data)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, JSON.generate(data))
        @label_checked_at.delete(path)
      end

      @label_cache = {} #: Hash[String, [Time?, String?]]
      @label_checked_at = {} #: Hash[String, Float]
      @active_paths = {} #: Hash[String, String]
      LABEL_CHECK_INTERVAL = 0.5

      def self.active_label(host)
        session = host.session
        cache_key = session ? (session.path || session.id) : ""
        path = @active_paths[cache_key]
        unless path
          @active_paths.clear if @active_paths.size >= 64
          path = @active_paths[cache_key] = state_path(host, create_dir: false)
        end
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        checked_at = @label_checked_at[path]
        if checked_at && (now - checked_at) < LABEL_CHECK_INTERVAL
          cached = @label_cache[path]
          return cached ? cached[1] : nil
        end

        @label_checked_at[path] = now
        unless File.exist?(path)
          @label_cache[path] = [nil, nil]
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

      private_class_method :safe_id, :confirm_replace, :launch_loop, :show_status, :stop_loop, :resume_loop, :read_state, :write_state
    end
  end
end
