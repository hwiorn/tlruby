# frozen_string_literal: true

# Front matter, ignore files and the folders of skills and prompt templates are
# adapted from Pi (packages/coding-agent/src/utils/frontmatter.ts and
# src/core/package-manager.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "date"
require "psych"
require_relative "tools/tree"

module TLRuby
  # What skills, prompt templates and project trust share: where a project keeps
  # them, how their files are read, and what may be shown of them. ~/.pi is in
  # none of these places.
  module ResourceFiles
    FRONT_MATTER_BYTES = 64 * 1024
    # Enough of a file to hold the largest front matter, with CRLF line ends.
    HEAD_BYTES = (2 * FRONT_MATTER_BYTES) + 16
    # Terminal escape sequences and control characters, as Modes::Print has them.
    CONTROL = /\e\[[0-?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|[[:cntrl:]&&[^\n\t]]/
    # What a path may not hold to be offered at all.
    UNSAFE = /[[:cntrl:]]/
    DELIMITER = "---"

    # A file whose content cannot be used. The message names the file.
    class Invalid < StandardError
      # @dynamic reason
      attr_reader :reason

      def initialize(path, reason)
        super("#{ResourceFiles.clean(path)}: #{reason}")
        @reason = reason
      end
    end

    # A file that cannot be read at all.
    class Unreadable < Invalid
    end

    # Front matter that is not YAML; +yaml+ is its text.
    class NotYaml < Invalid
      # @dynamic yaml
      attr_reader :yaml

      def initialize(path, reason, yaml)
        super(path, reason)
        @yaml = yaml
      end
    end

    # A path, and why it was left out or what is wrong with it.
    class Note
      # @dynamic path, reason
      attr_reader :path, :reason

      def initialize(path, reason)
        @path = ResourceFiles.clean(path)
        @reason = ResourceFiles.clean(reason)
      end
    end

    class Document
      # @dynamic data, body
      attr_reader :data, :body

      def initialize(data, body)
        @data = data
        @body = body
      end
    end

    # The .gitignore, .ignore and .fdignore of the folders walked through, those
    # of an inner folder deciding over those of an outer one.
    class Ignore
      FILES = %w[.gitignore .ignore .fdignore].freeze

      def initialize(layers = [])
        @layers = layers
      end

      # These rules and those of +folder+.
      def enter(folder, notes)
        found = FILES.flat_map { |name| rules(File.join(folder, name), notes) }
        found.empty? ? self : Ignore.new([*@layers, [folder, found]])
      end

      def ignored?(path, directory)
        @layers.reverse_each do |folder, rules|
          inside = path.delete_prefix(File.join(folder, ""))
          rule = rules.reverse_each.find { |candidate| candidate.match?(inside, directory) }
          return !rule.negated if rule
        end
        false
      end

      private

      def rules(file, notes)
        none = [] #: Array[Tools::Tree::Rule]
        return none unless File.file?(file)

        ResourceFiles.read(file).each_line.filter_map { |line| Tools::Tree::Rule.parse(line) }
      rescue Unreadable => error
        notes << Note.new(file, error.reason)
        []
      end
    end

    # The front matter and the body of a file's text, as Pi splits them. Raises
    # Invalid when the front matter cannot be used.
    def self.parse(content, path)
      yaml, body = cut(content, path)
      Document.new(load_yaml(yaml.to_s, path), body)
    end

    # What follows the front matter, whatever that says.
    def self.body(content, path) = cut(content, path).last

    # The front matter's text, or nil, and what follows it.
    def self.cut(content, path)
      text = normalize(content)
      yaml, rest = split(text)
      raise too_large(path) if yaml && yaml.bytesize > FRONT_MATTER_BYTES

      [yaml, rest ? trim(rest) : text]
    end
    private_class_method :cut

    def self.read(path) = utf8(binread(path)).scrub

    # The front matter alone, without reading the rest of the file.
    def self.front_matter(path)
      head = binread(path, HEAD_BYTES)
      text = normalize(utf8(head).scrub)
      raise too_large(path) if head.bytesize == HEAD_BYTES && text.start_with?(DELIMITER) && !split(text)

      parse(text, path).data
    end

    def self.clean_lines(text) = utf8(text).scrub("").gsub(CONTROL, "")

    def self.clean(text) = clean_lines(text).gsub(/[\n\t]+/, " ")

    def self.printable?(path) = path.valid_encoding? && !path.match?(UNSAFE)

    def self.trim(text) = text.sub(/\A[[:space:]]+/, "").sub(/(?<![[:space:]])[[:space:]]+\z/, "")

    # +text+ read as UTF-8, whatever the locale said it was.
    def self.utf8(text) = text.encoding == Encoding::UTF_8 ? text : text.dup.force_encoding(Encoding::UTF_8)

    # What is in +folder+, in order. A folder that is not there holds nothing.
    def self.names(folder, notes)
      Dir.children(folder, encoding: Encoding::UTF_8).sort
    rescue Errno::ENOENT
      []
    rescue SystemCallError => error
      notes << Note.new(folder, "cannot be read (#{error.class})")
      []
    end

    # +home+ when it can be used: a relative one would be a folder of whatever
    # project tlruby was started in.
    def self.home(home) = (utf8(home) if home&.start_with?("/"))

    def self.real(path)
      utf8(File.realpath(path))
    rescue SystemCallError
      utf8(File.expand_path(path))
    end

    def self.user_folder(home, *parts)
      base = home(home)
      File.join(base, *parts) if base
    end

    # Each folder of the user's skills, with where a lone markdown file is one:
    # at its top, or below it only.
    def self.user_skill_folders(home, agent_dir)
      own = user_folder(agent_dir, "skills")
      shared = user_folder(home, ".agents", "skills")
      found = [] #: Array[[String, Symbol]]
      found << [own, :top] if own
      found << [shared, :below] if shared
      found
    end

    # The same for the project: its .tlruby folder, then the .agents folders and
    # after them Claude Code's .claude folders, from +cwd+ up to the
    # repository's root; in the last only a SKILL.md is a skill. All go by the
    # real path of +cwd+, so that what is loaded is what the answer about that
    # folder covers. A folder above +cwd+ that is neither +user+'s nor root's is
    # left out and noted. The user's own folders, +claude+ among them, are never
    # a project's.
    def self.project_skill_folders(cwd, home, user: Process.euid, notes: [], claude: nil)
      folder = real(cwd)
      found = [[File.join(folder, ".tlruby", "skills"), :top]] #: Array[[String, Symbol]]
      agents = [user_folder(home, ".agents", "skills")].compact
      shared_folders(folder, ".agents", agents, user, notes).each { |path| found << [path, :below] }
      claudes = [user_folder(home, ".claude", "skills"), claude].compact
      shared_folders(folder, ".claude", claudes, user, notes).each { |path| found << [path, :none] }
      found
    end

    # Whether the folder at +path+, the folder holding it and any link that leads
    # to it are +user+'s or root's: nobody else can have put something there.
    def self.owned?(path, user)
      [File.lstat(File.dirname(path)), File.lstat(path), File.stat(path)]
        .all? { |stat| stat.uid == user || stat.uid.zero? }
    rescue SystemCallError
      false
    end

    def self.project_prompt_folder(cwd) = File.join(real(cwd), ".tlruby", "prompts")

    def self.normalize(content) = content.delete_prefix("\uFEFF").gsub(/\r\n?/, "\n")
    private_class_method :normalize

    # The YAML and what follows it, or nil when there is no front matter.
    def self.split(text)
      return unless text.start_with?(DELIMITER)

      stop = text.index("\n#{DELIMITER}", DELIMITER.length)
      [text[4...stop].to_s, text[(stop + 4)..].to_s] if stop
    end
    private_class_method :split

    def self.too_large(path) = Invalid.new(path, "front matter is larger than #{FRONT_MATTER_BYTES} bytes")
    private_class_method :too_large

    # No aliases, and no classes beyond plain values and dates. The errors do not
    # quote the file.
    def self.load_yaml(yaml, path)
      # The line end the split took off belongs to a block scalar at the end.
      found = Psych.safe_load("#{yaml}\n", permitted_classes: [Date, Time], aliases: false)
      found.is_a?(Hash) ? found : {}
    rescue Psych::SyntaxError => error
      raise NotYaml.new(path, "front matter is not valid YAML at line #{error.line} column #{error.column}: " \
                              "#{error.problem}", yaml)
    rescue Psych::BadAlias
      raise Invalid.new(path, "front matter uses aliases, which are not allowed")
    rescue Psych::DisallowedClass
      raise Invalid.new(path, "front matter has a value of a type that is not allowed")
    rescue ArgumentError, RangeError, SystemStackError => error
      raise Invalid.new(path, "front matter cannot be loaded (#{error.class})")
    end
    private_class_method :load_yaml

    # A read makes a buffer of all it is asked for, so no more than the file holds
    # is asked: malloc keeps much of what a large buffer for each skill took.
    def self.binread(path, length = nil)
      raise Unreadable.new(path, "cannot be read: not a regular file") unless File.stat(path).file?

      File.open(path, "rb") { |file| file.read(length && [length, file.size].min) } || "".b
    rescue SystemCallError, IOError => error
      raise Unreadable.new(path, "cannot be read (#{error.class})")
    end
    private_class_method :binread

    # The user's +own+ folders are the user's even when they are above +cwd+.
    # With no repository around +cwd+ the search goes up to the root, as Pi's
    # does, through places other users can write to.
    def self.shared_folders(cwd, name, own, user, notes)
      own = own.map { |mine| real(mine) }
      found = [] #: Array[String]
      folder = cwd
      loop do
        path = File.join(folder, name, "skills")
        unless own.include?(real(path))
          if folder != cwd && File.directory?(path) && !owned?(path, user)
            notes << Note.new(path, "is not used: another user owns it")
          else
            found << path
          end
        end
        break if File.exist?(File.join(folder, ".git")) || File.dirname(folder) == folder

        folder = File.dirname(folder)
      end
      found
    end
    private_class_method :shared_folders
  end
end
