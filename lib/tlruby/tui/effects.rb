# frozen_string_literal: true

# The colours that travel through the words of a running state are after the
# shimmer of Codex's status line; the idea only, no code.

require "ratatui"
require_relative "gem_icon"
require_relative "transcript"

module TLRuby
  module TUI
    # What moves, as pictures of a state at a time. The same state at the same
    # time gives the same picture, however many frames were left out. Without
    # motion each is the still picture of its state.
    class Effects
      # What the row under the input box says: +phase+ is :working, :waiting,
      # :done or :failed, +since+ when the work began, +changed+ when the words
      # became +phrase+ and +before+ what they were. +key+ stops the work.
      Activity = Data.define(:phase, :phrase, :since, :changed, :before, :key)

      # The wave of colour on the words of work. +colors+ holds, for a dark and
      # a light background and for one not known, the shades it goes round, the
      # light first. It goes +travel+ cells in +period+ seconds from cell +first+
      # as the glint of the ruby does, and the words begin +lead+ cells after
      # the ruby.
      Wave = Data.define(:colors, :steps, :period, :travel, :first, :lead)

      WAVE = Wave.new(
        colors: {
          # Every shade reads at 3 to 1 or better on black and on white, which
          # leaves little to lightness, so the hue travels, within wine, rose
          # and pink.
          nil => [[230, 90, 158], [255, 36, 134], [230, 30, 50], [190, 102, 110]].freeze,
          dark: [[255, 222, 230], [240, 100, 140], [214, 58, 96]].freeze,
          light: [[232, 86, 124], [170, 24, 64], [96, 6, 34]].freeze
        }.freeze,
        steps: 128, period: GemIcon::RUBY.period, travel: GemIcon::RUBY.travel, first: GemIcon::RUBY.first,
        lead: GemIcon.width(truecolor: true) + 1
      )

      # The pictures of each ruby in one cycle, one for each frame of it.
      GEM_STEPS = 48
      STONE_STEPS = 72
      # New words follow the old ones, which first turn dim.
      DIM_SECONDS = 0.12
      CHANGE_SECONDS = 0.3
      # How long a tool's word flashes and its stone is whiter, and by how much.
      FLASH_SECONDS = 0.5
      FLASH_LIFT = 0.25
      # How long newly arrived text stays bright.
      GLOW_SECONDS = 0.4
      # No more of an answer than this is bright at once.
      GLOW_CHARACTERS = 240
      GREY = [138, 138, 138].freeze
      ROSE = [232, 92, 122].freeze
      DARK = [16, 16, 16].freeze
      WORDS = { running: "running", done: "done", failed: "failed" }.freeze
      SPACE = Ratatui::Span.raw(" ")

      def initialize(motion, ruby: GemIcon::RUBY, stone: GemIcon::SMALL, wave: WAVE)
        @motion = motion
        @ruby = ruby
        @stone = stone
        @wave = wave
        # What a frame needs again and again is made once.
        @wheel = wheel
        @glows = glow_styles
        @quiet = quiet_styles
        @gems = {} #: Hash[[Symbol, Integer?], Array[Ratatui::Span]]
        @stones = {} #: Hash[[Symbol, Integer?], Ratatui::Span]
        @phrase = nil #: String?
        @letters = [] #: Array[[String, Integer]]
      end

      def moves? = @motion.moves?

      # Who changes the marks and adds rows for plugins (TUI::App), or nil.
      # @dynamic plugins, plugins=
      attr_accessor :plugins

      def background = @motion.background

      # Takes up what the terminal has said since the start.
      def repaint
        @wheel = wheel
      end

      # The icon, the words and what goes with them. +timed+ false leaves out the
      # time that work still going on has taken, for a row with little room.
      def frame(activity, at:, icon: true, timed: true)
        head = icon ? gem(activity.phase, (at - activity.since if moves?)) + [SPACE] : [] #: Array[Ratatui::Span]
        head + phrase(activity, at) + note(activity, at, timed)
      end

      # The icon alone, as #frame puts it at the head.
      def icon(activity, at) = gem(activity.phase, (at - activity.since if moves?))

      # The small stone and the word of a tool call that is :running, :done or
      # :failed. It began at +began+ and ended at +ended+, each nil when it was
      # not seen to happen. A nil +at+ gives the still picture. +tool+ is the
      # call as plugins are told of it.
      def marker(state, at:, began:, ended:, tool: nil)
        live = at if at && marker_moves?(state, at: at, began: began, ended: ended)
        age = live - ended if live && ended
        stone = if age
                  lift = FLASH_LIFT * (1 - (age / FLASH_SECONDS))
                  GemIcon.small(state, at: nil, truecolor: @motion.truecolor?, lift: lift, stone: @stone)
                else
                  small(state, live, began)
                end
        built = [stone, SPACE, Ratatui::Span.styled(WORDS.fetch(state), age ? flash(state, age) : @quiet.fetch(state))]
        plugins = @plugins
        return built unless plugins && tool

        plugins.plugin_marker(built, state, at: at, began: began, ended: ended, tool: tool)
      end

      def marker_width(state) = WORDS.fetch(state).size + 2

      # The gem of the to-do item in progress, as a running call's; still with
      # a nil +at+ or where nothing moves.
      def stone(at:, began:) = small(:running, (at if moves?), began)

      # A running call's stone moves only in 24 bit colour.
      def marker_moves?(state, at:, began:, ended:)
        return false unless moves?
        return !began.nil? && @motion.truecolor? if state == :running

        !ended.nil? && at - ended < FLASH_SECONDS
      end

      # For +arrivals+, oldest first, how many of the newest characters take
      # which style, newest first.
      def glow(arrivals, at:)
        styles = [] #: Array[[Integer, Ratatui::Style]]
        return styles unless moves?

        left = GLOW_CHARACTERS
        arrivals.reverse_each do |arrival|
          age = at - arrival[0]
          count = arrival.last.to_i
          break if age >= GLOW_SECONDS || !left.positive?

          taken = count < left ? count : left
          styles << [taken, age < GLOW_SECONDS / 2 ? @glows[0] : @glows[1]]
          left -= taken
        end
        styles
      end

      # Puts the styles of #glow on the last characters drawn in +rows+.
      def light(frame, glow, rows:, width:)
        x = width
        y = rows.end
        glow.each do |count, style|
          while count.positive?
            x -= 1
            if x.negative?
              x = width - 1
              y -= 1
            end
            return if y < rows.begin

            drawn = frame.cell(x, y)
            next if !drawn || drawn.symbol == " "

            frame.set_cell_style(x, y, style)
            count -= 1
          end
        end
      end

      # The time until which something on the screen moves: +flashed+ is the
      # end of the last flash.
      def settles(activity, arrivals, flashed)
        return 0.0 unless moves?

        words = if activity&.phase == :working then Float::INFINITY
                elsif activity&.before then activity.changed + CHANGE_SECONDS
                else 0.0
                end
        newest = arrivals.last
        [words, newest ? newest.first + GLOW_SECONDS : 0.0, flashed].max.to_f
      end

      private

      # The style of each step of the wave, from its light on.
      def wheel
        stops = @wave.colors.fetch(@motion.background) { @wave.colors.fetch(nil) }
        Array.new(@wave.steps) do |step|
          share = step.fdiv(@wave.steps)
          @motion.truecolor? ? shade(stops, share) : weight(share)
        end
      end

      # Without 24 bit colour the wave is bold, plain and dim.
      def weight(share)
        level = Math.cos(2 * Math::PI * share)
        return Ratatui::Style.new.add_modifier(:bold) if level > 0.5

        level < -0.5 ? Ratatui::Style.new.add_modifier(:dim) : Ratatui::Style.new
      end

      # The colour +share+ of the way round +stops+.
      def shade(stops, share)
        place = share * stops.size
        from = place.to_i % stops.size
        colour = GemIcon.mix(stops.fetch(from), stops.fetch((from + 1) % stops.size), place - place.to_i)
        Ratatui::Style.new.fg(GemIcon.rgb(colour)).add_modifier(:bold)
      end

      def glow_styles
        bold = Ratatui::Style.new.add_modifier(:bold)
        return [bold, bold] unless @motion.truecolor?

        [bold.fg(GemIcon.rgb(ROSE)), bold.fg(GemIcon.rgb(GemIcon.mix(ROSE, GREY, 0.5)))]
      end

      # How the word of a state looks that does not move.
      def quiet_styles
        plain = Ratatui::Style.new
        coloured = @motion.truecolor?
        { working: plain, waiting: plain, running: STYLES.fetch(:dim),
          done: coloured ? plain.fg(GemIcon.rgb(GemIcon::EMERALD)) : STYLES.fetch(:dim),
          failed: coloured ? plain.fg(GemIcon.rgb(GemIcon::AMBER)) : STYLES.fetch(:error) }
      end

      def gem(phase, at)
        period = @ruby.period
        step = (((at % period) / period * GEM_STEPS).round % GEM_STEPS) if at && phase == :working
        @gems[[phase, step]] ||= GemIcon.spans(phase, at: (step * period / GEM_STEPS if step),
                                                      truecolor: @motion.truecolor?, ruby: @ruby)
      end

      # The stone of a call that began at +began+, as it stands at +at+. Its
      # place in the cycle comes from when it began.
      def small(state, at, began)
        period = @stone.period
        if state == :running && at && began
          seconds = at - began + ((began * @stone.scatter % 1.0) * period)
          step = ((seconds % period) / period * STONE_STEPS).round % STONE_STEPS
        end
        @stones[[state, step]] ||= GemIcon.small(state, at: (step * period / STONE_STEPS if step),
                                                        truecolor: @motion.truecolor?, stone: @stone)
      end

      def phrase(activity, at)
        before = activity.before
        age = at - activity.changed
        words = activity.phrase
        if moves? && before && age < CHANGE_SECONDS
          return [Ratatui::Span.styled(before, Ratatui::Style.new.add_modifier(:dim))] if age < DIM_SECONDS

          share = (age - DIM_SECONDS) / (CHANGE_SECONDS - DIM_SECONDS)
          clusters = words.grapheme_clusters
          words = clusters.take((clusters.size * share).ceil).join
        end
        return waved(words, at - activity.since) if activity.phase == :working && moves?

        [Ratatui::Span.styled(words, @quiet.fetch(activity.phase))]
      end

      # The time the work has taken and the key that stops it. A still screen
      # does not count the time, which it would not keep up to date.
      def note(activity, at, timed)
        counted = timed && moves?
        said = case activity.phase
               when :working then [(elapsed(at - activity.since) if counted), activity.key].compact.join(" · ")
               when :done then elapsed(activity.changed - activity.since)
               else ""
               end
        return [] if said.empty?

        said = "· #{said}" if activity.phase == :working && !counted
        [Ratatui::Span.styled(" #{said}", STYLES.fetch(:dim))]
      end

      def elapsed(seconds)
        whole = seconds.to_i
        whole < 60 ? "#{whole}s" : format("%<minutes>dm %<seconds>02ds", minutes: whole / 60, seconds: whole % 60)
      end

      # +text+ with a colour for each character, +seconds+ into the work.
      def waved(text, seconds)
        turn = seconds / @wave.period
        letters(text).map do |letter, column|
          share = ((column - @wave.first).fdiv(@wave.travel) - turn) % 1.0
          Ratatui::Span.styled(letter, @wheel.fetch((share * @wheel.size).round % @wheel.size))
        end
      end

      # The characters of +text+ and the column of each, counted from the
      # ruby's first cell. Those of the last words are kept.
      def letters(text)
        return @letters if text == @phrase

        column = @wave.lead
        @phrase = text.dup
        @letters = text.grapheme_clusters.map do |cluster|
          at = column
          column += Cells.width(cluster)
          [cluster, at] #: [String, Integer]
        end
      end

      def flash(state, age)
        style = Ratatui::Style.new.add_modifier(:bold)
        early = age < FLASH_SECONDS / 2
        return early ? style.add_modifier(:reversed) : style unless @motion.truecolor?

        colour = GemIcon.rgb(state == :failed ? GemIcon::AMBER : GemIcon::EMERALD)
        early ? style.fg(GemIcon.rgb(DARK)).bg(colour) : style.fg(colour)
      end

      # A plugin's words or icon stand beside these.
      public :phrase, :note
    end
  end
end
