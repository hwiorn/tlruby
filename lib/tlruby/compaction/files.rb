# frozen_string_literal: true

# Adapted from Pi's file operation lists (packages/coding-agent/src/core/
# compaction/utils.ts at 9d2e941), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.

require_relative "../llm/message"

module TLRuby
  module Compaction
    # The files the summarized part of a conversation read and changed.
    module Files
      # From the tool calls of +items+, those a tool made inside them, and the
      # lists of the +previous+ compaction. A file that changed is not listed
      # as read.
      def self.of(items, previous)
        details = previous && !previous["fromHook"] ? previous["details"] : nil
        read = carried(details, "readFiles")
        modified = carried(details, "modifiedFiles")
        items.flat_map { |item| calls(item) }.each do |name, arguments|
          path = arguments["path"]
          next unless path.is_a?(String) && !path.empty?

          case name
          when "read" then read << path
          when "write", "edit" then modified << path
          end
        end
        modified = modified.uniq.sort
        [(read.uniq - modified).sort, modified]
      end

      # The lists as they end a summary.
      def self.format(read, modified)
        sections = { "read-files" => read, "modified-files" => modified }.filter_map do |tag, files|
          "<#{tag}>\n#{files.join("\n")}\n</#{tag}>" unless files.empty?
        end
        sections.empty? ? "" : "\n\n#{sections.join("\n\n")}"
      end

      def self.carried(details, key)
        return [] unless details.is_a?(Hash)

        found = details[key]
        found.is_a?(Array) ? found.grep(String) : []
      end

      def self.calls(item)
        return [] if item.messages.empty?

        replies = item.messages.filter_map { |message| message if message.is_a?(LLM::AssistantMessage) }
        made = replies.flat_map(&:content).filter_map do |block|
          [block.name, block.arguments] if block.is_a?(LLM::ToolCall) #: [String, Hash[String, LLM::json]]?
        end
        made + nested(item.entry["message"])
      end

      # Pi's toolResult.nestedCalls, the calls a program in a tool made.
      def self.nested(said)
        return [] unless said.is_a?(Hash) && said["role"] == "toolResult"

        calls = said["nestedCalls"]
        return [] unless calls.is_a?(Hash)

        list = calls["calls"]
        return [] unless list.is_a?(Array)

        list.filter_map do |call|
          next unless call.is_a?(Hash) && call["name"].is_a?(String) && call["arguments"].is_a?(Hash)

          [call["name"], call["arguments"]]
        end
      end

      private_class_method :carried, :calls, :nested
    end
  end
end
