# frozen_string_literal: true

require_relative "appearance"
require_relative "osc_answer"
require_relative "picker"
require_relative "pickers"
require_relative "theme"

module TLRuby
  module TUI
    # What the screen does about its theme.
    class App
      # Takes what the terminal turns out to have, :dark or :light, and draws
      # everything anew with the theme that gives.
      def background(value, how = :asked)
        before = @motion.background
        @appearance.heard(value, how)
        repaint unless @motion.background == before
      end

      # /theme: the list (session-local), /theme <name> (session-local),
      # or /theme global <name> (saved to settings.json).
      def open_theme(name)
        parts = name.to_s.strip.split(/\s+/, 2)
        if parts.first == "global"
          target = parts[1].to_s.strip
          if target.empty?
            return notice("Usage: /theme global <#{ThemeName::ALL.join("|")}>", :error)
          end
          unless ThemeName::ALL.include?(target)
            return notice("Unknown theme \"#{Picker.line(target)}\". Available themes: #{ThemeName::ALL.join(", ")}.", :error)
          end

          return use_theme(target, persist: true)
        end

        return use_theme(name, persist: false) if ThemeName::ALL.include?(name)

        unless name.empty?
          return notice("Unknown theme \"#{Picker.line(name)}\". Available themes: #{ThemeName::ALL.join(", ")}. Use /theme global <name> to save globally.", :error)
        end

        shown = ->(value) { preview_theme(value) }
        choose(Pickers.themes(@appearance.name), moved: shown, left: -> { preview_theme(nil) }) do |it|
          use_theme(it, persist: false)
        end
      end

      def theme_report = @appearance.report

      private

      # Stops the job and takes up what the terminal says when it comes back.
      def suspend_screen
        screen = @screen or return
        unwatched { screen.suspend }
        take_up(screen)
      end

      def use_theme(name, persist: false)
        failure = @appearance.choose(name, persist: persist)
        repaint
        scope = persist ? "saved globally" : "this session only · /theme global #{name} to save"
        notice("Theme: #{name} (#{scope})")
        notice("The theme could not be saved: #{failure}. It stays for this run.", :error) if failure
      end

      def preview_theme(name)
        @appearance.preview(name)
        repaint
      end

      def repaint
        @effects.repaint
        @transcript.repaint
        changed
      end

      # What the screen said of its background when it was opened.
      def take_theme(screen)
        found = screen.background
        background(found, screen.how) if found
        @answers.owe if screen.take_owed
        screen.follow
      end

      # Whether the key was part of an answer of the terminal.
      def answer_key?(name, modifiers)
        return false if @replaying

        heard = @answers.take(name, modifiers)
        case heard
        when OscAnswer::Answered then answered(heard.ground)
        when OscAnswer::Typed then press_held(heard.keys)
        else !heard.nil?
        end
      end

      # The answer to what was asked at the start, or after a report.
      def answered(ground)
        @screen&.ground_told
        background(ground) if ground
        true
      end

      def press_held(keys)
        @replaying = true
        keys.each { |name, modifiers| pressed({ type: :key, key: name, modifiers: modifiers, kind: :press }) }
        true
      ensure
        @replaying = false
      end

      # The terminal says it turned dark or light. One that told its background
      # colour is asked for it again and that is believed: a report can lie, as
      # when a dark terminal that loses the focus says it turned light.
      def scheme_told(scheme)
        screen = @screen
        return screen.ask_ground if screen && @appearance.how == :asked

        background(scheme, :reported)
      end
    end
  end
end
