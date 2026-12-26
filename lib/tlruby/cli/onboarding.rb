# frozen_string_literal: true

require_relative "../folder_import"
require_relative "../profile"

module TLRuby
  module CLI
    # What is asked before a conversation: whether to make a profile that is not
    # there, and what to import into one.
    class Onboarding
      SESSION_QUESTION = "Import sessions too?"

      # The profile of a start, made first when it is asked for and not there.
      # What there is to say goes to +say+. Raises CLI::Refused.
      def self.profile(args, home:, env:, input:, screen:, say:)
        chosen = chosen_profile(args, home, env)
        chosen.notices.each { say.puts("Warning: #{_1}") }
        here(args, home, env, input, screen).prepare(chosen).each { say.puts(_1) }
        chosen
      rescue Profile::Refused, FolderImport::Refused => error
        raise Refused, error.message
      end

      # --import-pi: returns the exit status. Raises CLI::Refused.
      def self.command(args, home:, env:, input:, out:, screen:)
        lines, complete = here(args, home, env, input, screen).import(chosen_profile(args, home, env))
        lines.each { out.puts(_1) }
        complete ? 0 : 1
      rescue Profile::Refused, FolderImport::Refused => error
        raise Refused, error.message
      end

      def self.chosen_profile(args, home, env)
        Profile.select(home: home, env: env, option: args.profile, cwd: Dir.pwd)
      end

      def self.here(args, home, env, input, screen)
        new(home: home, cwd: Dir.pwd, env: env, asker: (screen_asker(home, env, input) if screen),
            verbose: args.verbose?)
      end

      def self.screen_asker(home, env, input)
        require_relative "../tui/asking"
        # untyped: at a terminal the input is an IO, which can be waited for.
        keys_from = input #: untyped
        lambda do |folder, &block|
          keys = TUI::Keybindings.load(home, env, folder: folder)
          TUI::Asking.open(TUI::Screen.new(env), keys_from, keys: keys, &block)
        end
      end

      # +asker+ opens the screen with the keys of a folder and yields an
      # object that asks; nil where there is no screen. With +verbose+ every
      # item of an import is told.
      def initialize(home:, cwd:, env:, asker:, verbose: false)
        @home = home
        @cwd = cwd
        @env = env
        @asker = asker
        @verbose = verbose
      end

      # What a start needs before the settings are read: the profile's folder,
      # and once, Pi's things. Returns what there is to say.
      def prepare(profile)
        return create(profile) unless profile.exist?

        first_run(profile)
      end

      # --import-pi: returns the lines to print and whether all that was chosen
      # came over.
      def import(profile)
        raise FolderImport::Refused, "--import-pi asks what to take, so it needs a terminal." unless @asker

        source = pi_folder or raise FolderImport::Refused, "There is no Pi folder to import from."
        return [create(profile, from: :pi), true] unless profile.exist?

        folder = profile.folder.to_s
        ask(folder) do |asking|
          report = take(asking, importer(source, folder, :pi))
          next [["Nothing was imported."], true] unless report

          [[*report.lines(all: @verbose), (FolderImport.answered(folder) if profile.default?)].compact,
           report.complete?]
        end
      end

      private

      def ask(folder, &)
        asker = @asker or raise FolderImport::Refused, "There is no screen to ask on."
        asker.call(folder, &)
      end

      def pi_folder = FolderImport.pi_folder(@home, @env, @cwd)

      def importer(source, target, kind)
        FolderImport.new(source: source, target: target, kind: kind, cwd: @cwd, home: @home, env: @env)
      end

      def first_run(profile)
        folder = profile.folder
        source = pi_folder
        return [] unless profile.default? && FolderImport.ask?(source: source, target: folder, screen: !@asker.nil?)

        ask(folder.to_s) do |asking|
          wanted = asking.yes?("Import from Pi's folder #{Profile.shown(source.to_s, @home)}?")
          report = take(asking, importer(source.to_s, folder.to_s, :pi)) if wanted
          lines = report ? report.lines(all: @verbose) : [] #: Array[String]
          [*lines, FolderImport.answered(folder.to_s)].compact
        end
      end

      def create(profile, from: nil)
        raise Profile::Refused, profile.missing(screen: false) unless @asker

        ask(profile.folder.to_s) do |asking|
          declined(profile) unless asking.yes?("#{profile.missing}\nCreate it?")

          kind = from || asking.choose("Start #{profile.name} with", starts) || declined(profile)
          report = nil #: FolderImport::Report?
          profile.create { |staging| report = fill(asking, profile, staging, kind) unless kind == :empty }
          report ? report.lines(all: @verbose) : []
        end
      end

      def starts
        found = [["nothing in it", :empty]] #: Array[[String, Symbol]]
        found << ["what the default profile has", :default] if File.directory?(default_folder)
        found << ["what Pi has", :pi] if pi_folder
        found
      end

      # The folder the default profile has, wherever the variable put it.
      def default_folder = Profile.select(home: @home, env: @env, option: Profile::DEFAULT, cwd: @cwd).folder.to_s

      def fill(asking, profile, staging, kind)
        source = kind == :pi ? pi_folder.to_s : default_folder
        report = take(asking, importer(source, staging, kind == :pi ? :pi : :profile)) || declined(profile)
        return report if report.complete?

        lines = ["Profile #{profile.name} was not made: not all of it could be copied.",
                 *report.lines(all: @verbose)]
        raise Profile::Refused, lines.join("\n")
      end

      def declined(profile) = raise(Profile::Refused, "Profile #{profile.name} was not made.")

      # Asks what of the offer to take and takes it, or nil when the person
      # left a list.
      def take(asking, importer)
        offer = importer.offer or return
        parts = [] #: Array[Symbol]
        unless offer.parts.empty?
          choices = offer.parts.map do |part|
            [part.key.to_s, part.key, part.chosen] #: [String, Symbol, bool]
          end
          heading = [*offer.lines, "space marks · enter imports · esc cancels"].join("\n")
          parts = asking.several(heading, choices) or return
        end
        sessions = nil #: Symbol?
        unless offer.all.count.zero?
          choices = [["none", :none], ["this folder (#{offer.here.count})", :here],
                     ["all (#{offer.all.count})", :all]] #: Array[[String, Symbol]]
          which = asking.choose(SESSION_QUESTION, choices) or return
          sessions = which unless which == :none
        end
        importer.import(parts, sessions: sessions)
      end
    end
  end
end
