# frozen_string_literal: true

# Adapted from Pi's grep tool (packages/coding-agent/src/core/tools/grep.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require_relative "ruby_grep"
require_relative "search"

module TLRuby
  module Tools
    class Grep
      include Spill::Source

      DEFAULT_LIMIT = 100
      DESCRIPTION = "Search file contents for a pattern. Returns matching lines with file paths and line numbers. " \
                    "Respects .gitignore. Output is truncated to #{DEFAULT_LIMIT} matches or " \
                    "#{Truncate::MAX_BYTES / 1024}KB (whichever is hit first). Long lines are truncated to " \
                    "#{Truncate::MAX_LINE_CHARS} chars.".freeze
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "pattern" => { "type" => "string", "description" => "Search pattern (regex or literal string)" },
          "path" => { "type" => "string", "description" => "Directory or file to search (default: current directory)" },
          "glob" => { "type" => "string",
                      "description" => "Filter files by glob pattern relative to path, e.g. 'src/**/*.ts'. Without " \
                                       "'/', e.g. '*.ts', it matches file names at any depth" },
          "ignoreCase" => { "type" => "boolean", "description" => "Case-insensitive search (default: false)" },
          "literal" => { "type" => "boolean",
                         "description" => "Treat pattern as literal string instead of regex (default: false)" },
          "context" => { "type" => "number",
                         "description" => "Number of lines to show before and after each match (default: 0)" },
          "limit" => { "type" => "number",
                       "description" => "Maximum number of matches to return (default: #{DEFAULT_LIMIT})" }
        },
        "required" => ["pattern"]
      }.freeze

      # Turns the matching and context lines of a search into the result, and
      # says when to stop: once one match past the limit shows that there were more.
      class Matches
        def initialize(limit, context, capture = nil, &label)
          @limit = limit
          @context = context
          @label = label
          @model = !capture.nil?
          @listing = Search::Listing.new(capture)
          @count = @window_end = 0
          @last_file = nil
          @full = @more = @cut_lines = false
        end

        def add(file, number, text, match)
          unless @full
            push(file, number, text, match)
            count(number) if match
            return false
          end

          inside = file == @last_file && number <= @window_end
          # A match within the last match's context is shown as context.
          push(file, number, text, false) if inside
          @more ||= match
          @more && !(inside && number < @window_end)
        end

        def result
          return Result.text("No matches found") if @count.zero?

          details = {} #: Hash[Symbol, untyped] # untyped: see Result
          before = [] #: Array[String]
          after = [] #: Array[String]
          if @more
            before << "#{@limit} matches limit reached. Use limit=#{@limit * 2} for more, or refine pattern"
            details[:matchLimitReached] = @limit
          end
          if @cut_lines
            after << "Some lines truncated to #{Truncate::MAX_LINE_CHARS} chars. Use read tool to see full lines"
          end
          details[:linesTruncated] = true if @cut_lines
          @listing.result(details, before: before, after: after)
        end

        private

        def count(number)
          @count += 1
          return if @count < @limit

          @full = true
          @window_end = number + @context
        end

        def push(file, number, text, match)
          @last_file = file
          # Only the line ending goes: a lone CR inside a line is text.
          raw = text.delete_suffix("\n").delete_suffix("\r")
          if @model && raw.bytesize <= Spill::LIMIT
            line = raw
          else
            line, cut = Truncate.line(raw)
            @cut_lines ||= cut
          end
          separator = match ? ":" : "-"
          prefix = "#{@label.call(file)}#{separator}#{number}#{separator} "
          @listing.add(prefix + line, prefix + raw)
        end
      end

      class Plugin
        def initialize(cwd: Dir.pwd)
          @cwd = cwd
        end

        def name = "grep"

        def apply(context)
          context.tool(Grep.new(cwd: @cwd))
        end
      end

      def initialize(cwd: Dir.pwd, rg: Search.program("rg"))
        @cwd = cwd
        @rg = rg
      end

      def name = "grep"

      def description = DESCRIPTION

      def parameters = PARAMETERS

      def changed_path(_arguments) = nil

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        Files.apart { capturing(signal) { |capture| search(arguments, signal, capture) } }
      end

      private

      def search(arguments, signal, capture)
        path, stat = Search.locate(arguments["path"], @cwd)
        path = File.realpath(path)
        directory = stat.directory?
        context = Search.whole(arguments["context"], 0, at_least: 0)
        matches = Matches.new(Search.limit(arguments["limit"], DEFAULT_LIMIT), context, capture) do |file|
          directory ? file.delete_prefix("./") : File.basename(file)
        end
        # Neither rg nor the fallback takes a leading "./" in a glob; "!" negates.
        glob = arguments["glob"]&.to_s&.sub(%r{\A(!?)(?:\./)+}, "\\1")
        pattern = arguments["pattern"].to_s
        ignore_case = arguments["ignoreCase"] == true
        literal = arguments["literal"] == true
        rg = @rg
        if rg
          ripgrep(rg, path, directory, matches, signal, pattern: pattern, glob: glob, context: context,
                                                        ignore_case: ignore_case, literal: literal)
        else
          fallback = RubyGrep.new(pattern: pattern, glob: glob, context: context, ignore_case: ignore_case,
                                  literal: literal, signal: signal)
          fallback.search(path, directory) { |file, number, text, match| matches.add(file, number, text, match) }
        end
        result = matches.result
        result.touched = path
        result
      end

      def ripgrep(rg, path, directory, matches, signal, pattern:, glob:, context:, ignore_case:, literal:)
        # --no-config: the parameters must mean the same under any user setup.
        arguments = [rg, "--no-config", "--json", "--line-number", "--color=never", "--hidden"]
        arguments << "--ignore-case" if ignore_case
        arguments << "--fixed-strings" if literal
        arguments.push("--glob", glob) if glob
        arguments.push("--context", context.to_s) if context.positive?
        # After "--" a pattern that starts with "-" is still a pattern. rg reads
        # --glob against its own directory, so a folder is searched from inside.
        arguments.push("--", pattern, directory ? "." : path)
        chdir = directory ? path : File.dirname(path)
        status, errors = Search.run(arguments, chdir: chdir, signal: signal) { |line| event(line, matches) }
        return if status.nil? || status == 0 || status == 1

        message = errors.to_s.strip
        raise message.empty? ? "ripgrep exited with code #{status}" : message
      end

      def event(line, matches)
        event = JSON.parse(line.force_encoding(Encoding::UTF_8))
        kind = event["type"]
        return false unless kind == "match" || kind == "context"

        data = event.fetch("data")
        matches.add(decode(data.fetch("path")), data.fetch("line_number"), decode(data.fetch("lines")), kind == "match")
      end

      # rg gives text that is not UTF-8 as base64 bytes.
      def decode(field)
        field["text"] || field.fetch("bytes").unpack1("m").to_s.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
      end
    end
  end
end
