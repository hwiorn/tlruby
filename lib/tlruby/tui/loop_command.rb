# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require "tmpdir"

module TLRuby
  module TUI
    # /loop <interval> <prompt> | <N>x <prompt> | status | stop:
    # schedules recurring interval loops or bounded N-iteration loops.
    module LoopCommand
      DESCRIPTION = "Run a recurring or bounded loop (<interval> <prompt> or <N>x <prompt>)"
      MIN_SECONDS = 5
      MAX_SECONDS = 86_400
      MAX_COUNT = 20

      def self.run(argument, host)
        trimmed = argument.to_s.strip
        return show_status(host) if trimmed.empty? || trimmed == "status"
        return stop_loop(host) if trimmed == "stop"

        parsed = parse(trimmed)
        unless parsed
          host.notice("Usage: /loop <5s|5m|1h> <prompt> | /loop <1..20>x <prompt> | status | stop", :error)
          return
        end

        mode, value, label, prompt = parsed
        record = {
          "mode" => mode.to_s,
          "value" => value,
          "label" => label,
          "prompt" => prompt,
          "state" => "running",
          "started_at" => Time.now.utc.iso8601
        }
        write_state(state_path(host), record)

        if mode == :interval
          instruction = "Recurring loop (every #{label}, #{value}s): #{prompt}\nAfter completing this check, use the timer tool with delay_seconds=#{value} to schedule the next check unless the goal is done or the user stops the loop."
          host.send_prompt(instruction)
          host.notice("Loop started (every #{label}): #{prompt}")
        else
          instruction = "Bounded loop (#{value} iterations max): #{prompt}\nTrack progress with todo and stop early once verified or after #{value} iterations."
          host.send_prompt(instruction)
          host.notice("Bounded loop started (#{label}): #{prompt}")
        end
      end

      def self.parse(text)
        if (m = text.match(/\A(\d+)([smhSMH])\s+(.+)\z/m))
          amount = m[1].to_i
          unit = m[2].to_s.downcase
          prompt = m[3].to_s.strip
          return nil if prompt.empty?

          multiplier = case unit
                       when "s" then 1
                       when "m" then 60
                       else 3600
                       end
          seconds = amount * multiplier
          return nil if seconds < MIN_SECONDS || seconds > MAX_SECONDS

          return [:interval, seconds, "#{amount}#{unit}", prompt]
        end

        if (m = text.match(/\A(\d+)[xX]\s+(.+)\z/m))
          count = m[1].to_i
          prompt = m[2].to_s.strip
          return nil if prompt.empty? || count < 1 || count > MAX_COUNT

          return [:bounded, count, "#{count}x", prompt]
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

      private_class_method :safe_id, :show_status, :stop_loop, :write_state
    end
  end
end
