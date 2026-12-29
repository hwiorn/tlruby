# frozen_string_literal: true

module TLRuby
  module TUI
    # /timer <duration> <task> | status: schedules a one-shot wake-up timer
    # using the built-in tasks service. Accepts short/long units (s/sec, m/min,
    # h/hr) and treats a bare integer as minutes.
    module TimerCommand
      DESCRIPTION = "Schedule a one-shot timer (<duration> <task> | status)"
      MIN_SECONDS = 1
      MAX_SECONDS = 86_400 * 7
      DURATION_PATTERN = /\A(\d+)(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours)?\z/i

      def self.parse_duration(token, min_seconds: MIN_SECONDS, max_seconds: MAX_SECONDS)
        return nil unless token.is_a?(String)

        match = token.strip.match(DURATION_PATTERN)
        return nil unless match

        amount = match[1].to_i
        return nil if amount <= 0

        raw_unit = match[2]&.downcase
        multiplier, unit = case raw_unit
                           when "s", "sec", "secs", "second", "seconds" then [1, "s"]
                           when "h", "hr", "hrs", "hour", "hours" then [3600, "h"]
                           else [60, "m"]
                           end
        seconds = amount * multiplier
        return nil if seconds < min_seconds || seconds > max_seconds

        [seconds, "#{amount}#{unit}"]
      end

      def self.parse(text)
        trimmed = text.to_s.strip
        return nil unless (match = trimmed.match(/\A(\S+)\s+(.+)\z/m))

        duration = parse_duration(match[1])
        return nil unless duration

        task = match[2].to_s.strip
        return nil if task.empty?

        seconds, label = duration
        [seconds, label, task]
      end

      def self.run(argument, host)
        trimmed = argument.to_s.strip
        if trimmed.empty? || trimmed == "status" || trimmed == "list"
          return host.open_tasks(filter: :timer) if host.respond_to?(:open_tasks)

          host.notice("Usage: /timer <5min|1h|30s|5> <task> | status", :error)
          return
        end

        parsed = parse(trimmed)
        unless parsed
          host.notice("Usage: /timer <5min|1h|30s|5> <task> | status", :error)
          return
        end

        seconds, label, task = parsed
        unless host.respond_to?(:schedule_timer)
          host.notice("Timer service is unavailable in this session.", :error)
          return
        end

        number = host.schedule_timer(seconds, task)
        if number
          host.notice("Timer scheduled (Task ##{number}, in #{label}): #{task}")
        else
          host.notice("Timer service is unavailable in this session.", :error)
        end
      rescue StandardError => error
        host.notice("Could not schedule timer: #{error.message}", :error)
      end
    end
  end
end
