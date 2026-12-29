# frozen_string_literal: true

module TLRuby
  # Who has a "/" name: a core built-in command, a prompt template, the user's
  # or a trusted project's skill, a plugin, another built-in, a shipped skill,
  # in that order. A template, a skill and a built-in command also have a long
  # name, which is always their own.
  module CommandNames
    # The commands of the screen. Their names are theirs without a screen too.
    BUILTIN = %w[model tree thinking export copy name usage status skills hooks mcp theme fork rewind new compact resume
                 quit todo tasks bug goal loop timer].freeze
    # Those of them that a template or a skill may replace. Every other one, and
    # a new one until it is named here, is core: nothing takes its name.
    REPLACEABLE = %w[tree thinking export copy name usage theme fork todo bug goal loop timer].freeze
    PROTECTED = %w[mcp tasks approve approval approvals].freeze
    CORE = ->(name) { PROTECTED.include?(name) || (BUILTIN.include?(name) && !REPLACEABLE.include?(name)) } #: ^(String) -> bool
    # What a short name is made of: a line ends it at a space.
    NAME = /\A[^[:space:][:cntrl:]]+\z/
    SKILL = "/skill:"
    PROMPT = "/prompt:"
    OWN = "/tlruby:"

    Entry = Data.define(:owner, :name, :description, :run)

    class Entry
      # @dynamic owner, name, description, run
      def qualified = "#{owner}:#{name}"
    end

    # The qualified name belongs to a single registration. Only the displayed
    # name can change with load order, resources or disposal.
    class Plugins
      RESERVED = (%w[skill prompt tlruby] + PROTECTED).freeze
      IDENTIFIER = /\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/

      # @dynamic revision
      attr_reader :revision

      def initialize
        @entries = {} #: Hash[String, Entry]
        @revision = 0
      end

      def add(owner, name, description, &run)
        unless IDENTIFIER.match?(owner) && !RESERVED.include?(owner.downcase)
          raise ArgumentError, "invalid or reserved plugin namespace"
        end
        raise ArgumentError, "invalid plugin command" unless IDENTIFIER.match?(name) && run
        raise ArgumentError, "invalid command description" unless description.is_a?(String)

        entry = Entry.new(owner.dup.freeze, name.dup.freeze, description.dup.freeze, run)
        key = entry.qualified
        raise ArgumentError, "duplicate command /#{key}" if @entries.key?(key)

        @entries[key] = entry
        @revision += 1
        lambda do
          if @entries[key].equal?(entry)
            @entries.delete(key)
            @revision += 1
          end
        end
      end

      def qualified(name) = @entries[name]

      def resolve(templates, skills)
        listed = {} #: Hash[String, Entry]
        @entries.each do |key, entry|
          name = entry.name
          skill = skills.find(name)
          user = skill && skill.origin != :builtin && skill.state != SkillSettings::OFF
          taken = CORE.call(name) || templates.find(name) || user || listed.key?(name)
          listed[taken ? key : name] = entry
        end
        listed
      end
    end

    # What is said of one clash of names, the file it is about, and whether that
    # file took the name of a built-in command.
    Clash = Data.define(:text, :path, :replaces)

    # Whether +name+ reads as a long name, which no short one may.
    def self.long?(name) = [SKILL, PROMPT, OWN].any? { |prefix| name.start_with?(prefix.delete_prefix("/")) }

    # What to say of the built-in command +name+ that the file at +path+
    # replaced.
    def self.replaced(name, path)
      Clash.new(text: "/#{name} is now #{path}; the built-in one is #{OWN}#{name}", path: path, replaces: true)
    end

    # The name among +names+ with a space in it that +text+ calls after
    # +prefix+, the longest first; +ends+ is what may follow it.
    def self.spaced(text, prefix, names, ends:)
      found = names.grep(/[[:space:]]/).select do |name|
        called = "#{prefix}#{name}"
        text == called || text.start_with?(*ends.map { |after| "#{called}#{after}" })
      end
      found.max_by(&:length)
    end

    # What to say of the +kind+ called +name+, from the file at +path+, that
    # "/name" does not run, nil where it does. +taken+ says whether another
    # command has the name.
    def self.note(kind, prefix, name, path, taken)
      why = if !name.match?(NAME) then "a name with a space has no /#{name}"
            elsif long?(name) || taken.call(name) then "/#{name} is another command"
            end
      why && Clash.new(text: "#{why}: run the #{kind} #{name} as #{prefix}#{name}", path: path, replaces: false)
    end
  end
end
