# frozen_string_literal: true

# Adapted from Pi's session migrations
# (packages/coding-agent/src/core/session-manager.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "entry"

module TLRuby
  module Session
    # Brings the records of an older file, the header first, to version 3.
    module Migrate
      # Returns whether anything changed. The file is the caller's to write.
      def self.call(records)
        version = records.fetch(0).fetch("version", 1)
        return false unless version.is_a?(Numeric) && version < Entry::VERSION

        to_v2(records) if version < 2
        to_v3(records)
        true
      end

      # Version 1 was a plain list: each entry gets an id and the one before it
      # as its parent.
      def self.to_v2(records)
        used = {} #: Hash[String, bool]
        parent = nil #: String?
        records.drop(1).each do |record|
          id = Entry.new_id(used)
          used[id] = true
          record["id"] = id
          record["parentId"] = parent
          parent = id
          keep_by_id(records, record) if record["type"] == "compaction"
        end
      end

      def self.keep_by_id(records, compaction)
        index = compaction.delete("firstKeptEntryIndex")
        return unless index.is_a?(Integer) && index.positive?

        kept = records[index]
        compaction["firstKeptEntryId"] = kept["id"] if kept
      end

      # Version 3 renamed the role hookMessage to custom.
      def self.to_v3(records)
        records.fetch(0)["version"] = Entry::VERSION
        records.drop(1).each do |record|
          said = record["message"]
          said["role"] = "custom" if record["type"] == "message" && said.is_a?(Hash) && said["role"] == "hookMessage"
        end
      end

      private_class_method :to_v2, :to_v3, :keep_by_id
    end
  end
end
