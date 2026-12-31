# frozen_string_literal: true

# How a line is read as a command and how suggestions are ranked follow Pi
# (packages/coding-agent/src/modes/interactive/interactive-mode.ts,
# core/agent-session.ts and core/prompt-templates.ts, and
# packages/tui/src/autocomplete.ts at 9d2e941), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.

require_relative "../command_names"
require_relative "explanation"
require_relative "../fuzzy"
require_relative "history"
require_relative "picker"

module TLRuby
  module TUI
    # The slash commands, from tlruby itself, skills, prompt templates and mods
    # alike. Whoever adds one gets a disposer that takes it back.
    class Commands
      # What a command's name is made of.
      NAME = CommandNames::NAME
      # The sources whose commands may have no block: such a line is sent as
      # text, and expanded on the way.
      TEXT_SOURCES = %i[skill template].freeze #: Array[source]

      # One command.
      class Command
        # @dynamic name, description, argument_hint, source, completions, run, item, also
        attr_reader :name, :description, :argument_hint, :source, :completions, :run

        # The long name that calls it too, under which it is not listed.
        attr_reader :also

        # The command as the list of suggestions shows it, made when it is added
        # so that no key has to make hundreds of them.
        attr_reader :item

        def initialize(name:, description:, argument_hint:, source:, arguments:, during_run:, completions:, run:,
                       also:, from: nil, file: nil, kind: nil, replaces: nil)
          @name = name
          @from = from
          @file = file
          @kind = kind
          @also = also
          @description = description
          @argument_hint = argument_hint
          @source = source
          @arguments = arguments
          @during_run = during_run
          @completions = completions
          @run = run
          @item = Picker::Item.new(value: name, title: name, description: summary, about: about(replaces))
        end

        # Whether a line may give it an argument; one that does is otherwise
        # text to send.
        def arguments? = @arguments

        def during_run? = @during_run

        def summary
          listed = @from ? "(#{@from}) #{description}" : description
          argument_hint.empty? ? listed : "#{argument_hint} — #{listed}"
        end

        # What Pi also matches a skill by: its name without "skill:", and a
        # template's without "prompt:".
        def bare_name = name.sub(/\A(?:skill|prompt|tlruby):/, "")

        # Whether a template or a skill may take its name.
        def replaceable? = source == :builtin && CommandNames::REPLACEABLE.include?(name)

        # The same command under +name+, for one whose own name was taken.
        def renamed(name)
          Command.new(name: name, description: description, argument_hint: argument_hint, source: source,
                      arguments: @arguments, during_run: @during_run, completions: completions, run: run, also: nil,
                      from: @from, kind: @kind, file: @file)
        end

        private

        # What is told under the list: what it is, how to call it, what it
        # replaced and the file it is from.
        def about(replaces)
          call = ["/#{name}", argument_hint].reject(&:empty?).join(" ")
          place = [@kind || KINDS.fetch(source), "Usage: #{call}", replaces && "replaces #{replaces}", @file].compact.join(" · ")
          Explanation::About.new(text: description, place: place)
        end
      end

      KINDS = { builtin: "built-in", skill: "skill", template: "prompt template",
                mod: "from a mod" }.freeze #: Hash[source, String]

      # What a built-in command is always called by too.
      OWN = CommandNames::OWN.delete_prefix("/")

      # +notice+ is called with the text and the kind of what the user should be
      # told. +failed+ writes down a command's error and returns what goes after
      # its reason.
      def initialize(failed: ->(_error) { "" }, &notice)
        @notice = notice
        @failed = failed
        @commands = {} #: Hash[String, Command]
        @aliases = {} #: Hash[String, Command]
        # The search of the names, kept while the same commands are there.
        @finder = nil #: Fuzzy::Search[Command]?
        @qualified_finder = nil #: Fuzzy::Search[Command]?
      end

      # Adds a command and returns what takes it back. +source+ is :builtin,
      # :skill, :template or :mod. +completions+ answers what has been typed of
      # an argument with Picker items whose values are whole arguments. +run+ is
      # given the argument, "" for none. A skill or a template has no +run+: its
      # line is text. +also+ is the long name that calls one listed under its
      # short name. With +replaces+ it takes the name of a command that may be
      # replaced, which is then listed as "tlruby:name". +from+, +kind+ and
      # +file+ say where a skill or a template comes from.
      def add(name, description:, argument_hint: "", source: :mod, arguments: true, during_run: true,
              completions: nil, also: nil, replaces: false, from: nil, kind: nil, file: nil, &run)
        unless name.match?(NAME)
          raise ArgumentError, "a command name has no space or control character: #{name.inspect}"
        end
        raise ArgumentError, "a command named #{name} is already registered" unless open?(name, replaces: replaces)
        raise ArgumentError, "the command #{name} needs a block" unless run || TEXT_SOURCES.include?(source)

        held = @commands[name]
        command = Command.new(name: name, description: Picker.line(description),
                              argument_hint: Picker.line(argument_hint), source: source, arguments: arguments,
                              during_run: during_run, completions: completions, run: run, also: also, from: from,
                              kind: kind, file: file, replaces: (held && "/#{OWN}#{name}"))
        @commands["#{OWN}#{name}"] = held.renamed("#{OWN}#{name}") if held
        @commands[name] = command
        @aliases[also] = command.renamed(also) if source == :mod && also
        @finder = @qualified_finder = nil
        -> { remove(command, held) }
      end

      def taken?(name) = @commands.key?(name) || @aliases.key?(name)

      # Whether +name+ can be added: it is free, or +replaces+ is true and what
      # has it may be replaced.
      def open?(name, replaces: false)
        return false if @aliases.key?(name)

        held = @commands[name]
        !held || (replaces && held.replaceable?)
      end

      # Whether "/name" runs something, so that no template or skill is called
      # by it.
      def runs?(name) = !(@commands[name] || @aliases[name])&.run.nil?

      # Whether the built-in command +name+ has given its name to another.
      def replaced?(name) = @commands.key?("#{OWN}#{name}")

      def names = @commands.keys

      # The argument hint of command +name+, or nil when unknown or empty.
      def hint(name)
        text = lookup(name)&.argument_hint.to_s.strip
        text.empty? ? nil : text
      end

      # Runs the command that +line+ is, and returns false when it is none, so
      # that it is sent as text. A command that fails or may not run now says so.
      def dispatch(line, running: false)
        command, argument = parse(line)
        return false unless command && command.run

        if running && !command.during_run?
          @notice.call("/#{command.name} cannot be used while a run is going on", :error)
        else
          call(command, argument.to_s)
        end
        true
      end

      # [command, argument] of +line+, or nil when it is text. As in Pi, a
      # command ends at a space, a prompt template at any white space, and a
      # command that takes no argument is one only when it stands alone.
      def parse(line)
        line = History.trim(line)
        return unless line.start_with?("/")

        body = line.delete_prefix("/")
        # A pattern, since a plain " " would split at any white space.
        name, argument = body.split(/ /, 2)
        command = lookup(name.to_s)
        unless command
          name, argument = body.split(/[[:space:]]+/, 2)
          command = lookup(name.to_s)
          return unless command && command.source == :template
        end
        argument = History.trim(argument.to_s)
        [command, argument] if argument.empty? || command.arguments?
      end

      # The commands whose names match +typed+: the exact one first, then those
      # that start with it, then the rest, each by how well Fuzzy finds it. None
      # where the long name of one is typed in full, so that Enter sends it as it
      # is and takes no other name that holds it.
      def suggest(typed)
        return @commands.values if typed.empty?
        return [] if @commands.each_value.any? { |command| command.also == typed }
        return [] if !@commands.key?(typed) && own(typed)

        wanted = typed.downcase
        finder = if typed.include?(":") && !@aliases.empty?
                   @qualified_finder ||= Fuzzy::Search.new(@commands.values + @aliases.values) { |command| command.name }
                 else
                   @finder ||= Fuzzy::Search.new(@commands.values) { |command| command.name }
                 end
        found = finder.filter(typed)
        found.each_with_index.sort_by { |one, at| [rank(one.item, wanted), at] }.map { |one, _| one.item }
      end

      # The completions of what has been typed of an argument of +name+.
      def arguments(name, typed)
        completions = lookup(name)&.completions
        completions ? completions.call(typed) : []
      rescue StandardError => error
        @notice.call("/#{name} could not complete: #{Picker.line(error.message)}#{@failed.call(error)}", :error)
        []
      end

      private

      def lookup(name) = @commands[name] || @aliases[name] || own(name)

      # The built-in command that "tlruby:name" calls while it has its own name.
      def own(name)
        return unless name.start_with?(OWN)

        held = @commands[name.delete_prefix(OWN)]
        held if held&.source == :builtin
      end

      # Takes +command+ back, and gives +held+, which it replaced, its name
      # again.
      def remove(command, held)
        return unless @commands[command.name].equal?(command)

        key = command.also
        @aliases.delete(key) if key && command.source == :mod
        if held
          @commands.delete("#{OWN}#{command.name}")
          @commands[command.name] = held
        else
          @commands.delete(command.name)
        end
        @finder = @qualified_finder = nil
      end

      def rank(command, wanted)
        names = [command.name.downcase, command.bare_name.downcase]
        return 0 if names.include?(wanted)

        names.any? { |name| name.start_with?(wanted) } ? 1 : 2
      end

      def call(command, argument)
        command.run&.call(argument)
      rescue StandardError => error
        @notice.call("/#{command.name} failed: #{Picker.line(error.message)}#{@failed.call(error)}", :error)
      end
    end
  end
end
