# frozen_string_literal: true

module TLRuby
  # Who has a "/" name: a core built-in command, a prompt template, the user's
  # or a trusted project's skill, any other built-in command, a shipped skill,
  # in that order. A template, a skill and a built-in command also have a long
  # name, which is always their own.
  module CommandNames
    # The commands of the screen. Their names are theirs without a screen too.
    BUILTIN = %w[model tree thinking export copy name usage status skills hooks theme fork rewind new compact resume
                 quit todo].freeze
    # Those of them that a template or a skill may replace. Every other one, and
    # a new one until it is named here, is core: nothing takes its name.
    REPLACEABLE = %w[tree thinking export copy name usage theme fork todo].freeze
    CORE = ->(name) { BUILTIN.include?(name) && !REPLACEABLE.include?(name) } #: ^(String) -> bool
    # What a short name is made of: a line ends it at a space.
    NAME = /\A[^[:space:][:cntrl:]]+\z/
    SKILL = "/skill:"
    PROMPT = "/prompt:"
    OWN = "/tlruby:"

    # Whether +name+ reads as a long name, which no short one may.
    def self.long?(name) = [SKILL, PROMPT, OWN].any? { |prefix| name.start_with?(prefix.delete_prefix("/")) }

    # What to say of the built-in command +name+ that the file at +path+
    # replaced.
    def self.replaced(name, path) = "/#{name} is now #{path}; the built-in one is #{OWN}#{name}"

    # The name among +names+ with a space in it that +text+ calls after
    # +prefix+, the longest first; +ends+ is what may follow it.
    def self.spaced(text, prefix, names, ends:)
      found = names.grep(/[[:space:]]/).select do |name|
        called = "#{prefix}#{name}"
        text == called || text.start_with?(*ends.map { |after| "#{called}#{after}" })
      end
      found.max_by(&:length)
    end

    # What to say of the +kind+ called +name+ that "/name" does not run, nil
    # where it does. +taken+ says whether another command has the name.
    def self.note(kind, prefix, name, taken)
      why = if !name.match?(NAME) then "a name with a space has no /#{name}"
            elsif long?(name) || taken.call(name) then "/#{name} is another command"
            end
      why && "#{why}: run the #{kind} #{name} as #{prefix}#{name}"
    end
  end
end
