# frozen_string_literal: true

# Adapted from Pi's write tool (packages/coding-agent/src/core/tools/write.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "fileutils"
require_relative "edit_diff"
require_relative "files"
require_relative "path"
require_relative "pipeline"

module TLRuby
  module Tools
    class Write
      DESCRIPTION = "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. " \
                    "Automatically creates parent directories."
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "path" => { "type" => "string", "description" => "Path to the file to write (relative or absolute)" },
          "content" => { "type" => "string", "description" => "Content to write to the file" }
        },
        "required" => %w[path content]
      }.freeze

      # The most of the old or the new content a diff is made of. Past it the
      # search costs too much, and nobody reads such a diff.
      DIFF_BYTES = 512 * 1024

      class Plugin
        def initialize(cwd: Dir.pwd)
          @cwd = cwd
        end

        def name = "write"

        def apply(context)
          context.tool(Write.new(cwd: @cwd))
        end
      end

      def initialize(cwd: Dir.pwd)
        @cwd = cwd
      end

      def name = "write"

      # @dynamic history=
      attr_writer :history

      def description = DESCRIPTION

      def parameters = PARAMETERS

      def changed_path(arguments) = Path.resolve(arguments["path"].to_s, @cwd)

      def execute(arguments, signal:, recheck: nil)
        path = arguments["path"].to_s
        content = arguments["content"].to_s
        Files.apart { put(path, Path.resolve(path, @cwd), content, signal, recheck) }
      end

      private

      def check(signal)
        raise "Operation aborted" if signal&.aborted?
      end

      # Writes +content+ and returns what the screen is to show of the change.
      def put(path, file, content, signal, recheck)
        check(signal)
        recheck&.call(file)
        make_folder(File.dirname(file))
        check(signal)
        history = @history
        guard = history.writing(file, FileHistory.current(file)) if history
        change = change_to(path, file, content)
        check(signal)
        published = Files.write(file, content, guard, recheck: recheck, signal: signal)
        check(signal)
        message = "Successfully wrote to #{path}"
        result = Result.text(message, details: { bytesWritten: content.bytesize, **change })
        result.work = result.touched = published&.path
        result.page = history.written(file, content, published, message) if history && published
        check(signal)
        result
      end

      # The diff of what +file+ holds and +content+, as edit gives it, or why
      # there is none: the one place that decides. The file is written all the
      # same.
      def change_to(path, file, content)
        after, why = comparable(content, "new")
        before, why = old_content(file) unless why
        return { noDiff: why } unless before && after

        EditDiff.describe(path, EditDiff.normalize_to_lf(before), EditDiff.normalize_to_lf(after))
      end

      # What stands in +file+ before it is written, "" where nothing does, as
      # [text, nil]; [nil, why] when no diff can be made of it.
      def old_content(file)
        File.open(file, File::RDONLY | File::NONBLOCK) do |io|
          next [nil, "the old content is not a regular file"] unless io.stat.file?

          comparable(io.read(DIFF_BYTES + 1).to_s, "old")
        end
      rescue Errno::ENOENT
        ["", nil]
      rescue SystemCallError => error
        [nil, "the old content could not be read (#{Files.code(error)})"]
      end

      def comparable(bytes, which)
        return [nil, "the #{which} content is larger than #{DIFF_BYTES / 1024}KB"] if bytes.bytesize > DIFF_BYTES

        text = bytes.dup.force_encoding(Encoding::UTF_8)
        return [nil, "the #{which} content is not text"] unless text.valid_encoding? && !text.include?("\0")

        [text, nil]
      end

      def make_folder(folder)
        FileUtils.mkdir_p(folder)
      rescue SystemCallError => error
        raise Files.failure(error, "mkdir", folder)
      end
    end
  end
end
