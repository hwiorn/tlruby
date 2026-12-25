# frozen_string_literal: true

require_relative "../hang_watch"
require_relative "../reporter"

module TLRuby
  module TUI
    # The part of App that writes down its errors and watches for a screen that
    # stops answering.
    class App
      private

      # Writes down the failure of what was asked for, and says where, to go
      # after its reason; nothing without an error log.
      def logged_at(where, error)
        reporter = @reporter or return ""

        entry = reporter.record(where, error, handled: "showed the error")
        entry.written ? " (details in #{reporter.log.shown_path})" : ""
      end

      # A task that beats for the watch of hangs and says when it has answered
      # after one, or nil without an error log.
      def watch_for_hangs(task)
        log = @reporter&.log or return
        watch = @watch = HangWatch.new(log, thread: Thread.current).start
        task.async do
          loop do
            seconds = watch.beat
            tell_of_hang(seconds, log) if seconds
            sleep HangWatch::BEAT_SECONDS
          end
        end
      end

      def tell_of_hang(seconds, log)
        length = format("%.1f", seconds)
        notice("tlruby did not respond for #{length} s (details in #{log.shown_path})", :error)
      end

      # Runs what holds the thread on purpose, unwatched.
      def unwatched(&block)
        watch = @watch
        watch ? watch.pause(&block) : yield
      end
    end
  end
end
