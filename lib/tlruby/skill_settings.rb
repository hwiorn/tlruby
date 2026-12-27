# frozen_string_literal: true

# Pi's "skills" setting, its paths and its patterns are adapted from Pi
# (packages/coding-agent/src/core/package-manager.ts and utils/paths.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "resource_files"

module TLRuby
  # What the settings say about where skills are: Pi's "skills", a list of files
  # and folders, and "claudeSkills", which turns on the user's folder of Claude
  # Code skills.
  class SkillSettings
    PATHS = "skills"
    CLAUDE = "claudeSkills"
    # Claude Code's key and values, from the most a skill is offered to the
    # least: the model is told its name and description, its name only, nothing,
    # and nothing with the skill not run at all.
    OVERRIDES = "skillOverrides"
    STATES = ["on", "name-only", "user-invocable-only", "off"].freeze
    ON, NAME_ONLY, USER_ONLY, OFF = STATES
    # What Pi takes for a pattern that filters, not for a path.
    PATTERN = /\A[!+-]|[*?]/

    # Rules match only metadata from a root already opened for this scope.
    # They are never paths to traverse, even when they contain ".." or "**".
    class Filter
      def initialize
        @rules = [] #: Array[[String, bool]]
        @default = true
      end

      def add(entry, notes)
        pattern = entry.sub(/\A[!+-]/, "")
        if pattern.empty?
          notes << ResourceFiles::Note.new(entry, "a skill selector needs a pattern")
          return
        end

        @default = false if entry == pattern
        # Only * and ? are wildcards. File.fnmatch treats **/ as recursive.
        pattern = pattern.gsub(/[\\\[]/) { |char| "\\#{char}" }
        pattern += "/*" if pattern.end_with?("/**")
        @rules << [pattern, !entry.start_with?("!", "-")]
      end

      def accepts?(name, path, root)
        return true if @rules.empty?

        relative = path.delete_prefix(File.join(root, "")).delete_suffix("/SKILL.md")
        @rules.reverse_each do |pattern, include_skill|
          target = pattern.include?("/") ? relative : name
          return include_skill if File.fnmatch?(pattern, target, File::FNM_PATHNAME)
        end
        @default
      end
    end

    # @dynamic user_filter, project_filter
    attr_reader :user_filter, :project_filter

    # @dynamic user_paths, project_paths, claude_folder, notes, overrides, project_overrides
    attr_reader :user_paths, :project_paths, :claude_folder, :notes, :overrides, :project_overrides

    # What is wrong with these keys of one settings file, or nil.
    def self.problem(settings)
      paths = settings[PATHS]
      return "#{PATHS} must be a list of paths" unless paths.nil? || (paths.is_a?(Array) && paths.all? { path?(_1) })
      return "#{CLAUDE} must be true or false" unless [nil, true, false].include?(settings[CLAUDE])

      "#{OVERRIDES} must be an object" unless settings[OVERRIDES].nil? || settings[OVERRIDES].is_a?(Hash)
    end

    def self.path?(value) = value.is_a?(String) && !value.strip.empty? && !value.include?("\0")
    private_class_method :path?

    # +mine+ and +theirs+ are the user's and the project's settings.json, already
    # checked with #problem. A relative path starts at the folder of the file
    # that lists it, and a project cannot turn on the user's Claude skills. The
    # paths of +theirs+ are only for a trusted project. +agent_dir+ is the folder
    # of the user's settings.json.
    def self.read(mine, theirs, home:, cwd:, env:, agent_dir:)
      notes = [] #: Array[ResourceFiles::Note]
      home = ResourceFiles.home(home)
      agent = ResourceFiles.home(agent_dir)
      project = File.join(cwd, ".tlruby")
      user_filter = Filter.new
      project_filter = Filter.new
      user_paths = listed(mine[PATHS], agent, home, user_filter, notes)
      project_paths = listed(theirs[PATHS], project, home, project_filter, notes)
      unless theirs[CLAUDE].nil?
        notes << ResourceFiles::Note.new(File.join(project, "settings.json"),
                                         "#{CLAUDE} cannot be set by a project; it is ignored")
      end
      claude = mine[CLAUDE] == true
      moved = ResourceFiles.utf8(env["CLAUDE_CONFIG_DIR"].to_s)
      folder = claudes(home, moved)
      if claude && !folder && !moved.empty?
        notes << ResourceFiles::Note.new(moved, "CLAUDE_CONFIG_DIR is not an absolute path: " \
                                                "Claude's skills are not read")
      end
      new(user_filter: user_filter, project_filter: project_filter,
          user_paths: user_paths, project_paths: project_paths, claude_folder: folder, claude: claude, notes: notes,
          overrides: states(mine, agent ? File.join(agent, "settings.json") : OVERRIDES, notes),
          project_overrides: states(theirs, File.join(project, "settings.json"), notes))
    end

    def self.states(settings, file, notes)
      (settings[OVERRIDES] || {}).select do |name, value|
        next true if STATES.include?(value)

        notes << ResourceFiles::Note.new(file, "#{OVERRIDES}.#{name} is not one of #{STATES.join(", ")}; " \
                                               "the skill counts as on")
        false
      end
    end
    private_class_method :states

    def self.listed(entries, base, home, filter, notes)
      (entries || []).filter_map do |entry|
        entry = entry.strip
        if entry.match?(PATTERN)
          filter.add(entry, notes)
          next
        end
        path = expand(entry, base, home)
        notes << ResourceFiles::Note.new(entry, "needs a home folder") unless path
        path
      end
    end
    private_class_method :listed

    # As Pi does, only "~" and "~/" stand for the home folder.
    def self.expand(entry, base, home)
      return home && File.absolute_path(File.join(home, entry[1..].to_s)) if entry == "~" || entry.start_with?("~/")
      return File.absolute_path(entry) if entry.start_with?("/")

      # File.absolute_path would take a leading "~name" for another user's home.
      File.absolute_path(File.join(base, entry)) if base
    end
    private_class_method :expand

    def self.claudes(home, moved)
      return home && File.join(home, ".claude", "skills") if moved.empty?

      File.join(moved, "skills") if moved.start_with?("/")
    end
    private_class_method :claudes

    def initialize(user_paths: [], project_paths: [], claude_folder: nil, claude: false, notes: [], overrides: {},
                   project_overrides: {}, user_filter: Filter.new, project_filter: Filter.new)
      @user_filter = user_filter
      @project_filter = project_filter
      @user_paths = user_paths
      @project_paths = project_paths
      @claude_folder = claude_folder
      @claude = claude
      @notes = notes
      @overrides = overrides
      @project_overrides = project_overrides
    end

    def claude? = @claude

    # The state of the skill +name+. The user's entry stands in place of what the
    # skill's front matter says (+hidden+: not for the model), as in Claude
    # Code; the project's can only restrict it further.
    def state(name, hidden: false)
      own = @overrides[name] || (hidden ? USER_ONLY : ON)
      [own, project_state(name)].max_by { |one| STATES.index(one).to_i }.to_s
    end

    def project_state(name) = @project_overrides[name] || ON
  end
end
