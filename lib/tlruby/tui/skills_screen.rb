# frozen_string_literal: true

require_relative "commands"
require_relative "picker"
require_relative "windows"

module TLRuby
  module TUI
    # Skills and prompt templates on the screen: the question of trust, their
    # "/" names, the text such a line is sent as, and /skills.
    class App
      SKILLS_OFF = "Skills are off for this run (--no-skills)."
      # As many new clashes as are said one by one.
      MOST_CLASHES = 3

      def open_skills
        live = @live or return
        # Prompt templates have no window of their own: /skills takes them up.
        live.reread_templates.each { |text| notice(text) }
        offer_resources
        return notice(SKILLS_OFF) if live.skills_off?

        manager = live.skill_manager(taken: long_only)
        return notice("/skills needs a home folder") unless manager

        choose(SkillsWindow.new(manager), left: -> { skills_closed(live, manager) }) { nil }
      end

      # What /status says of every clash there is now, nil without one.
      def clash_report
        live = @live or return
        found = clashes(live.templates, live.skills)
        ["Name clashes:", *found.map { |clash| "  #{Picker.line(clash.text)}" }].join("\n") unless found.empty?
      end

      # No letter or early Enter can approve an executable. Keep the first
      # dispatch (or a reconnect) behind all outstanding consent questions.
      # An answer goes to the question that is next, so only one may be open:
      # whoever asks meanwhile waits for the same answers.
      def ask_executables(&finished)
        @consents << finished
        ask_next_executable if @consents.size == 1
      end

      def ask_next_executable
        live = @live
        begin
          question = live&.next_executable_question
        rescue StandardError
          @consents.clear
          raise
        end
        unless live && question
          waiting = @consents
          @consents = []
          return waiting.each(&:call)
        end

        choices = [Picker::Item.new(value: true, title: "Yes", description: "Approve this exact source"),
                   Picker::Item.new(value: false, title: "No", description: "Do not run it")]
        call = LLM::ToolCall.new(id: "consent", name: "Project execution", arguments: {})
        window = Popup::Approval.new(question, call, clock: @clock, choices: choices, dismissible: true, **popup_parts) do |answer|
          @question = waiting_question
          live.answer_executable(answer)
          ask_next_executable
        end
        @question = window
        push_popup(window)
      end

      private

      # What the start does once the screen is up, and after the question of
      # trust: the list of sessions, or the question of a paused session and
      # then the messages of the command line.
      def go_on(prompts)
        if @waiting.held? then attempt { open_sessions }
        elsif @live&.several? then attempt { choose_first_model(prompts) }
        else attempt { offer_to_go_on(prompts) }
        end
      end

      # Asks, once the screen is up, about a project folder that was not decided
      # on, and then goes on with what the start still has to do. True when it
      # asked.
      def ask_trust(prompts)
        live = @live or return false
        folder = live.trust_question or return false
        # No comes first and no letter answers, so what was typed ahead trusts
        # nothing. Esc keeps no answer; Ctrl+C and Ctrl+D leave the program.
        choices = [Picker::Item.new(value: false, title: "No", description: "Leave them out of this folder"),
                   Picker::Item.new(value: true, title: "Yes", description: "Use them in this folder")]
        text = "Trust #{folder}?\nIts skills and prompt templates will be used."
        ask_popup("Trust folder", text, choices, safe: false, quits: true) do |yes|
          unless yes.nil?
            live.answer_trust(yes).each { |note| notice(note) }
            offer_resources
          end
          go_on(prompts)
        end
        true
      end

      # A plugin may register or dispose commands from a callback. Update both
      # the picker and the dispatch table before the next key or paint.
      def refresh_commands
        return unless @live && @registry && registry.commands.revision != @command_revision

        offer_resources
        @completion.update(@editor) if @editor.text.start_with?("/")
      end

      def offer_plugins(templates, skills)
        return [] unless @registry

        plugins = registry.commands
        @command_revision = plugins.revision
        @plugin_commands = plugins.resolve(templates, skills)
        @plugin_commands.map do |name, entry|
          also = entry.qualified if name == entry.name
          @commands.add(name, description: entry.description, source: :mod, from: entry.owner,
                              replaces: true, also: also, kind: "plugin #{entry.owner}", &entry.run)
        end
      end

      # A "/" name for every template and skill. They are commands without a
      # block, so the line that names one is sent as text, by way of #expanded.
      # Templates come first, so one has the short name before a skill.
      def offer_resources
        live = @live or return
        # What they replaced has its name again before they are listed anew.
        @offered.each(&:call)
        plugins = offer_plugins(live.templates, live.skills)
        offered = plugins + offer_templates(live.templates) + offer_skills(live.skills)
        @offered = offered.compact
        name_clashes(live.templates, live.skills)
      end

      def offer_templates(templates)
        templates.templates.map do |template|
          offer(template.name, "#{CommandNames::PROMPT.delete_prefix("/")}#{template.name}",
                origin: template.origin, path: template.path, replaces: true, source: :template,
                description: template.description, hint: template.argument_hint.to_s)
        end
      end

      def offer_skills(skills)
        long = CommandNames::SKILL.delete_prefix("/")
        skills.commands(taken: long_only).map do |_, skill|
          offer(skill.name, "#{long}#{skill.name}", origin: skill.origin, path: skill.path,
                                                    replaces: skill.origin != :builtin, source: :skill,
                                                    description: skill.description, hint: "")
        end
      end

      # Lists one under +name+, or under its +long+ name where +name+ is another
      # command's that it may not replace. One whose name has a space is not
      # listed: it is called by its long name alone.
      def offer(name, long, origin:, path:, replaces:, source:, description:, hint:)
        return unless name.match?(Commands::NAME)

        short = !CommandNames.long?(name) && !CommandNames::CORE.call(name) && @commands.open?(name, replaces: replaces)
        return if !short && @commands.taken?(long)

        @commands.add(short ? name : long, description: description, argument_hint: hint, source: source,
                                           also: (long if short), replaces: replaces,
                                           from: (SkillsWindow::LABELS.fetch(origin) unless short),
                                           kind: ("built-in skill" if origin == :builtin), file: from_home(path))
      end

      def from_home(path) = @home.empty? ? path : path.sub(/\A#{Regexp.escape(@home)}\//, "~/")

      # Tells of each clash of names that was not told of before. A project that
      # replaced a command is said at every start, since the user did not do it.
      def name_clashes(templates, skills)
        found = clashes(templates, skills) - @shadowed
        @shadowed |= found
        theirs, others = found.partition { |clash| clash.replaces && @live&.project?(clash.path) }
        unseen = others.reject { |clash| told(clash)&.due? == false }
        many = unseen.size > MOST_CLASHES
        # A plugin taking a built-in name is visible even in a long list.
        said = many ? unseen.select { |c| c.replaces && c.path.start_with?("plugin ") } : unseen
        (theirs + said).each { |clash| notice("Warning: #{Picker.line(clash.text)}") }
        notice("Warning: #{unseen.size} new name clashes; /status lists them") if many
        @unrecorded.concat(unseen.filter_map { |clash| told(clash) })
      end

      # Each built-in command that was replaced, and each template and skill
      # "/name" does not run, with how it is called.
      def clashes(templates, skills)
        replacements(templates, skills) + templates.shadowed(taken: taken) + skills.shadowed(taken: long_only) +
          plugin_clashes
      end

      def plugin_clashes
        @plugin_commands.filter_map do |name, entry|
          next if name == entry.name

          CommandNames::Clash.new(text: "/#{entry.name} is another command: run plugin #{entry.owner} as /#{name}",
                                  path: "plugin #{entry.owner}", replaces: false)
        end
      end

      # What keeps that +clash+ was told of, nil where nothing does.
      def told(clash) = @first_run&.about([clash.text, clash.path])

      # Keeps what was told, once it has been on the screen.
      def record_clashes
        failed = @unrecorded.filter_map(&:record).first
        @unrecorded.clear
        notice(failed) if failed
      end

      def replacements(templates, skills)
        CommandNames::REPLACEABLE.filter_map do |name|
          next unless @commands.replaced?(name)

          plugin = @plugin_commands[name]
          next CommandNames.replaced(name, "plugin #{plugin.owner} (/#{plugin.qualified})") if plugin

          by = templates.find(name) || skills.find(name)
          by && CommandNames.replaced(name, by.path)
        end
      end

      # Says whether "/name" runs a command, so that no template or skill is
      # called by it.
      def taken = ->(name) { CommandNames::CORE.call(name) || @commands.runs?(name) }

      # Says whether "/name" is a command's or a template's, so that the skill of
      # that name is called by its long name alone.
      def long_only = ->(name) { taken.call(name) || !@live&.templates&.find(name).nil? }

      # The marked text a typed line is sent as: a skill's text or a filled-in
      # template where it names one, and the line itself otherwise. Nil when
      # nothing is to be sent.
      def expanded(marked)
        live = @live or return marked
        line = History.trim(marked)
        return marked unless line.start_with?("/")

        sent = live.expand(line, taken: taken) { |message| notice(message, :error) }
        sent == line ? marked : sent
      end

      def skills_closed(live, manager)
        live.skills_closed(manager)
        offer_resources
        text = manager.notice
        notice(text) if text
      end
    end
  end
end
