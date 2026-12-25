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
      # The quiet after which the terminal has sent all it had to send.
      QUIET_SECONDS = 0.02
      # The time left between two rounds of questions that follow keys.
      BETWEEN_SECONDS = 1.5
      # The questions of a round, and the time between them.
      CHECKS = 2
      CONFIRM_SECONDS = 0.1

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

      # What was asked has come; the next change may be asked about at once.
      def answered(ground)
        @awaited_until = 0.0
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

      # A terminal that tells of a change sends nothing the library gives as a
      # key, and the library keeps it, with all that is typed after it, until
      # the device attributes come. So those and the colour are asked for after
      # input that gave no key (+held+), and now and then after keys, which a
      # report may have come with; each time twice, the second a moment later
      # for a report that came while the first answer was read. +input+ must be
      # quiet: a paste that is still arriving gives no key either.
      def ask_theme(input, held:)
        screen = @screen
        return unless screen&.following?

        fresh = @checks.zero? && now >= @awaited_until
        if (held && fresh) || (@keyed && now >= @asked_at + BETWEEN_SECONDS)
          @checks = CHECKS
          @keyed = false
        end
        return unless @checks.positive? && now >= @awaited_until
        return if @checks < CHECKS && now < @asked_at + CONFIRM_SECONDS
        return if input.wait_readable(QUIET_SECONDS)

        @checks -= 1
        @asked_at = now
        @awaited_until = now + OscAnswer::SECONDS
        @answers.owe
        screen.write(OscAnswer::QUESTION)
      end
    end
  end
end
