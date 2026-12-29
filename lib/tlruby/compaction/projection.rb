# frozen_string_literal: true

require_relative "../session/entry"

module TLRuby
  module Compaction
    # An entry that is part of the context, and where it stands on the branch.
    class Item
      # @dynamic entry, at
      attr_reader :entry, :at

      # +edit+ is the latest edit of the entry. +spent+ entries tell nothing.
      def initialize(entry:, at:, edit: nil, spent: false)
        @entry = entry
        @at = at
        @edit = edit
        @spent = spent
      end

      # Made when first asked for: of a long conversation whose replies were
      # counted by the provider, only the last entries are ever read.
      def messages = @messages ||= @spent ? [] : Projection.messages(@entry, @edit)

      def compaction? = entry["type"] == "compaction"
    end

    # Session::Entry.context entry by entry: the same entries in the same order,
    # so that a cut names the entry its messages come from.
    module Projection
      def self.of(branch)
        edits = edits(branch)
        newest = branch.rindex { |entry| entry["type"] == "compaction" }
        selected(branch, newest).map do |at|
          entry = branch.fetch(at)
          # An older compaction among the kept entries is in the newest one.
          spent = entry["type"] == "compaction" && at != newest
          Item.new(entry: entry, at: at, edit: edits[entry["id"]], spent: spent)
        end
      end

      # The latest edit of each entry that has one, by its id.
      def self.edits(branch)
        found = {} #: Hash[String, Session::record]
        branch.each { |entry| found[entry["targetId"]] = entry if entry["type"] == "context_edit" }
        found
      end

      # Whether the entry would be told to the model if nothing omitted it.
      def self.visible?(entry) = entry["type"] != "context_edit" && !messages(entry, nil).empty?

      def self.selected(branch, newest)
        return (0...branch.size).to_a unless newest

        first = branch.fetch(newest)["firstKeptEntryId"]
        kept = (0...newest).drop_while { |at| branch.fetch(at)["id"] != first }
        kept = kept.reject do |at|
          entry = branch.fetch(at)
          entry.dig("message", "role") == "system" || Session::Entry.doom_loop?(entry)
        end
        [newest, *kept, *((newest + 1)...branch.size)]
      end

      def self.messages(entry, edit) = Session::Entry.context([entry, edit].compact).first

      private_class_method :selected
    end
  end
end
