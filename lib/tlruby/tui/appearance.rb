# frozen_string_literal: true

require_relative "../on_demand"
require_relative "theme"

module TLRuby
  module TUI
    # Which theme is on the screen: the one chosen, what the ground of the
    # terminal turned out to be and how that was learnt.
    class Appearance
      # How the ground of the terminal was learnt, as /status says it.
      HOW = { asked: "from the terminal's background", reported: "as the terminal reports it",
              colorfgbg: "from COLORFGBG" }.freeze

      # The theme chosen, whatever is being looked at.
      # @dynamic name
      attr_reader :name

      # How the ground was learnt, a key of HOW, or nil while it is not known.
      # @dynamic how
      attr_reader :how

      # +motion+ holds the ground the screen is drawn for, and +choice+ is the
      # theme asked for at the start.
      def initialize(motion, choice = Theme::Choice.new)
        @motion = motion
        @name = choice.name
        @flag = choice.flag
        @file = choice.file
        @preview = nil #: String?
        @how = (:colorfgbg if motion.terminal) #: Symbol?
        apply
      end

      # Takes what the terminal says of its ground, :dark or :light.
      def heard(ground, how)
        @motion.terminal = ground
        @how = how
        apply
      end

      # Shows the theme +name+ without choosing it, or for nil the chosen one.
      def preview(name)
        @preview = name
        apply
      end

      # Applies +name+ to the current session, and writes it to settings.json
      # only when +persist+ is true (/theme global <name>). Returns why it
      # could not be written, or nil.
      def choose(name, persist: false)
        @name = name
        @preview = nil
        @flag = false
        @session_only = !persist
        apply
        return nil unless persist

        file = @file
        # With the fiber blocking, as Ruby warns about IO::Buffer otherwise.
        Fiber.blocking { SettingsEdit.set_top(file, "theme", name) } if file
        nil
      rescue SettingsEdit::Failed => error
        "#{file} #{error.message}"
      end

      def report
        return "Theme: #{@name} (this session)" if @session_only
        return "Theme: #{@name} (#{@flag ? "from --use-theme" : "chosen"})" unless @name == "system"

        ground = @motion.terminal
        return "Theme: system (terminal's own colours: the background is not known)" unless ground

        "Theme: system (#{ground}, #{HOW.fetch(@how || :asked)})"
      end

      private

      def apply
        shown = @preview || @name
        @motion.background = shown == "system" ? @motion.terminal : ThemeName.ground(shown)
        Theme.use(Theme.for(@motion, palette: (shown unless %w[system light dark].include?(shown))))
      end
    end
  end
end
