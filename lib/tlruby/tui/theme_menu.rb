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

      # /theme: the list, which shows each theme as it is moved to, or with a
      # +name+ that theme at once.
      def open_theme(name)
        return use_theme(name) if ThemeName::ALL.include?(name)

        unless name.empty?
          return notice("Unknown theme \"#{Picker.line(name)}\". Available themes: #{ThemeName::ALL.join(", ")}.", :error)
        end

        shown = ->(value) { preview_theme(value) }
        choose(Pickers.themes(@appearance.name), moved: shown, left: -> { preview_theme(nil) }) do |it|
          use_theme(it)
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

      def use_theme(name)
        failure = @appearance.choose(name)
        repaint
        notice("Theme: #{name}")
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

      # The late answer to what was asked at the start.
      def answered(ground)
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

      # The terminal says it turned dark or light. Where it was not asked to
      # tell of changes, this is a late answer to the question at the start,
      # and there the colour counts for more.
      def scheme_told(scheme)
        background(scheme, :reported) if @screen&.following? || @appearance.how != :asked
      end
    end
  end
end
