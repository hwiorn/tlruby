# frozen_string_literal: true

# Adapted from Pi's find tool (packages/coding-agent/src/core/tools/find.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "glob"
require_relative "search"
require_relative "tree"

module TLRuby
  module Tools
    class Find
      include Spill::Source

      DEFAULT_LIMIT = 1000
      DESCRIPTION = "Search for files by glob pattern. Returns matching file paths relative to the search " \
                    "directory. Respects .gitignore. Output is truncated to #{DEFAULT_LIMIT} results or " \
                    "#{Truncate::MAX_BYTES / 1024}KB (whichever is hit first).".freeze
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "pattern" => { "type" => "string",
                         "description" => "Glob pattern relative to the search directory, e.g. 'src/**/*.ts'. " \
                                          "Without '/', e.g. '*.ts', it matches file names at any depth" },
          "path" => { "type" => "string", "description" => "Directory to search in (default: current directory)" },
          "limit" => { "type" => "number", "description" => "Maximum number of results (default: #{DEFAULT_LIMIT})" }
        },
        "required" => ["pattern"]
      }.freeze

      class Plugin
        def initialize(cwd: Dir.pwd)
          @cwd = cwd
        end

        def name = "find"

        def apply(context)
          context.tool(Find.new(cwd: @cwd))
        end
      end

      def initialize(cwd: Dir.pwd, fd: Search.program("fd", "fdfind"))
        @cwd = cwd
        @fd = fd
      end

      def name = "find"

      def description = DESCRIPTION

      def parameters = PARAMETERS

      def changed_path(_arguments) = nil

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        Files.apart { capturing(signal) { |capture| search(arguments, signal, capture) } }
      end

      private

      def search(arguments, signal, capture)
        root, = Search.locate(arguments["path"], @cwd)
        limit = Search.limit(arguments["limit"], DEFAULT_LIMIT)
        pattern = arguments["pattern"].to_s.sub(%r{\A(?:\./)+}, "")
        found = Search::Listing.new(capture)
        more = false
        collect = lambda do |path|
          next more = true if found.count == limit

          found << path
          false
        end
        fd = @fd
        fd ? run_fd(fd, root, pattern, limit, signal, &collect) : walk(root, pattern, signal, &collect)
        return Result.text("No files found matching pattern") if found.count.zero?

        return found.result({}) unless more

        found.result({ resultLimitReached: limit },
                     before: ["#{limit} results limit reached. Use limit=#{limit * 2} for more, or refine pattern"])
      end

      # A pattern written in lower case matches either case.
      def ignore_case?(pattern) = pattern == pattern.downcase

      # Yields each path found, relative to +root+, until the block answers true.
      def run_fd(fd, root, pattern, limit, signal)
        arguments = [fd, "--color=never", "--hidden"]
        # fd reads .gitignore only inside a repository unless told otherwise.
        arguments << "--no-require-git" unless repository?(root)
        # One past the limit tells "exactly that many" from "more".
        arguments.push("--glob", "--max-results", (limit + 1).to_s)
        arguments.concat(fd_pattern(root, pattern))
        prefix = root.end_with?("/") ? root : "#{root}/"
        count = 0
        status, errors = Search.run(arguments, chdir: root, signal: signal) do |line|
          path = line.force_encoding(Encoding::UTF_8).scrub.strip
          next false if path.empty?

          count += 1
          yield path.delete_prefix(prefix)
        end
        return if status.nil? || status == 0 || count.positive?

        message = errors.to_s.strip
        raise message.empty? ? "fd exited with code #{status}" : message
      end

      # A glob with a "/" is matched against whole paths, so a relative one is
      # tied to the searched folder, whose own characters are escaped.
      def fd_pattern(root, pattern)
        return ["--", pattern, root] unless pattern.include?("/")
        return ["--full-path", "--", pattern, root] if pattern.start_with?("/")

        flags = ["--full-path"]
        flags << "--ignore-case" if ignore_case?(pattern)
        [*flags, "--", "#{Glob.escape(root.chomp("/"))}/#{pattern}", root]
      end

      def repository?(folder)
        return true if File.exist?(File.join(folder, ".git"))

        parent = File.dirname(folder)
        parent != folder && repository?(parent)
      end

      def walk(root, pattern, signal)
        glob = Glob.regexp(pattern, ignore_case: ignore_case?(pattern))
        whole = pattern.include?("/")
        absolute = pattern.start_with?("/")
        Tree.new(root, need_repository: false).each do |entry|
          raise "Operation aborted" if signal&.aborted?

          subject = if absolute then File.join(root, entry.relative)
                    elsif whole then entry.relative
                    else File.basename(entry.relative)
                    end
          next unless glob.match?(subject)

          break if yield(entry.stat.directory? ? "#{entry.relative}/" : entry.relative)
        end
      end
    end
  end
end
