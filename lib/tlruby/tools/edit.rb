# frozen_string_literal: true

# Adapted from Pi's edit tool (packages/coding-agent/src/core/tools/edit.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require_relative "edit_diff"
require_relative "files"
require_relative "path"
require_relative "pipeline"

module TLRuby
  module Tools
    class Edit
      DESCRIPTION = "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, " \
                    "non-overlapping region of the original file. If two changes affect the same block or nearby " \
                    "lines, merge them into one edit instead of emitting overlapping edits. Do not include large " \
                    "unchanged regions just to connect distant changes."
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "path" => { "type" => "string", "description" => "Path to the file to edit (relative or absolute)" },
          "edits" => {
            "type" => "array",
            "items" => {
              "type" => "object",
              "properties" => {
                "oldText" => {
                  "type" => "string",
                  "description" => "Exact text for one targeted replacement. It must be unique in the original " \
                                   "file and must not overlap with any other edits[].oldText in the same call."
                },
                "newText" => { "type" => "string", "description" => "Replacement text for this targeted edit." }
              },
              "required" => %w[oldText newText]
            },
            "description" => "One or more targeted replacements. Each edit is matched against the original file, " \
                             "not incrementally. Do not include overlapping or nested edits. If two changes touch " \
                             "the same block or nearby lines, merge them into one edit instead."
          }
        },
        "required" => %w[path edits]
      }.freeze
      BOM = "\uFEFF"

      class Plugin
        def initialize(cwd: Dir.pwd)
          @cwd = cwd
        end

        def name = "edit"

        def apply(context)
          context.tool(Edit.new(cwd: @cwd))
        end
      end

      def initialize(cwd: Dir.pwd)
        @cwd = cwd
      end

      def name = "edit"

      # @dynamic history=
      attr_writer :history

      def description = DESCRIPTION

      def parameters = PARAMETERS

      # The arguments as the schema wants them. Some models send +edits+ as JSON
      # text or as one edit, and sessions of older versions hold a single
      # +oldText+ and +newText+ beside the path.
      def prepare_arguments(arguments)
        prepared = arguments.dup
        edits = prepared["edits"]
        if edits.is_a?(String)
          parsed = parse(edits)
          prepared["edits"] = parsed if parsed.is_a?(Array)
          prepared["edits"] = [parsed] if single_edit?(parsed)
        elsif single_edit?(edits)
          prepared["edits"] = [edits]
        end
        return prepared unless single_edit?(prepared)

        list = prepared["edits"]
        kept = list.is_a?(Array) ? list : [] #: Array[LLM::json]
        single = prepared.slice("oldText", "newText")
        prepared.except("oldText", "newText").merge("edits" => [*kept, single])
      end

      def changed_path(arguments)
        Path.find(arguments["path"].to_s, @cwd).last
      rescue SystemCallError
        # The call itself reports what is wrong with the path.
        Path.resolve(arguments["path"].to_s, @cwd)
      end

      def execute(arguments, signal:, recheck: nil)
        edits = arguments["edits"]
        unless edits.is_a?(Array) && !edits.empty?
          raise "Edit tool input is invalid. edits must contain at least one replacement."
        end

        # The schema check has made each of them an object with two strings.
        replacements = edits #: Array[Hash[String, String]]
        Files.apart { change(arguments["path"].to_s, replacements, signal, recheck) }
      end

      private

      def parse(text)
        JSON.parse(text)
      rescue JSON::ParserError
        # Left as it is for the schema check to refuse.
        nil
      end

      def single_edit?(value) = value.is_a?(Hash) && value["oldText"].is_a?(String) && value["newText"].is_a?(String)

      def check(signal)
        raise "Operation aborted" if signal&.aborted?
      end

      def change(path, edits, signal, recheck)
        check(signal)
        shown, file = access(path)
        recheck&.call(file)
        history = @history
        revision = FileHistory.current(file) if history
        content = read(file, shown)
        raise FileHistory::REFUSED if revision && revision.digest != Digest::SHA256.hexdigest(content)
        stale = history && revision && history.stale?(file, revision)
        check(signal)
        # The model does not write an invisible byte order mark in oldText.
        bom = content.start_with?(BOM) ? BOM : ""
        content = content.delete_prefix(BOM)
        normalized = EditDiff.normalize_to_lf(content)
        if stale && edits.any? { |edit| !exact_once?(normalized, edit.fetch("oldText")) }
          raise FileHistory::REFUSED
        end
        changed, replacements = EditDiff.apply(normalized, edits, shown)
        # Told before writing, so that nothing can fail after the write.
        details = EditDiff.describe(shown, normalized, changed)
        check(signal)
        changed = EditDiff.apply_to_original(content, replacements) unless content == normalized
        written = bom + changed
        published = Files.write(file, written, history&.confirm(file, revision), recheck: recheck, signal: signal)
        check(signal)
        warning = stale ? " Warning: the file changed since it was read. Read it again before replacing it." : ""
        message = "Successfully replaced #{edits.size} block(s) in #{shown}.#{warning}"
        result = Result.text(message, details: details)
        result.work = result.touched = published&.path
        if published && history && revision && history.known?(file, revision)
          result.page = history.written(file, written, published, message)
        end
        check(signal)
        result
      end

      # A second occurrence can overlap the first, which String#scan skips.
      def exact_once?(content, old)
        wanted = EditDiff.normalize_to_lf(old)
        at = content.index(wanted)
        !at.nil? && content.index(wanted, at + 1).nil?
      end

      # The spelling of +path+ that names a file this process may change, and
      # that file.
      def access(path)
        shown = path
        shown, file = Path.find(path, @cwd)
        File.stat(file)
        raise Errno::EACCES unless File.readable?(file) && File.writable?(file)

        [shown, file]
      rescue SystemCallError => error
        raise "Could not edit file: #{shown}. Error code: #{Files.code(error)}."
      end

      # A deliberate difference from Pi, which reads with U+FFFD for what is not
      # UTF-8 and writes that back: every such character of the file is lost,
      # however far from the edit. tlruby refuses and leaves the file alone.
      def read(file, shown)
        content = File.binread(file).force_encoding(Encoding::UTF_8)
        return content if content.valid_encoding?

        raise "Could not edit file: #{shown}. It is not valid UTF-8, so writing it back would damage it. " \
              "Convert it to UTF-8 first, or change it with bash."
      rescue SystemCallError => error
        raise Files.failure(error, "read", file)
      end
    end
  end
end
