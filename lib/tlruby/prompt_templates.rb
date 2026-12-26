# frozen_string_literal: true

# Adapted from Pi (packages/coding-agent/src/core/prompt-templates.ts and the
# prompt entries of src/core/package-manager.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "command_names"
require_relative "resource_files"

module TLRuby
  # Markdown files sent as "/name arguments", found and filled in as Pi does it.
  class PromptTemplates
    DESCRIPTION_CHARS = 60
    COMMAND = %r{\A/([^[:space:]]+)(?:[[:space:]]+(.*))?\z}m
    PLACEHOLDER = /\$\{(\d+|ARGUMENTS|@):-([^}]*)\}|\$\{@:(\d+)(?::(\d+))?\}|\$(ARGUMENTS|@|\d+)/

    class Template
      # @dynamic name, description, argument_hint, path, origin
      attr_reader :name, :description, :argument_hint, :path
      # Whose folder it is in: :tlruby for the user's, or :project.
      attr_reader :origin

      def initialize(name:, description:, argument_hint:, path:, origin:)
        @name = name
        @description = description
        @argument_hint = argument_hint
        @path = path
        @origin = origin
      end

      # The text of the file as it is now, so that a change needs no restart.
      # Raises ResourceFiles::Invalid when it cannot be had.
      def content = ResourceFiles.parse(ResourceFiles.read(@path), @path).body
    end

    # The arguments of one command line: split at white space, with quotes that
    # open only at the start of an argument.
    class Arguments
      def initialize(text)
        @chars = text.chars
        @found = [] #: Array[String]
        @current = +""
        @started = false
        @quote = nil #: String?
        # Where the open quote is, to read it again if it never closes.
        @opened = 0
        @place = 0
      end

      def to_a
        while @place < @chars.size
          take(@chars.fetch(@place))
          reread if @quote && @place == @chars.size - 1
          @place += 1
        end
        finish
        @found
      end

      private

      def take(char)
        quote = @quote
        quote ? quoted(char, quote) : plain(char)
      end

      def quoted(char, quote)
        if char == "\\" && @chars[@place + 1] == quote
          @current << quote
          @place += 1
        elsif char == quote
          @quote = nil
        else
          @current << char
        end
      end

      def plain(char)
        if ['"', "'"].include?(char) && !@started
          @quote = char
          @opened = @place
          @started = true
        elsif char.match?(/[[:space:]]/)
          finish
        else
          @current << char
          @started = true
        end
      end

      # A quote that never closes is text, and what follows it is read as usual.
      def reread
        @quote = nil
        @current = +@chars.fetch(@opened)
        @place = @opened
      end

      def finish
        return unless @started

        @found << @current
        @current = +""
        @started = false
      end
    end

    # @dynamic templates, skipped
    attr_reader :templates, :skipped

    # The first template of a name is kept, so a trusted project's come before
    # the user's. An untrusted project's folder is not looked into.
    def self.load(cwd:, trusted:, agent_dir:)
      found = new
      found.add(ResourceFiles.project_prompt_folder(cwd), :project) if trusted
      user = ResourceFiles.user_folder(agent_dir, "prompts")
      found.add(user) if user
      found
    end

    def self.parse_args(text) = Arguments.new(text).to_a

    # Fills the places of +content+ in one pass: what an argument or a default
    # holds is never filled in again.
    def self.substitute(content, args)
      content.gsub(PLACEHOLDER) { fill(Regexp.last_match || raise("no match to fill"), args) }
    end

    def self.fill(found, args)
      target = found[1]
      if target
        value = target.match?(/\A\d/) ? argument(target, args).to_s : args.join(" ")
        return value.empty? ? found[2].to_s : value
      end

      from = found[3]
      if from
        rest = args.drop((from.to_i - 1).clamp(0, args.size))
        length = found[4]
        return (length ? rest.first(length.to_i.clamp(0, rest.size)) : rest).join(" ")
      end

      simple = found[5].to_s
      ["@", "ARGUMENTS"].include?(simple) ? args.join(" ") : argument(simple, args).to_s
    end
    private_class_method :fill

    # The argument a number names, counted from 1.
    def self.argument(digits, args)
      place = digits.to_i
      args[place - 1] if place.between?(1, args.size)
    end
    private_class_method :argument

    def initialize
      @templates = [] #: Array[Template]
      @skipped = [] #: Array[ResourceFiles::Note]
      @by_name = {} #: Hash[String, Template]
      # The real paths of the files read, so that a link does not count twice.
      @files = {} #: Hash[String, bool]
    end

    # The markdown files directly in +folder+.
    def add(folder, origin = :tlruby)
      @origin = origin
      names = ResourceFiles.names(folder, @skipped)
      ignore = ResourceFiles::Ignore.new.enter(folder, @skipped)
      names.each { |name| load_file(File.join(folder, name), name, ignore) }
    end

    def find(name) = @by_name[name]

    # The template +text+ calls and the words after its name, nil when it calls
    # none. "/prompt:name" always calls it; "/name" not where +taken+ says the
    # name is another command's.
    def called(text, taken: nil)
      return unless text.valid_encoding?

      text.start_with?(CommandNames::PROMPT) ? by_long_name(text) : by_short_name(text, taken)
    end

    # "/name arguments" or "/prompt:name arguments" as the template filled in;
    # any other text as it is.
    def expand(text, taken: nil)
      template, words = called(text, taken: taken)
      return text unless template

      PromptTemplates.substitute(template.content, PromptTemplates.parse_args(words.to_s))
    end

    # What to say of the templates "/name" does not run.
    def shadowed(taken:)
      @templates.filter_map do |template|
        CommandNames.note("prompt template", CommandNames::PROMPT, template.name, template.path, taken)
      end
    end

    private

    def by_long_name(text)
      name = CommandNames.spaced(text, CommandNames::PROMPT, @by_name.keys, ends: [" ", "\t", "\n"]) ||
             text.delete_prefix(CommandNames::PROMPT)[/\A[^[:space:]]*/].to_s
      template = find(name)
      template && [template, text[(CommandNames::PROMPT.length + name.length)..].to_s]
    end

    # "/skill:name" is a skill's whatever a template is called.
    def by_short_name(text, taken)
      found = COMMAND.match(text) or return
      name = found[1].to_s
      return if CommandNames.long?(name) || taken&.call(name)

      template = find(name)
      template && [template, found[2].to_s]
    end

    def load_file(path, name, ignore)
      return if name.start_with?(".") || !name.b.end_with?(".md")
      return skip(path, "file name is not valid UTF-8") unless name.valid_encoding?
      return if ignore.ignored?(path, false) || !File.stat(path).file?
      return skip(path, "path has control characters") unless ResourceFiles.printable?(path)

      keep(path, name.delete_suffix(".md"))
    rescue Errno::ENOENT
      # A link to nothing, passed over as Pi does.
      nil
    rescue SystemCallError => error
      skip(path, "cannot be read (#{error.class})")
    end

    def keep(path, name)
      real = File.realpath(path)
      return if @files[real]

      @files[real] = true
      template = build(path, name)
      first = find(name)
      return skip(path, "name \"/#{name}\" collision: #{first.path} is used") if first

      @templates << template
      @by_name[name] = template
      nil
    rescue ResourceFiles::Invalid => error
      skip(path, error.reason)
    end

    def build(path, name)
      document = ResourceFiles.parse(ResourceFiles.read(path), path)
      hint = document.data["argument-hint"]
      hint = ResourceFiles.clean(hint) if hint.is_a?(String)
      Template.new(name: name, description: description_of(document),
                   argument_hint: (hint if hint.is_a?(String) && !hint.empty?), path: path, origin: @origin)
    end

    # The front matter's description, or the start of the first line.
    def description_of(document)
      given = document.data["description"]
      given = ResourceFiles.clean(given) if given.is_a?(String)
      return given if given.is_a?(String) && !given.empty?

      first = document.body.each_line.find { |line| !ResourceFiles.trim(line).empty? }
      line = ResourceFiles.clean(first.to_s.chomp)
      line.length > DESCRIPTION_CHARS ? "#{line[0, DESCRIPTION_CHARS]}..." : line
    end

    def skip(path, reason)
      @skipped << ResourceFiles::Note.new(path, reason)
      nil
    end
  end
end
