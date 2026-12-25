# frozen_string_literal: true

require_relative "../llm/limit"
require_relative "entry"

module TLRuby
  module Session
    # Where a session stopped for its provider, or for another error, kept as a
    # `custom` entry, which Pi never shows the model. It holds while nothing was
    # said after it: a new message or an answer leaves it behind.
    module Paused
      KIND = "tlruby.pause"
      DAMAGED = "a damaged record of a paused run was ignored"

      # Entries whose content the next request carries.
      CARRIED = %w[message custom_message compaction branch_summary].freeze

      # Records +pause+ on +store+. nil takes back a pause recorded before, as
      # when the user gave it up; a session with none is left alone.
      def self.keep(store, pause)
        branch = store.branch
        return if !pause && !recorded?(branch)

        data = pause ? record(pause, branch) : { "cleared" => true }
        store.append(Entry.custom(KIND, data))
      end

      def self.recorded?(branch)
        last = branch.reverse_each.find { |entry| entry["type"] == "custom" && entry["customType"] == KIND }
        !!last && last["data"] != { "cleared" => true }
      end

      def self.decline(store) = keep(store, nil)

      # The pause the session stands at, or nil. A record that cannot be read
      # is passed over, and +warnings+ is told.
      def self.find(store, now: Time.now, warnings: nil)
        branch = store.branch
        at = branch.rindex { |entry| entry["type"] == "custom" && entry["customType"] == KIND }
        return unless at

        data = branch.fetch(at)["data"]
        return if data == { "cleared" => true } || branch.drop(at + 1).any? { |entry| moved_on?(entry) }

        pause = read(data, branch, now)
        warnings&.puts(DAMAGED) unless pause
        pause
      end

      # The conversation to go on from the stopped request: the failed reply is
      # left out, and a call whose outcome nobody knows is answered as such and
      # not run again.
      def self.go_on(store)
        store.omit_failed_reply if ends_with_failure?(store.branch)
        store.resume
      end

      def self.record(pause, branch)
        from = branch.reverse_each.find { |entry| CARRIED.include?(entry["type"]) && !failed?(entry) }
        { "why" => pause.why, "at" => Entry.timestamp, "resetsAt" => pause.resets_at&.to_r&.ceil,
          "from" => from&.fetch("id"), "message" => pause.message }.compact
      end

      def self.read(data, branch, now)
        return unless data.is_a?(Hash)

        why = data["why"]
        message = data["message"]
        from = data["from"]
        return unless LLM::Pause::WHYS.include?(why) && message.is_a?(String)
        return unless branch.any? { |entry| entry["id"] == from }

        resets_at = LLM::Limit.time_at(data["resetsAt"], now)
        return if data.key?("resetsAt") && !resets_at

        LLM::Pause.new(why: why, message: message, resets_at: resets_at)
      end

      def self.said(entry)
        message = entry["message"]
        message if entry["type"] == "message" && message.is_a?(Hash)
      end

      def self.failed?(entry)
        message = said(entry)
        !!message && message["role"] == "assistant" && %w[error aborted].include?(message["stopReason"])
      end

      def self.moved_on?(entry)
        message = said(entry)
        !!message && %w[user assistant].include?(message["role"]) && !failed?(entry)
      end

      # Whether the last message is a failed reply that is still to be sent.
      def self.ends_with_failure?(branch)
        last = branch.reverse_each.find { |entry| said(entry) }
        return false unless last && failed?(last)

        branch.none? { |entry| entry["type"] == "context_edit" && entry["targetId"] == last["id"] }
      end

      private_class_method :recorded?, :record, :read, :said, :failed?, :moved_on?, :ends_with_failure?
    end
  end
end
