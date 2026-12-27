# frozen_string_literal: true

# The built-in commands, what they say and what they copy follow Pi
# (packages/coding-agent/src/core/slash-commands.ts, core/agent-session.ts and
# modes/interactive/interactive-mode.ts at 9d2e941), MIT License, Copyright (c)
# 2026 Earendil Inc. See NOTICE.

require_relative "../fuzzy"
require_relative "../session/store"
require_relative "../usage"
require_relative "commands"
require_relative "export_command"
require_relative "bug_command"
require_relative "goal_command"
require_relative "loop_command"
require_relative "pickers"

module TLRuby
  module TUI
    # tlruby's own commands. What needs the screen or the run is asked of the
    # host, which is App; see its interface in the signature.
    class BuiltinCommands
      # What /status and /usage are told of the program: +key_source+ names
      # where the API key was read from, never the key, +context_window+ is nil
      # when it is not known, +instructions+ lists the files that were read, and
      # +skills+ says what skills add to every prompt, nil without skills.
      About = Data.define(:provider, :model, :thinking, :key_source, :context_window, :folder, :instructions, :skills)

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
        add("model", "Choose the model to talk to", hint: "<provider/model>",
                                                    completions: ->(typed) { models(typed) }) { |term| model(term) }
        plain("tree", "Go to another branch of this conversation") { @host.open_branches }
        add("thinking", "Set how much the model thinks before it answers", hint: "<level>",
                                              completions: ->(typed) { levels(typed) }) { |word| thinking(word) }
        add("export", ExportCommand::DESCRIPTION, hint: "<path>") { |path| ExportCommand.run(path, @host) }
        plain("copy", "Copy the model's last answer to the clipboard") { copy }
        add("name", "Give this session a name, shown in the list of /resume") { |name| rename(name) }
        plain("usage", "Show tokens, cost and how full the context is") { show("Usage", usage_report) }
        plain("status", "Show version, model, session and context files") { show("Status", status_report) }
        plain("skills", "List the skills, switch them on or off, or delete them") { @host.open_skills }
        plain("hooks", "Show the hooks and where they come from") { @host.open_hooks }
        add("mcp", "Show MCP servers and their tools", hint: "reconnect <server>") { |args| @host.open_mcp(args) }
        add("theme", "Choose the colours of the screen", hint: "<theme>",
                                                         completions: ->(typed) { themes(typed) }) do |name|
          @host.open_theme(name)
        end
        plain("fork", "Start a new session from one of your earlier messages") { @host.open_forks }
        plain("rewind", "Go back to before an earlier message of yours") { @host.open_rewind }
        plain("new", "Start a new session") { @host.new_session }
        add("compact", "Summarize older messages to free room in the context") do |instructions|
          whole_host.compact(instructions.empty? ? nil : instructions)
        end
        add("resume", "Open an earlier session and go on with it", hint: "<session>",
                                                                  completions: ->(typed) { sessions(typed) }) do |named|
          named.empty? ? @host.open_sessions : @host.resume_session(named)
        end
        plain("tasks", "Inspect and stop commands and timers") { whole_host.open_tasks }
        add("bug", BugCommand::DESCRIPTION, hint: "[summary]", arguments: true) { |argument| BugCommand.run(argument, @host) }
        add("goal", GoalCommand::DESCRIPTION, hint: "<objective> | status | resume | stop", arguments: true) { |argument| GoalCommand.run(argument, @host) }
        add("loop", LoopCommand::DESCRIPTION, hint: "<5m|3x> <prompt> | status | stop", arguments: true) { |argument| LoopCommand.run(argument, @host) }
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
          Picker::Item.new(value: found.item, title: found.item,
                           description: Pickers::THINKING.fetch(found.item, ""))
        end
      end

      def themes(typed)
        Pickers.theme_items(nil).select { |item| item.value.start_with?(typed) }
      end

      def copy
        text = last_answer(@host.session.branch)
        return @host.notice("No agent messages to copy yet.", :error) unless text

        # The host says how it went, once the clipboard has answered.
        whole_host.copy(text)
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
        name = Picker.safe(argument).strip
        if name.empty?
          current = session_name
          return @host.notice("Session name: #{current}") if current

          return @host.notice("Usage: /name <name>", :error)
        end
        @host.session.rename(name)
        @host.session_named(name)
        @host.notice("Session name set: #{name}")
      end

      def session_name
        name = Picker.line(@host.session.name.to_s).strip
        name unless name.empty?
      end

      # In a window, so that it is no part of the conversation.
      def show(title, text) = (@host.open_popup(title, text) if text)

      # What /usage shows: the tokens and cost of every model in the session
      # file, and how much of its window the conversation takes. All of it is in
      # memory; nothing is asked of a model or a service.
      def usage_report
        about = @host.about or return
        used = Usage.by_model(@host.session.entries) { |provider, id, usage| @host.free_reply?(provider, id, usage) }
        total = used.delete(nil) #: Usage::Tally
        lines = ["Usage of this session"]
        if used.empty?
          lines << "No tokens used yet."
        else
          used.each { |name, tally| lines << "#{Picker.line(name.to_s)}: #{spent(tally)}" }
          lines << "Total: #{spent(total)}"
        end
        lines << context_line(about.context_window)
        waited = @host.limit_notice
        lines << waited if waited
        lines.join("\n")
      end

      def spent(tally)
        counts = { "input" => tally.input, "output" => tally.output, "cache read" => tally.cache_read,
                   "cache write" => tally.cache_write }
        "#{"about " if tally.estimated?}" \
          "#{counts.map { |kind, count| "#{kind} #{grouped(count)}" }.join(" · ")} · #{dollars(tally)}"
      end

      # An unknown price is said to be unknown, never counted as nothing.
      def dollars(tally)
        known = "$#{format("%.3f", tally.cost)}"
        return known unless tally.unpriced?

        tally.priced? ? "#{known} and an unknown cost" : "cost unknown"
      end

      def context_line(window)
        held = Usage.in_context(@host.session.branch)
        share = " (#{format("%.1f", held * 100.0 / window)}%)" if held && window
        "Context: #{held ? "#{grouped(held)} tokens" : "not counted before a reply"}#{share}, " \
          "#{window ? "window #{grouped(window)} tokens" : "window size unknown"}"
      end

      # What /status shows. Of the key it says only where it was read from.
      def status_report
        about = @host.about or return
        session = @host.session
        ["tlruby #{VERSION}", ("Profile: #{@host.profile}" if @host.profile), "Provider: #{about.provider}",
         "Model: #{about.model}", "Thinking: #{about.thinking || "off"}",
         "API key: #{about.key_source || "unknown"}", "Folder: #{about.folder}", @host.theme_report,
         "Session name: #{session_name || "none"}", "Session id: #{session.id}",
         "Session file: #{session.path || "not saved"}",
         about.instructions || "Context files: none", about.skills, @host.clash_report].compact.join("\n")
      end

      def grouped(number) = number.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end
  end
end
