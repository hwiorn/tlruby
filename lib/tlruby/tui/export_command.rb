# frozen_string_literal: true

# The command and the taking of its path, in quotes or as its first word,
# follow Pi (packages/coding-agent/src/modes/interactive/interactive-mode.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require_relative "../session/export"

module TLRuby
  module TUI
    # /export [path]: the conversation goes into a file while the screen and a
    # run go on.
    module ExportCommand
      DESCRIPTION = "Export the session to a file (HTML, or a .jsonl session)"
      # How long the file is made before the keys and the run get a turn.
      SLICE = 0.005

      def self.run(argument, host)
        session = host.session
        path = Session::Export.target(path_of(argument), cwd: Dir.pwd, home: Dir.home, id: session.id)
        source = Session::Export.snapshot(session)
        Async { write(source, path, host) }
      rescue Session::Export::Error => error
        host.notice(error.message, :error)
      end

      # As Pi takes it: what stands in quotes, or else the first word. nil for
      # no path, also for a quote that is not closed.
      def self.path_of(argument)
        given = argument.lstrip
        return given[/\A(["'])(.*?)\1/m, 2] if given.start_with?("\"", "'")

        given[/\A\S+/]
      end

      def self.write(source, path, host)
        Session::Export.write(source, path, pause: breather)
        host.notice(Session::Export.advice(path))
      rescue Session::Export::Error => error
        host.notice(error.message, :error)
      rescue StandardError => error
        host.notice("/export failed: #{error.message}", :error)
      end

      def self.breather
        since = clock
        lambda do
          next if clock - since < SLICE

          sleep(0)
          since = clock
        end
      end

      def self.clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      private_class_method :write, :breather, :clock
    end
  end
end
