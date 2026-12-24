# frozen_string_literal: true

# The sections, their order and texts, and the search for instruction files are
# adapted from Pi (packages/coding-agent/src/core/system-prompt.ts,
# resource-loader.ts and footer-data-provider.ts and the tools' prompt snippets
# at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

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

    class Instructions
      NAMES = ["AGENTS.override.md", "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD"].freeze
      # Only the start of a tag that would end a block is rewritten, so that the
      # rest of the text is as its author wrote it.
      CLOSING_TAG = %r{<(?=\s*/\s*project_(?:instructions|context)(?![\w-]))}i

      # @dynamic notices
      attr_reader :notices

      def initialize(notices)
        @notices = notices
      end

      # The user's file, then those of the folders from the root to +cwd+, each
      # file once, with their content.
      def found(cwd, agent_dir)
        hidden = shadowed(cwd)
        folders = [cwd]
        folders << File.dirname(folders.last.to_s) until folders.last == File.dirname(folders.last.to_s)
        files = folders.reverse.filter_map do |folder|
          file = in_folder(folder)
          file unless file && hidden && File.join(File.realpath(folder), File.basename(file.first)) == hidden
        end
        global = in_folder(agent_dir) if agent_dir
        files.unshift(global) if global
        files.uniq { |path, _| File.realpath(path) }
      end

      def section(files)
        return if files.empty?

        ["Project-specific instructions and guidelines:", *files.map { |path, content| block(path, content) }]
          .join("\n\n")
      end

      # The file's text, or nil with a notice when it cannot be read.
      def read(path)
        text = File.binread(path).force_encoding(Encoding::UTF_8).scrub
        text.delete_prefix("\uFEFF")
      rescue SystemCallError => error
        @notices << "Warning: Could not read #{path}: #{error.message}"
        nil
      end

      private

      def in_folder(folder)
        NAMES.each do |name|
          path = File.join(folder, name)
          next unless File.file?(path)

          content = read(path)
          return [path, content] if content
        end
        nil
      end

      # A linked worktree inside its own repository has its own copy of the file
      # at the repository's root, which is then left out.
      def shadowed(cwd)
        root, common = git_of(cwd)
        return unless root && common

        main = File.dirname(common)
        git = File.join(main, ".git")
        return unless root.start_with?(File.join(main, "")) && File.exist?(git) && File.realpath(git) == common

        file = in_folder(root)
        File.join(main, File.basename(file.first)) if file
      end

      # The work tree around +folder+ and the folder its repository keeps what
      # its work trees share.
      def git_of(folder)
        git = File.join(folder, ".git")
        unless File.exist?(git)
          parent = File.dirname(folder)
          return parent == folder ? nil : git_of(parent)
        end

        if File.file?(git)
          named = File.read(git).strip
          return unless named.start_with?("gitdir: ")

          git = File.expand_path(named.delete_prefix("gitdir: "), folder)
        end
        return unless File.exist?(File.join(git, "HEAD"))

        shared = File.join(git, "commondir")
        common = File.file?(shared) ? File.expand_path(File.read(shared).strip, git) : git
        [File.realpath(folder), File.realpath(common)]
      rescue SystemCallError
        nil
      end

      def block(path, content)
        name = path.gsub(/["<>\n]/, "\"" => "&quot;", "<" => "&lt;", ">" => "&gt;", "\n" => "&#10;")
        "<project_instructions path=\"#{name}\">\n#{content.gsub(CLOSING_TAG, "&lt;")}\n</project_instructions>"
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
      "ls" => "List directory contents"
    }.freeze
    GUIDELINES = {
      "read" => ["Use read to examine files instead of cat or sed."],
      "edit" => ["Use edit for targeted changes. Batch changes to one file in a single call.",
                 "Each edits[].oldText must exactly and uniquely match the original file. Keep matches short and " \
                 "non-overlapping; merge nearby changes without including large unchanged regions."],
      "write" => ["Use write only for new files or complete rewrites."]
    }.freeze
    PROJECT_FILES = %w[SYSTEM.md APPEND_SYSTEM.md].freeze

    # +custom+ and +append+ stand for --system-prompt and
    # --append-system-prompt; without them the user's SYSTEM.md and
    # APPEND_SYSTEM.md are used.
    def self.build(cwd:, agent_dir:, tools:, model:, provider:, custom: nil, append: [], context_files: true)
      instructions = Instructions.new([])
      PROJECT_FILES.each do |name|
        path = File.join(cwd, ".tlruby", name)
        next unless File.exist?(path)

        instructions.notices << "Warning: #{path} is not loaded: tlruby does not load a project's copy yet."
      end
      custom ||= user_file(instructions, agent_dir, "SYSTEM.md")
      append = [user_file(instructions, agent_dir, "APPEND_SYSTEM.md")].compact if append.empty?
      files = context_files ? instructions.found(cwd, agent_dir) : [] #: Array[[String, String]]
      context = instructions.section(files)
      parts = custom && !custom.empty? ? [custom] : introduction(tools)
      addendum = append.join("\n\n")
      parts << section("addendum", addendum) unless addendum.empty?
      parts << section("project_context", context) if context
      parts << section("model", "You are powered by the model #{model} (provider: #{provider}).")
      parts << section("cwd", cwd)
      Prompt.new(parts.join("\n\n"), files.map(&:first), instructions.notices)
    end

    def self.introduction(tools)
      list = tools.filter_map { |name| "- #{name}: #{SNIPPETS[name]}" if SNIPPETS.key?(name) }
      list = ["(none)"] if list.empty?
      [PREAMBLE, section("tools", "#{list.join("\n")}\n\nAdditional tools may be available."),
       section("rules", rules(tools))]
    end
    private_class_method :introduction

    def self.rules(tools)
      found = [] #: Array[String]
      if tools.include?("bash") && !tools.intersect?(%w[grep find ls])
        found << "Use bash for file operations like ls, rg, find"
      end
      found.concat(tools.flat_map { |name| GUIDELINES.fetch(name, []) })
      found.push("Be concise in your responses", "Show file paths clearly when working with files")
      found.uniq.map { |rule| "- #{rule}" }.join("\n")
    end
    private_class_method :rules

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
