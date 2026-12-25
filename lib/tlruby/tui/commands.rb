# frozen_string_literal: true

# How a line is read as a command and how suggestions are ranked follow Pi
# (packages/coding-agent/src/modes/interactive/interactive-mode.ts,
# core/agent-session.ts and core/prompt-templates.ts, and
# packages/tui/src/autocomplete.ts at 9d2e941), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.

require_relative "../fuzzy"
require_relative "history"
require_relative "picker"

module TLRuby
  module TUI
    # The slash commands, from tlruby itself, skills, prompt templates and mods
    # alike. Whoever adds one gets a disposer that takes it back.
    class Commands
      # What a command's name is made of.
      NAME = /\A[^[:space:][:cntrl:]]+\z/
      # The sources whose commands may have no block: such a line is sent as
      # text, and expanded on the way.
      TEXT_SOURCES = %i[skill template].freeze #: Array[source]

      # One command.
      class Command
        # @dynamic name, description, argument_hint, source, completions, run, item
        attr_reader :name, :description, :argument_hint, :source, :completions, :run

        # The command as the list of suggestions shows it, made when it is added
        # so that no key has to make hundreds of them.
        attr_reader :item

        def initialize(name:, description:, argument_hint:, source:, arguments:, during_run:, completions:, run:)
          @name = name
          @description = description
          @argument_hint = argument_hint
          @source = source
          @arguments = arguments
          @during_run = during_run
          @completions = completions
          @run = run
          @item = Picker::Item.new(value: name, title: name, description: summary)
        end

        # Whether a line may give it an argument; one that does is otherwise
        # text to send.
        def arguments? = @arguments

        def during_run? = @during_run

        def summary = argument_hint.empty? ? description : "#{argument_hint} — #{description}"

        # What Pi also matches a skill by: its name without "skill:".
        def bare_name = name.delete_prefix("skill:")
      end

      # +notice+ is called with the text and the kind of what the user should be
      # told. +failed+ writes down a command's error and returns what goes after
      # its reason.
      def initialize(failed: ->(_error) { "" }, &notice)
        @notice = notice
        @failed = failed
        @commands = {} #: Hash[String, Command]
        # The search of the names, kept while the same commands are there.
        @finder = nil #: Fuzzy::Search[Command]?
      end

      # Adds a command and returns what takes it back. +source+ is :builtin,
      # :skill, :template or :mod. +completions+ answers what has been typed of
      # an argument with Picker items whose values are whole arguments. +run+ is
      # given the argument, "" for none. A skill or a template has no +run+: its
      # line is text.
      def add(name, description:, argument_hint: "", source: :mod, arguments: true, during_run: true,
              completions: nil, &run)
        unless name.match?(NAME)
          raise ArgumentError, "a command name has no space or control character: #{name.inspect}"
        end
        raise ArgumentError, "a command named #{name} is already registered" if @commands.key?(name)
        raise ArgumentError, "the command #{name} needs a block" unless run || TEXT_SOURCES.include?(source)

        command = Command.new(name: name, description: Picker.line(description),
                              argument_hint: Picker.line(argument_hint), source: source, arguments: arguments,
                              during_run: during_run, completions: completions, run: run)
        @commands[name] = command
        @finder = nil
        -> { remove(command) }
      end

      def taken?(name) = @commands.key?(name)

      def names = @commands.keys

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
        command = @commands[name.to_s]
        unless command
          name, argument = body.split(/[[:space:]]+/, 2)
          command = @commands[name.to_s]
          return unless command && command.source == :template
        end
        argument = History.trim(argument.to_s)
        [command, argument] if argument.empty? || command.arguments?
      end

      # The commands whose names match +typed+: the exact one first, then those
      # that start with it, then the rest, each by how well Fuzzy finds it.
      def suggest(typed)
        return @commands.values if typed.empty?

        wanted = typed.downcase
        found = (@finder ||= Fuzzy::Search.new(@commands.values) { |command| command.name }).filter(typed)
        found.each_with_index.sort_by { |one, at| [rank(one.item, wanted), at] }.map { |one, _| one.item }
      end

      # The completions of what has been typed of an argument of +name+.
      def arguments(name, typed)
        completions = @commands[name]&.completions
        completions ? completions.call(typed) : []
      rescue StandardError => error
        @notice.call("/#{name} could not complete: #{Picker.line(error.message)}#{@failed.call(error)}", :error)
        []
      end

      private

      def remove(command)
        return unless @commands[command.name].equal?(command)

        @commands.delete(command.name)
        @finder = nil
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
