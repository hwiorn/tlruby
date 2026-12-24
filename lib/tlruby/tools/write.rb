# frozen_string_literal: true

# Adapted from Pi's write tool (packages/coding-agent/src/core/tools/write.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "fileutils"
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

      def description = DESCRIPTION

      def parameters = PARAMETERS

      def changed_path(arguments) = Path.resolve(arguments["path"].to_s, @cwd)

      def execute(arguments, signal:)
        path = arguments["path"].to_s
        content = arguments["content"].to_s
        Files.apart { put(Path.resolve(path, @cwd), content, signal) }
        Result.text("Successfully wrote to #{path}", details: { bytesWritten: content.bytesize })
      end

      private

      def check(signal)
        raise "Operation aborted" if signal&.aborted?
      end

      def put(file, content, signal)
        check(signal)
        make_folder(File.dirname(file))
        check(signal)
        Files.write(file, content)
        check(signal)
      end

      def make_folder(folder)
        FileUtils.mkdir_p(folder)
      rescue SystemCallError => error
        raise Files.failure(error, "mkdir", folder)
      end
    end
  end
end
