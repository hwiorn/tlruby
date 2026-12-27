# frozen_string_literal: true

require_relative "../command_names"
require_relative "../project_trust"
require_relative "../prompt_templates"
require_relative "../skills"

module TLRuby
  module CLI
    # The skills and prompt templates of a run: what is read, as far as the
    # project is trusted, and what a typed line stands for.
    class Resources
      # @dynamic skills, templates, question, trusted
      attr_reader :skills, :templates
      # The folder the user is still to be asked about, nil when there is none.
      attr_reader :question
      attr_reader :trusted

      # +agent_dir+ is tlruby's folder of the user's, nil where there is none.
      def initialize(args, config:, home:, cwd:, env:, agent_dir:)
        @args = args
        @config = config
        @home = home
        @cwd = cwd
        @env = env
        @agent_dir = agent_dir
        @trusted = false
        @question = nil #: String?
        @skills = Skills.new
        @templates = PromptTemplates.new
        # Whether the user was asked about the project's files, or had said yes.
        @agreed = false
        @said = [] #: Array[String]
      end

      # Reads both and returns what is to be said. A project that was not decided
      # on is left to be asked about where there is a +screen+, and is not trusted
      # otherwise. --no-approve asks nothing and uses none of the project's.
      def open(screen:)
        return load(false) if @args.no_approve? || nothing_of_the_project?

        asker = ->(folder, _used) { @question = folder; nil } if screen # rubocop:disable Style/Semicolon
        answer = trust.resolve(@cwd, skills: @config.skill_settings, &asker)
        answer.notices + load(answer.trusted?) + (screen ? [] : unused(answer))
      end

      def skills_off? = @args.no_skills?

      # Whether the file at +path+ is a trusted project's and not the user's own.
      def project?(path)
        @trusted && project_places.any? { |place| path == place || path.start_with?("#{place}/") }
      end

      # Takes the user's answer about #question, which is kept, and reads again.
      def answer(yes)
        found = trust.resolve(@cwd, skills: @config.skill_settings) { yes }
        @question = nil
        found.notices + load(found.trusted?)
      end

      # What +line+ stands for: a filled-in template, a skill's text, or itself.
      # +taken+ says whether a short name is another command's. What is wrong is
      # yielded; nil is returned for a line that is not to be sent, one that
      # calls a skill that is off.
      def expand(line, taken: CommandNames::CORE)
        return @templates.expand(line, taken: taken) if @templates.called(line, taken: taken)

        @skills.expand(line, taken: taken)
      rescue Skills::Off => error
        yield error.message
        nil
      rescue Skills::Unreadable, ResourceFiles::Invalid => error
        yield error.message
        line
      end

      # Says whether "/name" is a core command's or a prompt template's, so
      # that no skill is called by it.
      def taken = ->(name) { CommandNames::CORE.call(name) || !@templates.find(name).nil? }

      # What /skills works on, nil without a folder of the user's to keep its
      # settings in. +taken+ says whether a name is that of another command.
      def manager(taken:)
        agent_dir = @agent_dir or return
        require_relative "../skill_manager"
        SkillManager.new(home: @home, cwd: @cwd, trusted: consent.first, env: @env, agent_dir: agent_dir,
                         project_settings: @config.project_skill_settings, taken: taken, builtin: Skills::BUILTIN)
      end

      # The skills as /skills left them.
      def adopt(skills) = @skills = skills

      # Reads the prompt templates again, as when /skills is opened, and returns
      # what was not said yet of them, or of why the project's skills and
      # templates are left out. What the user answered about the folder holds.
      def reread_templates
        yes, wrong = consent
        @trusted ||= yes
        unless @args.no_prompt_templates?
          @templates = PromptTemplates.load(cwd: @cwd, trusted: yes, agent_dir: @agent_dir)
          wrong += warnings(@templates.skipped)
        end
        new = wrong - @said
        @said = wrong
        new
      end

      def child_notes(path, shown)
        return if @args.no_context_files? || !consent.first

        notices = [] #: Array[String]
        loader = SystemPrompt::Instructions.new(notices, @config.context_files)
        notes = loader.descendants(@cwd, path, shown)
        [notes, *notices].compact.join("\n").then { |text| text unless text.empty? }
      rescue SystemCallError => error
        "Warning: #{ResourceFiles.clean(error.message)}"
      end

      private

      # Whether the project's skills and templates may be read again, and why
      # not where that is to be said. Trust that came with nothing to ask about
      # is no answer: what appears in the project later is not used.
      def consent
        return [false, []] if @args.no_approve?
        return [true, []] if @agreed

        decision = trust.decision(@cwd)
        brought = decision.nil? && trust.required?(@cwd, skills: @config.skill_settings, kinds: kinds_used)
        return [decision == true, []] unless brought

        folder = ResourceFiles.clean(ResourceFiles.real(@cwd))
        [false, ["Project skills and prompt templates in #{folder} are not used: this folder is not trusted. " \
                 "Start tlruby again to be asked."]]
      rescue ProjectTrust::Unreadable => error
        [false, ["Warning: #{error.message}. Project skills and prompt templates are not used."]]
      end

      # What a project may give that this run would use.
      def kinds_used
        ProjectTrust::KINDS.reject { |kind| kind == :skills ? @args.no_skills? : @args.no_prompt_templates? }
      end

      def warnings(notes) = notes.map { |note| "Warning: #{note.path}: #{note.reason}" }

      def trust = ProjectTrust.new(home: @home, agent_dir: @agent_dir)

      # Where a project's skills and prompt templates are read from.
      def project_places
        settings = @config.skill_settings
        skills = ResourceFiles.project_skill_folders(@cwd, @home, claude: settings.claude_folder).map(&:first)
        [*skills, ResourceFiles.project_prompt_folder(@cwd), *settings.project_paths]
      end

      # Without a screen a folder that was refused before is named too, as
      # nothing else would tell why its skills are missing.
      def unused(answer)
        return [] if answer.trusted? || !answer.notices.empty?
        return [] unless trust.required?(@cwd, skills: @config.skill_settings)

        ["Project skills and prompt templates in #{ResourceFiles.clean(ResourceFiles.real(@cwd))} are not used: " \
         "this folder is not trusted."]
      end

      def load(trusted)
        @trusted = trusted
        unless @args.no_skills?
          @skills = Skills.load(home: @home, cwd: @cwd, trusted: trusted, agent_dir: @agent_dir,
                                settings: @config.skill_settings, builtin: Skills::BUILTIN)
        end
        @templates = PromptTemplates.load(cwd: @cwd, trusted: trusted, agent_dir: @agent_dir) unless
          @args.no_prompt_templates?
        @agreed = trusted && trust.required?(@cwd, skills: @config.skill_settings)
        @said = warnings(@templates.skipped)
        warnings(@skills.skipped + @skills.warnings) + @said
      end

      # With --no-skills or --no-prompt-templates a project may hold nothing this
      # run would use: then nothing is asked and nothing is said.
      def nothing_of_the_project?
        kinds = kinds_used
        kinds != ProjectTrust::KINDS && !trust.required?(@cwd, skills: @config.skill_settings, kinds: kinds)
      end
    end
  end
end
