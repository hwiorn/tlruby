# frozen_string_literal: true

# Adapted from Pi's ls tool (packages/coding-agent/src/core/tools/ls.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "search"

module TLRuby
  module Tools
    class Ls
      include Spill::Source

      DEFAULT_LIMIT = 500
      DESCRIPTION = "List directory contents. Returns entries sorted alphabetically, with '/' suffix for " \
                    "directories. Includes dotfiles. Output is truncated to #{DEFAULT_LIMIT} entries or " \
                    "#{Truncate::MAX_BYTES / 1024}KB (whichever is hit first).".freeze
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "path" => { "type" => "string", "description" => "Directory to list (default: current directory)" },
          "limit" => { "type" => "number",
                       "description" => "Maximum number of entries to return (default: #{DEFAULT_LIMIT})" }
        }
      }.freeze

      class Plugin
        def initialize(cwd: Dir.pwd)
          @cwd = cwd
        end

        def name = "ls"

        def apply(context)
          context.tool(Ls.new(cwd: @cwd))
        end
      end

      def initialize(cwd: Dir.pwd)
        @cwd = cwd
      end

      def name = "ls"

      def description = DESCRIPTION

      def parameters = PARAMETERS

      def changed_path(_arguments) = nil

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        Files.apart { capturing(signal) { |capture| list(arguments, signal, capture) } }
      end

      private

      def list(arguments, signal, capture)
        folder, stat = Search.locate(arguments["path"], @cwd)
        raise "Not a directory: #{folder}" unless stat.directory?

        limit = Search.limit(arguments["limit"], DEFAULT_LIMIT)
        found = Search::Listing.new(capture)
        more = false
        names(folder).each do |name|
          raise "Operation aborted" if signal&.aborted?
          break more = true if found.count == limit

          entry = entry(folder, name)
          found << entry if entry
        end
        return Result.text("(empty directory)") if found.count.zero?
        return found.result({}) unless more

        found.result({ entryLimitReached: limit },
                     before: ["#{limit} entries limit reached. Use limit=#{limit * 2} for more"])
      end

      # Ordered without regard to case.
      def names(folder)
        Dir.children(folder).sort_by { |name| [name.scrub.downcase, name] }
      rescue SystemCallError => error
        raise "Cannot read directory: #{Files.failure(error, "scandir", folder)}"
      end

      # The name, with "/" for a folder or a link to one, or nil for what cannot
      # be looked at, such as a link that leads nowhere.
      def entry(folder, name)
        directory = File.stat(File.join(folder, name)).directory?
        directory ? "#{name.scrub}/" : name.scrub
      rescue SystemCallError
        nil
      end
    end
  end
end
