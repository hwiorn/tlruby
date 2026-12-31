# frozen_string_literal: true

# The sections, their order and texts are adapted from Pi
# (packages/coding-agent/src/core/system-prompt.ts and the tools' prompt
# snippets at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See
# NOTICE.

require_relative "instructions"
require_relative "system_prompt/working"
require_relative "tools/goal"
require_relative "tools/todo"

module TLRuby
  # Built once for a run, so that every request of the run starts with the same
  # bytes. A resumed session gets the files as they are now, as in Pi.
  module SystemPrompt
    class Prompt
      # @dynamic text, files, notices
      attr_reader :text, :files, :notices

      def initialize(text, files, notices)
        @text = text
        @files = files
        @notices = notices
      end
    end

    PREAMBLE = "You are a coding assistant running inside tlruby, a coding agent harness. " \
               "Help users inspect files, run commands, and modify code."
    SNIPPETS = {
      "read" => "Read file contents",
      "bash" => "Execute bash commands (ls, grep, find, etc.)",
      "edit" => "Make precise file edits with exact text replacement, including multiple disjoint edits in one call",
      "write" => "Create or overwrite files",
      "grep" => "Search file contents for patterns (respects .gitignore)",
      "find" => "Find files by glob pattern (respects .gitignore)",
      "ls" => "List directory contents",
      "timer" => "Set a one-shot timer with a delay in seconds and a task to resume",
      "todo" => Tools::Todo::SNIPPET,
      "goal" => Tools::Goal::SNIPPET
    }.freeze
    GUIDELINES = {
      "read" => ["Use read to examine files instead of cat or sed."],
      "edit" => ["Use edit for targeted changes. Batch changes to one file in a single call.",
                 "Each edits[].oldText must exactly and uniquely match the original file. Keep matches short and " \
                 "non-overlapping; merge nearby changes without including large unchanged regions."],
      "write" => ["Use write only for new files or complete rewrites."],
      "timer" => ["After setting a timer, finish the turn instead of polling for the deadline."],
      "todo" => Tools::Todo::GUIDELINES,
      "goal" => Tools::Goal::GUIDELINES
    }.freeze
    PROJECT_FILES = %w[SYSTEM.md APPEND_SYSTEM.md].freeze
    # The sections that hold what the user's own files and skills added.
    ADDED = %r{^<(addendum|project_context|skills)>\n.*?^</\1>$}m

    # +custom+ and +append+ stand for --system-prompt and
    # --append-system-prompt; without them the user's SYSTEM.md and
    # APPEND_SYSTEM.md are used. +skills+ is what Skills#prompt says.
    def self.build(cwd:, agent_dir:, tools:, model:, provider:, custom: nil, append: [], context_files: true,
                   settings: Instructions::Settings.new, skills: "")
      instructions = Instructions.new([], settings)
      PROJECT_FILES.each do |name|
        path = File.join(cwd, ".tlruby", name)
        next unless File.exist?(path)

        instructions.notices << "Warning: #{path} is not loaded: tlruby does not load a project's copy yet."
      end
      custom ||= user_file(instructions, agent_dir, "SYSTEM.md")
      append = [user_file(instructions, agent_dir, "APPEND_SYSTEM.md")].compact if append.empty?
      files = context_files ? instructions.found(cwd, agent_dir) : [] #: Array[[String, String, String]]
      context = instructions.section(files)
      parts = custom && !custom.empty? ? [custom] : introduction(tools, files: !context.nil?)
      addendum = append.join("\n\n")
      parts << section("addendum", addendum) unless addendum.empty?
      parts << section("project_context", context) if context
      # The model reads a skill's file with the read tool: without it, none is named.
      parts << section("skills", skills.strip) if !skills.empty? && tools.include?("read")
      parts << section("model", "You are powered by the model #{model} (provider: #{provider}).")
      parts << section("cwd", cwd)
      Prompt.new(parts.join("\n\n"), files.map(&:last), instructions.notices)
    end

    def self.introduction(tools, files:)
      list = tools.filter_map { |name| "- #{name}: #{SNIPPETS[name]}" if SNIPPETS.key?(name) }
      list = ["(none)"] if list.empty?
      offered = rules(tools)
      [PREAMBLE, section("tools", "#{list.join("\n")}\n\nAdditional tools may be available."),
       (section("rules", offered) unless offered.empty?),
       *Working.sections(tools, files: files).map { |name, text| section(name, text) }].compact
    end
    private_class_method :introduction

    # What the tools that are on ask of whoever uses them.
    def self.rules(tools)
      found = [] #: Array[String]
      if tools.include?("bash") && !tools.intersect?(%w[grep find ls])
        found << "Use bash for file operations like ls, rg, find"
      end
      found.concat(tools.flat_map { |name| GUIDELINES.fetch(name, []) })
      found.uniq.map { |rule| "- #{rule}" }.join("\n")
    end
    private_class_method :rules

    # What /status says of the prompt's size: all of it, and what the user's
    # files, the skills and APPEND_SYSTEM.md added to it.
    def self.size_line(text)
      added = text.to_enum(:scan, ADDED).sum { Regexp.last_match.to_s.length }
      "System prompt: #{text.length} characters, #{added} of them added by your files and skills"
    end

    def self.section(name, content) = "<#{name}>\n#{content}\n</#{name}>"
    private_class_method :section

    def self.user_file(instructions, agent_dir, name)
      return unless agent_dir

      path = File.join(agent_dir, name)
      instructions.read(path) if File.file?(path)
    end
    private_class_method :user_file
  end
end
