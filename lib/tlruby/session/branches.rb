# frozen_string_literal: true

# The tree's lines, its indents, what each line says and forking follow Pi's
# tree selector and session manager (packages/coding-agent/src/modes/interactive
# /components/tree-selector.ts and core/session-manager.ts at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require_relative "store"

module TLRuby
  module Session
    # The branches of a session's entries: every entry names the one before it,
    # so that going back and saying something else makes a second branch.
    module Branches
      # One line of the tree. +lead+ draws the branches to the left of +text+,
      # and +on_path+ marks the way to the entry in use.
      class Row
        # @dynamic id, lead, text, on_path
        attr_reader :id, :lead, :text, :on_path

        def initialize(id, lead, text, on_path)
          @id = id
          @lead = lead
          @text = text
          @on_path = on_path
        end
      end

      # Where an entry stands while the tree is laid out.
      class Place
        # @dynamic entry, indent, branched, connected, last, gutters
        attr_reader :entry, :indent, :branched, :connected, :last, :gutters

        def initialize(entry, indent:, branched:, connected:, last:, gutters:)
          @entry = entry
          @indent = indent
          @branched = branched
          @connected = connected
          @last = last
          @gutters = gutters
        end
      end

      # Entries about settings and bookkeeping, which the tree leaves out.
      HIDDEN = %w[label context_edit custom model_change thinking_level_change session_info usage].freeze
      SHOWN_LIMIT = 200

      # The tree as Pi shows it at first: depth first, the branch in use before
      # the others. +home+ is written as ~ in the paths of tool calls.
      def self.rows(entries, leaf: entries.last&.fetch("id", nil), home: "")
        path = path_to(entries, leaf).to_h { |entry| [entry["id"], true] }
        calls = tool_calls(entries)
        labels = labels(entries)
        lay_out(visible_children(depth_first(entries, path), leaf)).map do |place, lead|
          id = place.entry["id"].to_s
          label = labels[id]
          Row.new(id, lead, "#{"[#{label}] " if label}#{text(place.entry, calls, home)}", path.key?(id))
        end
      end

      # The entries from the first to +id+, or none when there is no such one.
      def self.path_to(entries, id)
        by_id = entries.to_h { |entry| [entry["id"], entry] }
        path = [] #: Array[record]
        while (entry = by_id.delete(id))
          path.unshift(entry)
          id = entry["parentId"]
        end
        path
      end

      # [id, text] of every message of the user's, oldest first.
      def self.user_messages(entries)
        entries.filter_map do |entry|
          next unless entry["type"] == "message" && entry.dig("message", "role") == "user"

          text = content_text(entry.dig("message", "content"), "")
          [entry["id"].to_s, text] unless text.strip.empty?
        end
      end

      # A new session that holds what led up to the user's message +id+ of
      # +source+, and the text of that message for the input box. +source+ and
      # its file stay as they are. As any session, the new one is written when a
      # message is added to it.
      def self.fork(source, id, cwd:, warnings:, folder: nil)
        chosen = source.entries.find { |entry| entry["id"] == id }
        unless chosen && chosen["type"] == "message" && chosen.dig("message", "role") == "user"
          raise Error, "Invalid entry ID for forking: #{id}"
        end

        store = Store.new(cwd: cwd, warnings: warnings, folder: folder, parent: source.path,
                          entries: path_to(source.entries, chosen["parentId"]))
        [store, content_text(chosen.dig("message", "content"), "")]
      end

      # [leaf, text] for going to the entry +id+, as Pi does: from a message of
      # the user's to what came before it, with its text for the input box.
      def self.target(entries, id)
        entry = entries.find { |one| one["id"] == id }
        raise Error, "Entry #{id} not found" unless entry

        # untyped: the content of a message as a file holds it.
        said = nil #: untyped
        case entry["type"]
        when "message" then said = entry.dig("message", "content") if entry.dig("message", "role") == "user"
        when "custom_message" then said = entry["content"] unless Note.note?(entry["content"])
        end
        said ? [entry["parentId"], content_text(said, "")] : [id, nil]
      end

      def self.content_text(content, between)
        return content.to_s unless content.is_a?(Array)

        content.filter_map { |block| block["text"].to_s if block.is_a?(Hash) && block["type"] == "text" }.join(between)
      end

      # Every entry with what follows it before what comes next to it, the
      # branch in use first, which is the order Pi lists them in.
      def self.depth_first(entries, path)
        ids = {} #: Hash[String, record]
        entries.each { |entry| ids[entry["id"].to_s] ||= entry }
        under = ids.values.group_by { |entry| ids.key?(entry["parentId"]) ? entry["parentId"] : nil }
        stack = active_first(under.fetch(nil, []), path).reverse
        ordered = [] #: Array[record]
        while (entry = stack.pop)
          ordered << entry
          stack.concat(active_first(under.fetch(entry["id"], []), path).reverse)
        end
        ordered
      end

      # The entries shown under each shown one, and under nil those at the top:
      # an entry's parent is the nearest one above it that is shown.
      def self.visible_children(ordered, leaf)
        shown_above = {} #: Hash[String, String?]
        children = {} #: Hash[String?, Array[record]]
        ordered.each do |entry|
          id = entry["id"].to_s
          above = shown_above[entry["parentId"]]
          shown = shown?(entry, leaf)
          (children[above] ||= []) << entry if shown
          shown_above[id] = shown ? id : above
        end
        children
      end

      def self.shown?(entry, leaf)
        return false if HIDDEN.include?(entry["type"])
        return true unless entry["type"] == "message" && entry.dig("message", "role") == "assistant"
        return true if entry["id"] == leaf

        reason = entry.dig("message", "stopReason")
        !content_text(entry.dig("message", "content"), "").strip.empty? || (reason && !%w[stop toolUse].include?(reason))
      end

      # [place, lead] of every shown entry. Indents go as in Pi: a chain stays
      # where it is, a branch steps in, and what follows a branch steps in once.
      def self.lay_out(children)
        roots = children[nil].to_a
        several = roots.size > 1
        stack = stacked(roots, indent: several ? 1 : 0, branched: several, connected: false, gutters: [])
        laid = [] #: Array[[Place, String]]
        while (place = stack.pop)
          depth = several && place.indent.positive? ? place.indent - 1 : place.indent
          laid << [place, lead(place, depth)]
          under = children[place.entry["id"]].to_a
          branching = under.size > 1
          step = branching || (place.branched && place.indent.positive?) ? 1 : 0
          column = depth.positive? ? depth - 1 : 0
          gutter = [column, !place.last] #: gutter
          gutters = place.connected ? place.gutters + [gutter] : place.gutters
          stack.concat(stacked(under, indent: place.indent + step, branched: branching, connected: branching,
                                      gutters: gutters))
        end
        laid
      end

      # The places of +entries+, last first, to be taken from a stack.
      def self.stacked(entries, indent:, branched:, connected:, gutters:)
        places = entries.map.with_index do |entry, at|
          Place.new(entry, indent: indent, branched: branched, connected: connected, last: at == entries.size - 1,
                           gutters: gutters)
        end #: Array[Place]
        places.reverse
      end

      def self.active_first(entries, path) = entries.partition { |entry| path.key?(entry["id"]) }.flatten(1)

      # Three cells for each step in: a line that goes on, the connector or
      # nothing.
      def self.lead(place, depth)
        Array.new(depth) do |level|
          gutter = place.gutters.find { |at, _| at == level }
          if gutter
            gutter[1] ? "│  " : "   "
          elsif place.connected && level == depth - 1
            place.last ? "└─ " : "├─ "
          else
            "   "
          end
        end.join
      end

      # The names given to entries: the newest one of each, which may take it
      # away again.
      def self.labels(entries)
        labels = {} #: Hash[String, String]
        entries.each do |entry|
          next unless entry["type"] == "label"

          given = one_line(entry["label"].to_s)
          given.empty? ? labels.delete(entry["targetId"]) : labels[entry["targetId"].to_s] = given
        end
        labels
      end

      def self.tool_calls(entries)
        calls = {} #: Hash[String, [String, Hash[String, untyped]]] # untyped: a call's arguments
        entries.each do |entry|
          content = entry["type"] == "message" && entry.dig("message", "content")
          next unless content.is_a?(Array)

          content.each do |block|
            next unless block.is_a?(Hash) && block["type"] == "toolCall"

            arguments = block["arguments"]
            calls[block["id"].to_s] = [block["name"].to_s, arguments.is_a?(Hash) ? arguments : {}]
          end
        end
        calls
      end

      # What a line says of an entry.
      def self.text(entry, calls, home)
        case entry["type"]
        when "message" then message_text(entry["message"], calls, home)
        when "custom_message"
          return "[to-do notice]" if Todo::Notice.notice?(entry["content"])
          return "[note to the model]" if Note.note?(entry["content"])

          "[#{entry["customType"]}]: #{one_line(content_text(entry["content"], ""))}"
        when "compaction" then "[compaction: #{(entry["tokensBefore"].to_i / 1000.0).round}k tokens]"
        when "branch_summary" then "[branch summary]: #{one_line(entry["summary"].to_s)}"
        else "[#{entry["type"]}]"
        end
      end

      def self.message_text(message, calls, home)
        return "[message]" unless message.is_a?(Hash)

        case (role = message["role"])
        when "user" then "user: #{one_line(content_text(message["content"], ""))}"
        when "assistant" then "assistant: #{answer_text(message)}"
        when "toolResult" then call_text(calls[message["toolCallId"].to_s], message["toolName"], home)
        when "bashExecution" then "[bash]: #{one_line(message["command"].to_s)}"
        else "[#{role}]"
        end
      end

      def self.answer_text(message)
        text = one_line(content_text(message["content"], ""))
        return text unless text.empty?
        return "(aborted)" if message["stopReason"] == "aborted"

        error = message["errorMessage"].to_s
        error.empty? ? "(no content)" : one_line(error)[0, 80].to_s
      end

      def self.call_text(call, tool, home)
        return "[#{tool || "tool"}]" unless call

        name, arguments = call
        path = short_path(arguments["path"] || arguments["file_path"], home)
        case name
        when "read" then "[read: #{path}#{lines(arguments["offset"], arguments["limit"])}]"
        when "write", "edit" then "[#{name}: #{path}]"
        when "bash" then "[bash: #{cut(one_line(arguments["command"].to_s), 50)}]"
        when "grep" then "[grep: /#{arguments["pattern"]}/ in #{path.empty? ? "." : path}]"
        when "find" then "[find: #{arguments["pattern"]} in #{path.empty? ? "." : path}]"
        when "ls" then "[ls: #{path.empty? ? "." : path}]"
        else "[#{name}: #{cut(JSON.generate(arguments), 40)}]"
        end
      end

      def self.short_path(path, home)
        given = path.to_s
        home.empty? || !given.start_with?(home) ? given : "~#{given.delete_prefix(home)}"
      end

      # The lines a read asked for, as in ":10-19".
      def self.lines(offset, limit)
        return "" unless offset.is_a?(Integer) || limit.is_a?(Integer)

        first = offset.is_a?(Integer) ? offset : 1
        limit.is_a?(Integer) ? ":#{first}-#{first + limit - 1}" : ":#{first}"
      end

      def self.cut(text, most) = text.length > most ? "#{text[0, most]}..." : text

      def self.one_line(text) = text.scrub("")[0, SHOWN_LIMIT].to_s.tr("\n\t", "  ").strip

      private_class_method :depth_first, :visible_children, :shown?, :lay_out, :stacked, :active_first, :lead, :labels,
                           :tool_calls, :text, :message_text, :answer_text, :call_text, :short_path, :lines, :cut,
                           :one_line
    end
  end
end
