# frozen_string_literal: true

# Adapted from Pi (packages/coding-agent/src/core/skills.ts, the skill entries of
# src/core/package-manager.ts and the skill command of src/core/agent-session.ts
# at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "command_names"
require_relative "on_demand"
require_relative "resource_files"
require_relative "skill_call"
require_relative "skill_settings"

module TLRuby
  # The skills of the user and of a trusted project, as Pi finds and offers them,
  # with those of Claude Code and those that come with tlruby.
  # A skill's body is read only when the skill is used.
  class Skills
    NAME_CHARS = 64
    DESCRIPTION_CHARS = 1024
    COMMAND = CommandNames::SKILL
    FILE = "SKILL.md"
    # The folder of the skills that come with tlruby. Nothing is written there.
    BUILTIN = File.expand_path("skills", __dir__).to_s

    # A SKILL.md that cannot be read when it is asked for.
    class Unreadable < StandardError
    end

    # A skill that was called by name and is off.
    class Off < StandardError
    end

    # Where a skill comes from, in the order /skills groups them.
    ORIGINS = %i[tlruby project agents claude listed builtin].freeze
    # Which of the user's and of the project's folders a way of walking is.
    FOLDERS = { top: :tlruby, below: :agents, none: :claude }.freeze

    class Skill
      # @dynamic name, description, path, origin, state
      attr_reader :name, :description, :path, :origin, :state

      # +hidden+ is what disable-model-invocation says.
      def initialize(name:, description:, path:, origin:, hidden:, state:)
        @name = name
        @description = description
        @path = path
        @origin = origin
        @hidden = hidden
        @state = state
      end

      def base_dir = File.dirname(@path)

      def hidden? = @hidden

      # Whether the model is told of it.
      def model_invocation? = @state == SkillSettings::ON || @state == SkillSettings::NAME_ONLY

      def with_state(state)
        Skill.new(name: @name, description: @description, path: @path, origin: @origin, hidden: @hidden, state: state)
      end
    end

    # What was found and is not offered, as /skills lists it.
    class LeftOut
      # @dynamic name, path, origin, reason
      attr_reader :name, :path, :origin, :reason

      def initialize(name:, path:, origin:, reason:)
        @name = name
        @path = path
        @origin = origin
        @reason = reason
      end
    end

    # One folder of skills, walked once: a folder with a SKILL.md is one skill,
    # and links are followed, each real folder a single time.
    class Walk
      def initialize(root, markdown, notes)
        @root = root
        # Where a lone markdown file is a skill: :top, :below or :none.
        @markdown = markdown
        @notes = notes
        @seen = {} #: Hash[String, bool]
        @found = [] #: Array[String]
      end

      # The files that may be skills.
      def files
        walk(@root, ResourceFiles::Ignore.new)
        @found
      end

      private

      def walk(folder, ignore)
        real = File.realpath(folder)
        return if @seen[real]

        @seen[real] = true
        names = ResourceFiles.names(folder, @notes)
        ignore = ignore.enter(folder, @notes)
        skill = File.join(folder, FILE)
        if names.include?(FILE) && File.file?(skill) && !ignore.ignored?(skill, false)
          @found << skill
          return
        end
        names.each { |name| visit(folder, name, ignore) }
      rescue Errno::ENOENT
        # No such folder, or removed while the walk was under way.
        nil
      rescue SystemCallError => error
        note(folder, "cannot be read (#{error.class})")
      end

      def visit(folder, name, ignore)
        return if name.start_with?(".") || name == "node_modules"

        path = File.join(folder, name)
        stat = stat(path)
        return unless stat
        return unless stat.directory? || (stat.file? && markdown?(folder, name))
        return note(path, "file name is not valid UTF-8") unless name.valid_encoding?
        return note(path, "path has control characters") unless ResourceFiles.printable?(path)

        if stat.directory?
          enter(folder, path, ignore)
        elsif !ignore.ignored?(path, false)
          @found << path
        end
      end

      def enter(folder, path, ignore)
        return if ignore.ignored?(path, true)
        return note(path, "is a link to a folder that holds it") if File.symlink?(path) && holds?(path, folder)

        walk(path, ignore)
      end

      # nil for a link to nothing, which is passed over as Pi does.
      def stat(path)
        File.stat(path)
      rescue Errno::ENOENT
        nil
      rescue Errno::ELOOP
        note(path, "is a link that leads back to itself")
        nil
      rescue SystemCallError => error
        note(path, "cannot be read (#{error.class})")
        nil
      end

      def holds?(link, folder)
        File.join(File.realpath(folder), "").start_with?(File.join(File.realpath(link), ""))
      end

      def markdown?(folder, name)
        @markdown != :none && name.b.end_with?(".md") && (folder == @root) == (@markdown == :top)
      end

      def note(path, reason)
        @notes << ResourceFiles::Note.new(path, reason)
        nil
      end
    end

    # @dynamic skills, skipped, left_out, warnings
    attr_reader :skills, :skipped, :left_out, :warnings

    # The first skill of a name is kept, so a trusted project's come before the
    # user's, and in each what the settings list comes first, as in Pi. An
    # untrusted project's folders are not looked into; another user's folder
    # above the project is reported either way. +agent_dir+ is tlruby's folder of
    # the user's, nil where there is none. +builtin+ is BUILTIN where the skills
    # that come with tlruby are offered too.
    def self.load(home:, cwd:, trusted:, agent_dir:, builtin: nil, settings: SkillSettings.new, user: Process.euid)
      found = new(settings)
      settings.notes.each { |note| found.leave(note, :listed) }
      claude = settings.claude_folder
      others = [] #: Array[ResourceFiles::Note]
      project = ResourceFiles.project_skill_folders(cwd, home, user: user, notes: others, claude: claude)
      others.each { |note| found.leave(note, note.path.include?("/.claude/") ? :claude : :agents) }
      if trusted
        settings.project_paths.each { |path| found.add_listed(path, filter: settings.project_filter) }
        project.each do |root, markdown|
          origin = markdown == :top ? :project : FOLDERS.fetch(markdown)
          found.add(root, markdown, origin, filter: settings.project_filter)
        end
      end
      settings.user_paths.each { |path| found.add_listed(path, filter: settings.user_filter) }
      ResourceFiles.user_skill_folders(home, agent_dir).each do |root, markdown|
        found.add(root, markdown, filter: settings.user_filter)
      end
      found.add(claude, :none, filter: settings.user_filter) if claude && settings.claude?
      # Last, so that a skill of the same name from anywhere above stands in its place.
      found.add(builtin, :none, :builtin) if builtin
      found
    end

    def initialize(settings = SkillSettings.new)
      @settings = settings
      @skills = [] #: Array[Skill]
      @skipped = [] #: Array[ResourceFiles::Note]
      @left_out = [] #: Array[LeftOut]
      @warnings = [] #: Array[ResourceFiles::Note]
      @by_name = {} #: Hash[String, Skill]
      @chars = {} #: Hash[Skill, Integer]
      @chars.compare_by_identity
      # The real paths of the files read, so that a link does not count twice.
      @files = {} #: Hash[String, bool]
      @origin = :listed
    end

    def add(root, markdown, origin = FOLDERS.fetch(markdown), filter: nil)
      notes = [] #: Array[ResourceFiles::Note]
      files = Walk.new(root, markdown, notes).files
      notes.each { |note| leave(note, origin) }
      @origin = origin
      files.each { |path| load_file(path, root, filter) }
    end

    # Takes down a note about what is not offered.
    def leave(note, origin, name: File.basename(note.path), path: note.path)
      @skipped << note
      @left_out << LeftOut.new(name: ResourceFiles.clean(name), path: path, origin: origin, reason: note.reason)
    end

    # The same skills under other settings, without reading a file again.
    def restate(settings)
      @settings = settings
      # A skill whose state stays is kept as it is, with what was counted of it.
      @skills.map! do |skill|
        state = settings.state(skill.name, hidden: skill.hidden?)
        state == skill.state ? skill : skill.with_state(state)
      end
      @skills.each { |skill| @by_name[skill.name] = skill }
    end

    # A folder is searched as tlruby's own is, and a file is taken as a skill.
    def add_listed(path, filter: nil)
      @origin = :listed
      return skip(path, "path has control characters") unless ResourceFiles.printable?(path)

      stat = File.stat(path)
      return add(path, :top, :listed, filter: filter) if stat.directory?
      return skip(path, "is not a markdown file") unless stat.file? && path.end_with?(".md")

      load_file(path, File.dirname(path), filter, listed: true)
    rescue Errno::ENOENT, Errno::ENOTDIR
      skip(path, "is listed in the #{SkillSettings::PATHS} setting but not found")
    rescue SystemCallError => error
      skip(path, "cannot be read (#{error.class})")
    end

    def find(name) = @by_name[name]

    # The length of #prompt as it stands there, counted without writing it: the
    # window over hundreds of skills asks on every change.
    def prompt_chars
      offered_count = 0
      total = 0
      @skills.each do |skill|
        next unless skill.model_invocation?

        offered_count += 1
        total += chars(skill)
      end
      offered_count.zero? ? 0 : framed_overhead + total
    end

    def listing
      # A skill that came with tlruby adds nothing until the user offers it to the model.
      counted = @skills.reject { |skill| skill.origin == :builtin && !skill.model_invocation? }
      return if counted.empty?

      offered = counted.count(&:model_invocation?)
      "Skills: #{counted.size} (#{offered} offered to the model, #{prompt_chars} characters in every prompt)"
    end

    # What the system prompt says of the skills, in Pi's words; empty when the
    # model may call none.
    def prompt
      offered = @skills.select(&:model_invocation?)
      offered.empty? ? "" : framed(*offered.flat_map { |skill| entry(skill) })
    end

    # "/skill:name arguments" as the skill's body and the arguments; any other
    # text as it is. With +taken+, which says whether a name is another
    # command's, "/name arguments" runs a skill too. Raises Off for a skill that
    # is off, and Unreadable when the body cannot be read.
    def expand(text, taken: nil)
      return text unless text.start_with?("/")

      spaced = text.start_with?(COMMAND) ? CommandNames.spaced(text, COMMAND, @by_name.keys, ends: [" "]) : nil
      length = spaced ? COMMAND.length + spaced.length : text.index(" ") || text.length
      skill = called(text[0, length].to_s, taken)
      return text unless skill
      raise Off, "skill #{skill.name} is off: switch it on in /skills" if skill.state == SkillSettings::OFF

      arguments = ResourceFiles.trim(text[length..].to_s)
      arguments.empty? ? block(skill) : "#{block(skill)}\n\n#{arguments}"
    end

    # What the "/" list offers: [command name, skill] for each skill that is not
    # off and whose name a command can have.
    def commands(taken:)
      @skills.filter_map do |skill|
        next if skill.state == SkillSettings::OFF || !skill.name.match?(CommandNames::NAME)

        [taken.call(skill.name) ? "skill:#{skill.name}" : skill.name, skill]
      end
    end

    # What to say of the skills "/name" does not run. A shipped one gives way
    # without a word.
    def shadowed(taken:)
      @skills.filter_map do |skill|
        next if skill.state == SkillSettings::OFF || skill.origin == :builtin

        CommandNames.note("skill", COMMAND, skill.name, skill.path, taken)
      end
    end

    # The characters +skill+ adds to every prompt. A skill does not change, so
    # each is counted once.
    def chars(skill) = skill.model_invocation? ? (@chars[skill] ||= entry(skill).join("\n").length + 1) : 0

    private

    # +entries+, the lines of the skills offered, with the words around them.
    def framed_overhead
      @framed_overhead ||= framed.strip.length
    end

    def framed(*entries)
      ["\n\nThe following skills provide specialized instructions for specific tasks.",
       "Use the read tool to load a skill's file when the task matches its description.",
       "Resolve relative paths against the skill's directory (parent of SKILL.md). Use absolute paths in tool calls.",
       "", "<available_skills>", *entries, "</available_skills>"].join("\n")
    end

    def called(command, taken)
      return find(command.delete_prefix(COMMAND)) if command.start_with?(COMMAND)
      return unless taken && command.start_with?("/")

      name = command.delete_prefix("/")
      return if CommandNames.long?(name) || taken.call(name)

      skill = find(name)
      # A shipped skill replaces no command.
      skill unless skill&.origin == :builtin && CommandNames::BUILTIN.include?(name)
    end

    # A lone markdown file that is no skill is passed over without a word, as Pi
    # does; a SKILL.md, and a file the settings list, always say why they were
    # left out.
    def load_file(path, root, filter, listed: false)
      # The walk checks the entries it passes; a SKILL.md at its very top is
      # under a folder it was given.
      return skip(path, "path has control characters") unless ResourceFiles.printable?(path)

      real = File.realpath(path)
      return if @files[real]

      @files[real] = true
      skill = build(path, front_matter(path), listed)
      return unless skill

      # An excluded candidate may still be eligible under another scope.
      if filter && !filter.accepts?(skill.name, path, root)
        @files.delete(real)
      else
        keep(skill)
      end
    rescue ResourceFiles::Unreadable => error
      skip(path, error.reason)
    rescue ResourceFiles::Invalid => error
      skip(path, error.reason) if listed || File.basename(path) == FILE
    rescue SystemCallError => error
      skip(path, "cannot be read (#{error.class})")
    end

    # Front matter that YAML refuses is read line by line, when that gives a
    # description; otherwise the refusal stands.
    def front_matter(path)
      ResourceFiles.front_matter(path)
    rescue ResourceFiles::NotYaml => error
      found = PlainFrontMatter.read(error.yaml)
      raise unless found.data["description"].is_a?(String)

      unless found.dropped.empty?
        warn_about(path, "front matter is not strict YAML; dropped: #{found.dropped.join(", ")}")
      end
      found.data
    end

    def build(path, data, listed)
      description = data["description"]
      description = ResourceFiles.clean_lines(description) if description.is_a?(String)
      unless description.is_a?(String) && !ResourceFiles.trim(description).empty?
        skip(path, "description is required") if listed || File.basename(path) == FILE
        return
      end

      name = name_of(data, path)
      hidden = data["disable-model-invocation"] == true
      Skill.new(name: name, description: description, path: path, origin: @origin, hidden: hidden,
                state: @settings.state(name, hidden: hidden))
    end

    def keep(skill)
      first = find(skill.name)
      return if first && skill.origin == :builtin
      return skip(skill.path, "name \"#{skill.name}\" collision: #{first.path} is used", name: skill.name) if first

      @skills << skill
      @by_name[skill.name] = skill
      length = skill.description.length
      if length > DESCRIPTION_CHARS
        warn_about(skill.path, "description exceeds #{DESCRIPTION_CHARS} characters (#{length})")
      end
      check_name(skill.name, skill.path)
    end

    def name_of(data, path)
      name = data["name"]
      name = ResourceFiles.clean(name) if name.is_a?(String)
      return name if name.is_a?(String) && !ResourceFiles.trim(name).empty?

      ResourceFiles.clean(File.basename(File.dirname(path)))
    end

    def check_name(name, path)
      warn_about(path, "name exceeds #{NAME_CHARS} characters (#{name.length})") if name.length > NAME_CHARS
      unless name.match?(/\A[a-z0-9-]+\z/)
        warn_about(path, "name contains invalid characters (must be lowercase a-z, 0-9, hyphens only)")
      end
      warn_about(path, "name must not start or end with a hyphen") if name.start_with?("-") || name.end_with?("-")
      warn_about(path, "name must not contain consecutive hyphens") if name.include?("--")
    end

    def block(skill)
      body = ResourceFiles.body(ResourceFiles.read(skill.path), skill.path)
      SkillCall.block(skill.name, skill.path, ResourceFiles.trim(body))
    rescue ResourceFiles::Invalid => error
      raise Unreadable, error.message
    end

    def entry(skill)
      description = [] #: Array[String]
      description << "    <description>#{escape(skill.description)}</description>" if skill.state == SkillSettings::ON
      ["  <skill>", "    <name>#{escape(skill.name)}</name>", *description,
       "    <location>#{escape(skill.path)}</location>", "  </skill>"]
    end

    def escape(text)
      text.gsub(/[&<>"']/, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;", "'" => "&apos;")
    end

    def skip(path, reason, name: nil)
      folder = File.basename(path) == FILE
      name ||= folder ? File.basename(File.dirname(path)) : File.basename(path, ".md")
      leave(ResourceFiles::Note.new(path, reason), @origin, name: name, path: path)
      nil
    end

    def warn_about(path, reason)
      @warnings << ResourceFiles::Note.new(path, reason)
      nil
    end
  end
end
