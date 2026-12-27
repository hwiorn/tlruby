# frozen_string_literal: true

require "digest"
require_relative "entry"

module TLRuby
  module Session
    # The early result is the only copy of an unchanged large block on disk.
    # Everywhere else a result is an ordinary, complete message. A reference
    # never supplies an arbitrary address: we find the one eligible ancestor
    # ourselves, then check that this is exactly its reference.
    class Journal
      LINK = "tlrubyResult"
      MIN_BYTES = 512
      UNAVAILABLE = "A saved tool result is unavailable: its journal reference is invalid. The call was not run again."

      # An id seen twice is unusable even if its second use follows the link.
      def self.index(entries)
        positions = {} #: Hash[String, Integer?]
        entries.each_with_index do |entry, index|
          id = entry["id"]
          positions[id] = positions.key?(id) ? nil : index
        end
        positions
      end

      def self.memory(entries, positions = index(entries))
        new do |id|
          at = positions[id]
          [at, entries.fetch(at)] if at
        end
      end

      # The store uses array indices; the paged details reader uses byte offsets.
      def initialize(&find)
        @find = find
      end

      def restore(entries, warnings)
        entries.each_with_index { |entry, i| entries[i] = expand(entry, i, warnings: warnings) }
      end

      def expand(entry, before, warnings: nil, images: true)
        said = result(entry) or return entry
        content = said["content"]
        return entry unless content.any? { |block| linked?(block, images) }

        target = source(entry["parentId"], before, said["toolCallId"], said["toolName"])
        damaged = false
        blocks = content.map.with_index do |block, index|
          next block unless linked?(block, images)

          original = target && target.last["content"][index]
          if target && original && block.eql?(reference(target, index))
            # Editing the displayed result must not alter its journal source.
            original.transform_values { |value| value.is_a?(String) ? value.dup : value }
          else
            damaged = true
            { "type" => "text", "text" => UNAVAILABLE }
          end
        end
        shown = said.merge("content" => blocks)
        if damaged
          shown["isError"] = true
          warnings&.puts "warning: #{UNAVAILABLE}"
        end
        entry.merge("message" => shown)
      end

      def pack(entry, before)
        said = result(entry) or return entry
        content = said["content"]
        return entry unless content.any? { |block| large?(block) }

        target = source(entry["parentId"], before, said["toolCallId"], said["toolName"]) or return entry
        blocks = content.map.with_index do |block, index|
          next block unless large?(block) && block.eql?(target.last["content"][index])

          link = reference(target, index)
          body = block["type"] == "image" ? block["data"] : block["text"]
          Entry.line(link).bytesize < body.bytesize ? link : block
        end
        entry.merge("message" => said.merge("content" => blocks))
      end

      def recovered(parent, before, call)
        target = source(parent, before, call.id, call.name)
        { "type" => "message", "message" => target.last } if target
      end

      private

      def result(entry)
        said = entry["message"]
        return unless entry["type"] == "message" && said.is_a?(Hash) && said["role"] == "toolResult"

        said if said["content"].is_a?(Array)
      end

      # Strictly decreasing positions exclude cycles and forward references.
      # Stop at the very first assistant: a provider can reuse ids every turn.
      def source(parent, before, id, name)
        return unless id.is_a?(String) && name.is_a?(String)

        saved = nil #: record?
        while parent.is_a?(String)
          position, entry = @find.call(parent)
          return unless position && entry && position < before && entry["id"] == parent

          case entry["type"]
          when "message"
            said = entry["message"]
            return unless said.is_a?(Hash)
            if said["role"] == "assistant"
              return unless saved && called?(said, id, name)

              return [parent, saved["id"], saved.dig("data", "message")]
            end
            return unless said["role"] == "toolResult" && said["toolCallId"] != id
          when "custom"
            if (early = early_result(entry, id))
              return if saved || early["role"] != "toolResult" || early["toolName"] != name

              blocks = early["content"]
              return unless blocks.is_a?(Array) && blocks.all? { |one| inline?(one) }

              saved = entry
            end
          when "compaction", "branch_summary" then return
          end
          before = position
          parent = entry["parentId"]
        end
        nil
      end

      def early_result(entry, id)
        data = entry["data"]
        return unless entry["customType"] == Entry::TOOL_RESULT && data.is_a?(Hash)

        early = data["message"]
        early if early.is_a?(Hash) && early["toolCallId"] == id
      end

      def called?(said, id, name)
        content = said["content"]
        return false unless content.is_a?(Array) && !%w[error aborted].include?(said["stopReason"])

        calls = content.select { |block| block.is_a?(Hash) && block["type"] == "toolCall" && block["id"] == id }
        calls.size == 1 && calls.first["name"] == name
      end

      def inline?(block)
        return false unless block.is_a?(Hash) && !block.key?(LINK)

        case block["type"]
        when "image" then block["data"].is_a?(String) && block["mimeType"].is_a?(String)
        when "text" then block["text"].is_a?(String)
        else false
        end
      end

      def large?(block)
        inline?(block) && (block["type"] == "image" ? block["data"] : block["text"]).bytesize >= MIN_BYTES
      end

      def linked?(block, images)
        block.is_a?(Hash) && block.key?(LINK) && (images || block["type"] != "image")
      end

      def reference(target, index)
        block = target.last["content"][index]
        { "type" => block["type"], LINK => { "version" => 1, "turnId" => target.first, "entryId" => target[1],
                                              "block" => index, "sha256" => Digest::SHA256.hexdigest(Entry.line(block)) } }
      end
    end
  end
end
