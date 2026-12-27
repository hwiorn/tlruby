# frozen_string_literal: true

require "tmpdir"
require_relative "../output_files"
require_relative "output_accumulator"

module TLRuby
  module Tools
    # Only a live capture can vouch for a path. Plugin and journal metadata cannot.
    module Spill
      LIMIT = 12 * 1024
      PAGE = LIMIT - 512

      module Source
        # @dynamic capture_output=
        attr_writer :capture_output

        def capturing(signal)
          return yield(nil) unless @capture_output

          output = Spill.capture
          finished = false
          begin
            result = yield(output)
            output.finish
            result.spool = output if output.path || output.error
            finished = true
            result
          ensure
            output.discard if !finished || signal&.aborted?
          end
        end
      end

      def self.capture
        OutputAccumulator.new(dir: Dir.tmpdir, prefix: "tlruby-spill", threshold: LIMIT)
      end

      def self.text(content)
        content.filter_map { |part| part.text if part.is_a?(LLM::Text) }.join
      end

      def self.attach(result, notes)
        return result if notes.empty?

        content = [*result.content, *notes.map { |note| LLM::Text.new(note) }]
        joined = Result.new(content, details: result.details, is_error: result.is_error)
        joined.spool = result.spool
        joined.status = result.status
        return joined if text(content).bytesize <= LIMIT

        result.spool&.append_notes("\n\n" + KeyMask::SHARED.conceal(notes.join("\n\n")))
        bound(joined, edges: true)
      end

      def self.bound(result, signal = nil, edges: false)
        original = text(result.content)
        clean = KeyMask::SHARED.conceal(original)
        output = result.spool
        return result if output && output.available? && output.path == result.details[:fullOutputPath] && clean.bytesize <= LIMIT

        details = result.details.reject { |key, _| %w[fullOutputPath fullOutputError].include?(key.to_s) }
        if output || clean.bytesize > LIMIT
          if signal&.aborted?
            output&.discard
            output = nil
          elsif !output
            output = capture
            output.append(clean.b)
            output.finish
          end
          details.delete(:truncation)
          clean = preview(clean, output, result.status, details, edges)
        end
        return result if original == clean && result.details == details

        parts = result.content.dup
        if original != clean
          at = parts.index { |part| part.is_a?(LLM::Text) } || 0
          parts.delete_if { |part| part.is_a?(LLM::Text) }
          parts.insert(at, LLM::Text.new(clean))
        end
        answer = Result.new(parts, details: details, is_error: result.is_error)
        answer.spool = output
        answer.status = result.status
        answer.touched = result.touched
        answer.work = result.work
        answer
      end

      def self.preview(clean, output, status, details, edges)
        if output && output.available? && (path = output.path)
          details[:fullOutputPath] = path
          notice = "Full output: #{path}\nUse read with byteOffset=0 to begin."
        else
          reason = output ? output.error || "file unavailable" : "operation aborted"
          details[:fullOutputError] = reason
          notice = "Could not save the full output: #{reason}"
        end
        suffix = "\n\n[12 KiB preview limit. #{notice}]"
        suffix += "\n\n#{status}" if status
        room = [LIMIT - suffix.bytesize, PAGE].min.to_i
        if edges && room > 20
          side = room / 2 - 5
          last = clean.byteslice(-side, side).to_s.scrub("")
          clean = clipped(clean, side) + "\n...\n" + last
        elsif (head = output&.head)
          clean = head.dup.force_encoding(Encoding::UTF_8).scrub
        end
        clipped(clean, room) + clipped(suffix, LIMIT)
      end

      def self.clipped(text, size)
        text.byteslice(0, size).to_s.scrub("")
      end

      def self.transformed(before, after, output)
        return after if before.content == after.content && before.details == after.details && text(after.content).bytesize <= LIMIT

        output&.discard
        replacement = Result.new(after.content, details: after.details, is_error: after.is_error)
        sent = bound(replacement)
        LLM::ToolResultMessage.new(tool_call_id: after.tool_call_id, tool_name: after.tool_name, content: sent.content,
                                   is_error: sent.is_error, details: sent.details, timestamp: after.timestamp)
      end
    end
  end
end
