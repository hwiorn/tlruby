# frozen_string_literal: true

# The built-in commands, what they say and what they copy follow Pi
# (packages/coding-agent/src/core/slash-commands.ts, core/agent-session.ts and
# modes/interactive/interactive-mode.ts at 9d2e941), MIT License, Copyright (c)
# 2026 Earendil Inc. See NOTICE.

require_relative "../fuzzy"
require_relative "../session/store"
require_relative "commands"
require_relative "pickers"

module TLRuby
  module TUI
    # tlruby's own commands. What needs the screen or the run is asked of the
    # host, which is App; see its interface in the signature.
    class BuiltinCommands
      # Adds them all, but for the names in +without+, and returns what takes
      # them back. What App cannot do yet is left out, not offered.
      def self.register(commands, host, without: []) = new(commands, host, without).register

      def initialize(commands, host, without)
        @commands = commands
        @host = host
        @without = without
        @taken_back = [] #: Array[^() -> void]
      end

      def register
        add("model", "Select model (opens selector UI)", hint: "<provider/model>",
                                                         completions: ->(typed) { models(typed) }) { |term| model(term) }
        plain("tree", "Navigate session tree (switch branches)") { @host.open_branches }
        add("thinking", "Set thinking level", hint: "<level>",
                                              completions: ->(typed) { levels(typed) }) { |word| thinking(word) }
        plain("copy", "Copy last agent message to clipboard") { copy }
        add("name", "Set session display name") { |name| rename(name) }
        plain("session", "Show session info and stats") { @host.notice(report) }
        plain("hotkeys", "Show all keyboard shortcuts") { @host.show_hotkeys }
        plain("fork", "Create a new fork from a previous user message") { @host.open_forks }
        plain("new", "Start a new session") { @host.new_session }
        add("compact", "Manually compact the session context") do |instructions|
          whole_host.compact(instructions.empty? ? nil : instructions)
        end
        add("resume", "Resume another session", hint: "<session>", completions: ->(typed) { sessions(typed) }) do |named|
          named.empty? ? @host.open_sessions : @host.resume_session(named)
        end
        plain("quit", "Quit tlruby") { @host.quit }
        taken = @taken_back
        -> { taken.each(&:call) }
      end

      private

      # The host of the commands that not every one has.
      def whole_host = @host #: _WholeHost

      def add(name, description, hint: "", arguments: true, completions: nil, &run)
        return if @without.include?(name)

        @taken_back << @commands.add(name, description: description, argument_hint: hint, source: :builtin,
                                           arguments: arguments, completions: completions, &run)
      end

      # A command that takes no argument.
      def plain(name, description, &run)
        add(name, description, arguments: false) { |_| run.call }
      end

      # A whole name changes the model; anything else opens the list on it.
      def model(term)
        found = named(@host.models, term.downcase)
        found ? @host.use_model(found) : @host.open_models(term)
      end

      def named(models, wanted)
        whole = models.find { |one| "#{one.provider}/#{one.id}".downcase == wanted }
        return whole if whole

        ids = models.select { |one| one.id.downcase == wanted }
        ids.first if ids.size == 1
      end

      def models(typed)
        Fuzzy::Search.new(@host.models) { |one| "#{one.id} #{one.provider}" }.filter(typed).map do |found|
          one = found.item
          Picker::Item.new(value: "#{one.provider}/#{one.id}", title: one.id, description: one.provider)
        end
      end

      def thinking(word)
        return @host.open_thinking if word.empty?

        levels = @host.thinking_levels
        level = levels.find { |one| one.casecmp?(word) }
        return @host.use_thinking(level) if level

        @host.notice("Unknown thinking level \"#{Picker.line(word)}\". Available levels: #{levels.join(", ")}.", :error)
      end

      # The sessions whose id or name fits what is typed. A whole id suggests
      # nothing, so that Enter sends the line.
      def sessions(typed)
        known = @host.sessions
        return Array.new if known.any? { |info| info.id == typed }

        Fuzzy::Search.new(known) { |info| "#{info.id} #{info.name || info.title}" }.filter(typed).map do |found|
          info = found.item
          Picker::Item.new(value: info.id, title: info.title, description: info.id)
        end
      end

      def levels(typed)
        Fuzzy::Search.new(@host.thinking_levels) { |level| level }.filter(typed).map do |found|
          Picker::Item.new(value: found.item, title: found.item)
        end
      end

      def copy
        text = last_answer(@host.session.branch)
        return @host.notice("No agent messages to copy yet.", :error) unless text

        whole_host.copy(text)
        @host.notice("Copied last agent message to clipboard")
      end

      # The text of the model's last message, past those that were stopped
      # before they said anything.
      def last_answer(branch)
        branch.reverse_each do |entry|
          message = entry["message"]
          next unless entry["type"] == "message" && message.is_a?(Hash) && message["role"] == "assistant"

          text = text_of(message["content"]).strip
          next if text.empty? && message["stopReason"] != "stop"

          return text.empty? ? nil : text
        end
        nil
      end

      def text_of(content) = blocks(content, "text").map { |block| block["text"] }.join

      # The blocks of +type+ in the content of a message.
      def blocks(content, type)
        content.is_a?(Array) ? content.select { |block| block.is_a?(Hash) && block["type"] == type } : []
      end

      def rename(argument)
        name = Picker.line(argument).strip
        if name.empty?
          current = session_name
          return @host.notice("Session name: #{current}") if current

          return @host.notice("Usage: /name <name>", :error)
        end
        @host.session.rename(name)
        @host.notice("Session name set: #{name}")
      end

      def session_name
        entry = @host.session.entries.reverse_each.find { |one| one["type"] == "session_info" }
        name = entry && Picker.line(entry["name"].to_s).strip
        name unless name.to_s.empty?
      end

      # What /session shows, counted over every entry of the session.
      def report
        session = @host.session
        messages = session.entries.filter_map { |entry| entry["message"] if entry["type"] == "message" }
        name = session_name
        info = ["Session Info", ""]
        info << "Name: #{name}" if name
        info.push("File: #{session.path || "In-memory"}", "ID: #{session.id}", "")
        (info + counted(messages) + tokens(messages)).join("\n")
      end

      def counted(messages)
        roles = messages.map { |message| message["role"] }.tally
        calls = messages.sum { |message| blocks(message["content"], "toolCall").size }
        ["Messages", "Total: #{messages.size}", "User: #{roles.fetch("user", 0)}",
         "Assistant: #{roles.fetch("assistant", 0)}",
         "Tools: #{calls} calls, #{roles.fetch("toolResult", 0)} results", ""]
      end

      def tokens(messages)
        used = messages.filter_map { |message| message["usage"] if message["usage"].is_a?(Hash) }
        input, output, read, written = %w[input output cacheRead cacheWrite].map do |kind|
          used.sum { |usage| usage[kind].to_i }
        end #: [Integer, Integer, Integer, Integer]
        sent = input + read + written
        lines = ["Tokens", "Input: #{grouped(sent)}"]
        if read.positive? || written.positive?
          share = sent.zero? ? 0.0 : read * 100.0 / sent
          lines << "  Cached: #{grouped(read)} (#{format("%.1f", share)}%)"
          lines << "  Uncached: #{grouped(input + written)} (#{grouped(written)} written to cache)"
        end
        lines.push("Output: #{grouped(output)}", "Total: #{grouped(sent + output)}")
        lines + cost(used)
      end

      def cost(used)
        total = used.sum { |usage| usage["cost"].is_a?(Hash) ? usage["cost"]["total"].to_f : 0.0 }
        total.positive? ? ["", "Cost", "Total: $#{format("%.3f", total)}"] : []
      end

      def grouped(number) = number.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end
  end
end
