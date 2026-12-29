# frozen_string_literal: true

# The options, their meanings and the error texts are adapted from Pi
# (packages/coding-agent/src/cli/args.ts and main.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../theme_name"

module TLRuby
  module CLI
    # The command line of tlruby, read as Pi reads it. An option that Pi has
    # and tlruby does not is an error that names it, never silently dropped.
    class Args
      THINKING_LEVELS = %w[off minimal low medium high xhigh max].freeze
      # Pi's subcommands, which it takes only as the first argument.
      COMMANDS = %w[install remove uninstall update list config auth].freeze
      # Options that take the next argument.
      VALUES = { "--provider" => :provider, "--model" => :model, "--api-key" => :api_key,
                 "--system-prompt" => :system_prompt, "--session" => :session, "--session-id" => :session_id,
                 "--fork" => :fork, "--session-dir" => :session_dir, "--profile" => :profile,
                 "--export" => :export }.freeze
      LISTS = { "--tools" => :tools, "-t" => :tools, "--exclude-tools" => :exclude_tools,
                "-xt" => :exclude_tools }.freeze
      FLAGS = { "--acp" => :acp, "--import-pi" => :import_pi, "--continue" => :continue, "-c" => :continue,
                "--help" => :help, "-h" => :help,
                "--version" => :version, "-v" => :version, "--no-session" => :no_session,
                "--no-context-files" => :no_context_files, "-nc" => :no_context_files, "--offline" => :offline,
                "--verbose" => :verbose, "--no-approve" => :no_approve, "-na" => :no_approve,
                "--no-tools" => :no_tools, "-nt" => :no_tools, "--no-builtin-tools" => :no_builtin_tools,
                "-nbt" => :no_builtin_tools, "--no-skills" => :no_skills, "-ns" => :no_skills,
                "--no-prompt-templates" => :no_prompt_templates, "-np" => :no_prompt_templates,
                "--no-mcp" => :no_mcp, "--no-mods" => :no_mods, "--no-banner" => :no_banner,
                "--no-auto-fold-tools" => :no_auto_fold_tools,
                "-a" => :bypass, "--approve" => :bypass, "--bypass" => :bypass,
                "--yes" => :bypass, "-y" => :bypass, "--no-ask" => :bypass,
                "--dangerously-skip-permissions" => :bypass }.freeze
      # They turn off what tlruby does not load anyway.
      IGNORED = %w[--no-extensions -ne --no-themes].freeze
      LATER_WITH_VALUE = %w[--models -e --extension --skill --prompt-template --theme].freeze
      LATER = %w[--list-models].freeze
      SESSION_ID = /\A[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?\z/

      HELP = <<~TEXT
        Usage: tlruby [options] [--] [@files...] [messages...]
               tlruby mcp [--profile <name>] add|remove|list|login|logout  (see tlruby mcp --help)

          -p, --print                     Answer and exit; also when input or output is not a terminal
          --mode <text|json>              Output as text (default) or as one JSON event per line
          -c, --continue                  Go on with the newest session of this folder
          -r, --resume [<session>]        Choose a session of this folder to go on with, or open the one
                                          named: a file path, a full or partial id, or its name. Unlike
                                          Pi's, this -r takes a value.
                                          The word after it is always the session, never a message
          --session <path|id>             Open a session by file path or by full or partial id
          --session-id <id>               Open this folder's session with the id, or create it
          --fork <path|id>                Copy a session into this folder and go on with the copy
          --session-dir <dir>             Keep and look for sessions in this folder
          --no-session                    Do not save the session
          --export <session> [path]       Write a saved session to an HTML file, or to a session file
                                          when the path ends in .jsonl, then exit; no key is needed
          --profile <name>                Use that profile's settings, keys and sessions (or TLRUBY_PROFILE)
          --import-pi                     Choose what to import from Pi's folder, then exit; not with -p,
                                          --mode, --acp, -c, -r, --session, --session-id, --fork,
                                          --name, messages or @files
          -n, --name <name>               Name the session
          --provider <name>               anthropic or openai (needs --model)
          --model <pattern>               Model id, "provider/id", with an optional ":<thinking>"
          --api-key <key>                 API key; others can see it in the process list, so prefer
                                          the environment or the profile's auth.json
          --thinking <level>              #{THINKING_LEVELS.join(", ")}
          --use-theme <name>              system, light or dark, for this run
          --no-mods                       Skip file plugins for this run
          --tui-mode regular              Keep conversation history in terminal scrollback
          --no-banner                     No banner on a new conversation; for a program that starts tlruby
          --no-auto-fold-tools            Do not auto-collapse or group completed tool calls
          --system-prompt <text>          Replace the system prompt with a text or a file
          --append-system-prompt <text>   Add a text or a file to the system prompt (repeatable)
          -nc, --no-context-files         Leave AGENTS.md, CLAUDE.md, GEMINI.md and such out
          -ns, --no-skills                Use no skills, those the settings list included
          -np, --no-prompt-templates      Use no prompt templates
          -t, --tools <names>             Offer only these tools (* matches), or +name and -name
          -xt, --exclude-tools <names>    Do not offer these tools (* matches)
          -nt, --no-tools                 Offer no tools
          -nbt, --no-builtin-tools        Offer no built-in tools
          --no-mcp                        Do not start or connect to MCP servers
          -na, --no-approve               Ignore the project's .tlruby/settings.json
          -a, --approve, --bypass, -y     Skip tool permission prompts (auto-approve calls)
          --offline                       Do nothing on the network besides asking the model
          --verbose                       Say which model, key source and instruction files are used
          -h, --help                      Show this help
          -v, --version                   Show the version
          --acp                           Serve an editor over the Agent Client Protocol on stdin
                                          and stdout; not with -p, --mode, -c, -r, --session,
                                          --session-id, --fork, --name, messages or @files
          @<file>                         Put a file into the first message
          --                              Take everything after it as messages and @files
      TEXT

      # @dynamic messages, file_args, errors, warnings, mcp_args
      attr_reader :messages, :file_args, :errors, :warnings, :mcp_args

      def self.parse(argv) = new(argv).read

      def initialize(argv)
        @argv = argv.dup
        @values = {}
        @lists = {}
        @flags = {}
        @messages = []
        @file_args = []
        @errors = []
        @warnings = []
      end

      def read
        if @argv.first == "mcp" || (@argv.first == "--profile" && @argv[2] == "mcp")
          read_mcp
        elsif COMMANDS.include?(@argv.first)
          @errors << "Unknown command: #{@argv.first}"
        else
          while (argument = @argv.shift)
            one(argument)
          end
          check
        end
        self
      end

      def mode = @values[:mode]
      def provider = @values[:provider]
      def model = @values[:model]
      def api_key = @values[:api_key]
      def system_prompt = @values[:system_prompt]
      def name = @values[:name]
      def session = @values[:session]
      def session_id = @values[:session_id]
      def fork = @values[:fork]
      def session_dir = @values[:session_dir]
      def profile = @values[:profile]
      def import_pi? = flag?(:import_pi)
      # The session to write to a file, or nil. The path is the first message.
      def export = @values[:export]
      def thinking = @values[:thinking]
      # The theme of this run alone, or nil.
      def use_theme = @values[:use_theme]
      def append_system_prompt = @lists.fetch(:append_system_prompt, [])
      def tools = @lists[:tools]
      def exclude_tools = @lists[:exclude_tools]
      def acp? = flag?(:acp)
      def print? = flag?(:print)
      def continue? = flag?(:continue)
      # The session --resume names, or nil for one to choose from the list.
      def resume = @values[:resume]
      def resume? = flag?(:resume)
      def help? = flag?(:help)
      def version? = flag?(:version)
      def no_session? = flag?(:no_session)
      def no_context_files? = flag?(:no_context_files)
      def no_skills? = flag?(:no_skills)
      def no_prompt_templates? = flag?(:no_prompt_templates)
      def offline? = flag?(:offline)
      def verbose? = flag?(:verbose)
      def no_approve? = flag?(:no_approve)
      def bypass? = flag?(:bypass)
      def no_mods? = flag?(:no_mods)
      def no_tools? = flag?(:no_tools)
      def no_mcp? = flag?(:no_mcp)
      def no_builtin_tools? = flag?(:no_builtin_tools)
      def regular? = flag?(:regular)
      def no_banner? = flag?(:no_banner)
      def no_auto_fold_tools? = flag?(:no_auto_fold_tools)

      private

      # Only the profile is shared with chat. After -- even @files and flags
      # belong to the program the user is registering.
      def read_mcp
        if @argv.first == "--profile"
          @argv.shift
          @values[:profile] = @argv.shift.to_s
        end
        @argv.shift
        arguments = [] #: Array[String]
        while (arg = @argv.shift)
          if arg == "--"
            arguments << arg
            arguments.concat(@argv)
            break
          elsif arg == "--profile"
            @errors << "Specify --profile only once." if profile
            option(arg)
          else
            arguments << arg
          end
        end
        @mcp_args = arguments
      end

      def flag?(name) = @flags.key?(name)

      def one(argument)
        if argument == "--"
          @argv.shift(@argv.size).each { |rest| text(rest) }
        elsif argument.start_with?("-")
          option(argument)
        else
          text(argument)
        end
      end

      def text(argument)
        argument.start_with?("@") ? @file_args << argument.delete_prefix("@") : @messages << argument
      end

      def option(argument)
        if (key = VALUES[argument])
          given = value(argument)
          @values[key] = given if given
        elsif (key = LISTS[argument]) then tools_option(argument, key)
        elsif (key = FLAGS[argument]) then @flags[key] = true
        elsif LATER_WITH_VALUE.include?(argument) || LATER.include?(argument) then later(argument)
        elsif !IGNORED.include?(argument) then named(argument)
        end
      end

      # The options that each need something of their own.
      def named(argument)
        case argument
        when "-p", "--print" then print_option
        when "-r", "--resume" then resume_option
        when /\A--resume=/ then resume_named(argument.delete_prefix("--resume="))
        when "--mode" then mode_option
        when "-n", "--name" then name_option(argument)
        when "--thinking" then thinking_option
        when "--use-theme" then theme_option
        when "--tui-mode"
          mode = value(argument) or return
          mode == "regular" ? @flags[:regular] = true : @errors << "--tui-mode expects regular"
        when "--append-system-prompt"
          given = value(argument)
          (@lists[:append_system_prompt] ||= []) << given if given
        else @errors << "Unknown option: #{argument.sub(/\A(--api-key=).*/m, "\\1...")}"
        end
      end

      # The next argument, taken as it is even when it starts with a dash.
      def value(option)
        given = @argv.shift
        @errors << "#{option} requires a value" unless given
        given
      end

      # Pi takes a prompt right after -p, also one that starts with frontmatter.
      def print_option
        @flags[:print] = true
        following = @argv.first
        return unless following && !following.start_with?("@")
        return if following.start_with?("-") && !following.start_with?("---")

        @messages << following
        @argv.shift
      end

      # The session is the word after -r, unless that is an option or an @file.
      def resume_option
        @flags[:resume] = true
        following = @argv.first
        return unless following && !following.start_with?("-", "@")

        resume_named(@argv.shift.to_s)
      end

      def resume_named(session)
        @flags[:resume] = true
        session.empty? ? @errors << "--resume= requires a session" : @values[:resume] = session
      end

      def mode_option
        following = @argv.first
        if !following || following.start_with?("-")
          @errors << "--mode requires text or json"
          return
        end
        @argv.shift
        case following
        when "text", "json" then @values[:mode] = following
        when "rpc" then @errors << "--mode rpc is not supported; use --acp to connect an editor or another client"
        else @errors << "Invalid mode \"#{following}\". Valid values: text, json"
        end
      end

      def name_option(option)
        given = value(option) or return
        name = given.gsub(/[\r\n]+/, " ").strip
        name.empty? ? @errors << "--name requires a non-empty value" : @values[:name] = name
      end

      def thinking_option
        level = value("--thinking") or return
        if THINKING_LEVELS.include?(level)
          @values[:thinking] = level
        else
          @warnings << "Invalid thinking level \"#{level}\". Valid values: #{THINKING_LEVELS.join(", ")}"
        end
      end

      def theme_option
        given = value("--use-theme") or return
        theme = ThemeName.read(given)
        if theme
          @values[:use_theme] = theme
        else
          @warnings << "Invalid theme \"#{given}\". Valid values: #{ThemeName::ALL.join(", ")}"
        end
      end

      def tools_option(option, list)
        given = value(option) or return
        names = given.split(",").map(&:strip).reject(&:empty?)
        changes = names.select { |name| name.start_with?("+", "-") }
        pattern = changes.find { |name| name.include?("*") }
        if list == :tools && !changes.empty? && changes.size < names.size
          @errors << "#{option}: tool names cannot be mixed with +name or -name entries"
        elsif list == :tools && pattern
          @errors << "#{option}: +name and -name entries take exact tool names, not patterns: #{pattern}"
        else
          @lists[list] = names
        end
      end

      # An option of Pi's that tlruby has no support for yet. Its value is taken
      # with it, so that it is not read as a message.
      def later(option)
        following = @argv.first
        @argv.shift if following && !following.start_with?("-", "@") &&
                       (LATER_WITH_VALUE.include?(option) || option == "--list-models")
        @errors << "#{option} is not supported by tlruby yet"
      end

      # The options that contradict each other, as Pi says it.
      def check
        check_together("--fork", [("--session" if session), ("--continue" if continue?),
                                  ("--no-session" if no_session?)]) if fork
        check_together("--session-id", [("--session" if session), ("--continue" if continue?)]) if session_id
        check_resume if resume?
        check_import if import_pi?
        check_export if export
        id = session_id
        if id && !SESSION_ID.match?(id)
          @errors << "Session id must be non-empty, contain only alphanumeric characters, '-', '_', and '.', " \
                     "and start and end with an alphanumeric character"
        end
        if provider && !model
          @errors << "--provider requires --model (for example: --provider #{provider} --model <pattern>)"
        end
        return if model || api_key.to_s.empty?

        @errors << "--api-key requires a model to be specified via --model or --provider/--model"
      end

      # A session that is named is no choice among others, and without a name
      # there is a list, which needs a screen.
      def check_resume
        check_together("--resume", [("--session" if session), ("--session-id" if session_id), ("--fork" if fork),
                                    ("--continue" if continue?), ("--no-session" if no_session?)])
        return if resume

        check_together("--resume without a session", [("--print" if print?), ("--mode json" if mode == "json")])
      end

      # --import-pi asks, takes and ends: nothing of a run or a session goes with
      # it.
      def check_import
        check_together("--import-pi", [("--print" if print?), ("--mode" if mode), ("--acp" if acp?),
                                       ("--continue" if continue?), ("--resume" if resume?), ("--session" if session),
                                       ("--session-id" if session_id), ("--fork" if fork), ("--name" if name),
                                       ("messages" unless messages.empty?), ("@files" unless file_args.empty?)])
      end

      # --export reads one session, writes one file and ends.
      def check_export
        check_together("--export", [("--print" if print?), ("--mode" if mode), ("--acp" if acp?),
                                    ("--import-pi" if import_pi?), ("--continue" if continue?),
                                    ("--resume" if resume?), ("--session" if session),
                                    ("--session-id" if session_id), ("--fork" if fork), ("--name" if name),
                                    ("--no-session" if no_session?), ("@files" unless file_args.empty?)])
        @errors << "--export requires a session" if export.to_s.empty?
        @errors << "--export takes one path at most" if messages.size > 1
      end

      def check_together(option, others)
        given = others.compact
        @errors << "#{option} cannot be combined with #{given.join(", ")}" unless given.empty?
      end
    end
  end
end
