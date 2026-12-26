# frozen_string_literal: true

require_relative "commands"
require_relative "picker"
require_relative "skills_window"

module TLRuby
  module TUI
    # Skills and prompt templates on the screen: the question of trust, their
    # "/" names, the text such a line is sent as, and /skills.
    class App
      SKILLS_OFF = "Skills are off for this run (--no-skills)."

      def open_skills
        live = @live or return
        return notice(SKILLS_OFF) if live.skills_off?

        manager = live.skill_manager(taken: taken)
        return notice("/skills needs a home folder") unless manager

        choose(SkillsWindow.new(manager), left: -> { skills_closed(live, manager) }) { nil }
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
        choices = [Picker::Item.new(value: true, title: "Yes"), Picker::Item.new(value: false, title: "No")]
        heading = "Trust #{folder}?\nIts skills and prompt templates will be used."
        choose(Picker.question(heading, choices, selected: 1), left: -> { go_on(prompts) }, quits: true) do |yes|
          live.answer_trust(yes).each { |text| notice(text) }
          offer_resources
          go_on(prompts)
        end
        true
      end

      # A "/" name for every template and skill. They are commands without a
      # block, so the line that names one is sent as text, by way of #expanded.
      def offer_resources
        live = @live or return
        @offered.each(&:call)
        offered = [] #: Array[(^() -> void)?]
        live.templates.templates.each do |template|
          offered << offer(template.name, template.path, description: template.description,
                                                         hint: template.argument_hint.to_s, source: :template)
        end
        # The names a skill may not take, which are the other commands'.
        others = @others = @commands.names
        live.skills.commands(taken: taken).each do |name, skill|
          offered << offer(name, skill.path, description: skill.description, hint: "", source: :skill)
        end
        @offered = offered.compact
        shadowed = live.skills.shadowed(taken: ->(name) { others.include?(name) })
        (shadowed - @shadowed).each { |text| notice("Warning: #{text}") }
        @shadowed = shadowed
      end

      def taken
        others = @others
        ->(name) { others.include?(name) }
      end

      def offer(name, path, description:, hint:, source:)
        unless name.match?(Commands::NAME) && !@commands.taken?(name)
          notice("Warning: #{path}: /#{name} is not offered: the name is another command's or has a space")
          return
        end

        @commands.add(name, description: description, argument_hint: hint, source: source)
      end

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
