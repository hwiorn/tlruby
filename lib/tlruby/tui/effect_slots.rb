# frozen_string_literal: true

require_relative "../watch"
require_relative "effects"
require_relative "motion"
require_relative "gem_art"
require_relative "runs"
require_relative "tool_shown"

module TLRuby
  module TUI
    # Read when a banner is first made: a run with --no-banner makes none.
    autoload :Logo, "#{__dir__}/logo"

    # The effects and gems of the screen as registrations. A plugin puts its
    # own effect at a point, changes the colours or period or picture of the
    # built-in one, or turns it off. Motion stays with the program: an effect is
    # given no time when nothing moves, and its still picture is kept. The
    # program times its redraws from the built-in effects, so a plugin's effect
    # moves only while the built-in one at its point would.
    class EffectSlots
      POINTS = %i[status_words status_icon tool_icon tool_result streaming_text banner].freeze
      # What an effect is told. +at+ is the seconds into it, nil when it stands
      # still. +width+ and +height+ are the room it has. At tool_icon and
      # tool_result +tool+ is the call the row stands under.
      Scene = Data.define(:at, :text, :state, :width, :height, :began, :ended, :arrivals, :model, :version,
                          :truecolor, :background, :tool)
      # Only what a point has to tell is given.
      class Scene
        # @dynamic initialize, at, text, state, width, height, began, ended, arrivals, model, version, truecolor
        # @dynamic background, tool, with
        def initialize(at: nil, text: "", state: nil, width: nil, height: nil, began: nil, ended: nil,
                       arrivals: nil, model: "", version: "", truecolor: true, background: nil, tool: nil)
          super
        end
      end

      # +draw+ of a plugin's own effect, nil for one that only changes the
      # built-in one; +look+ what it changes, +off+ to turn it off.
      Effect = Data.define(:point, :plugin, :serial, :draw, :look, :off, :state)
      DEFAULT_LOOK = {} #: look
      DEFAULT_LOOK.freeze

      # The seconds an effect may take for one frame.
      LIMIT = 0.002
      # The room of a row of words or of a flashed word where none is told.
      WORDS_WIDTH = 80
      # The still pictures kept at once: a scene that carries times is new each time.
      STILL_MOST = 64
      # What restyle can change, at the points where it changes anything.
      RESTYLED = { status_words: %i[colors period].freeze, status_icon: %i[colors].freeze }.freeze

      def initialize(watch)
        @watch = watch
        @effects = {} #: Hash[Symbol, Array[Effect]]
        @still = {} #: Hash[Array[untyped], Array[untyped]] # an effect's scene and what it gave
        engines = {} #: Hash[Hash[Symbol, untyped], Effects] # keyed by what restyle changes
        @engines = engines.compare_by_identity
        @failed_at = {} #: Hash[Integer, Float?]
        @serial = 0
      end

      def effect(point, plugin:, state: nil, &draw) = register(point, plugin, draw: draw, state: state)

      def off(point, plugin:) = register(point, plugin, off: true)

      # Changes only the colours or the period of the built-in effect. The
      # words take [red, green, blue] colours and a period in seconds, the ruby
      # takes shades as [level from 0.0 to 1.0, colour]. What a point cannot
      # take is said, and nothing changes.
      def restyle(point, plugin:, colors: nil, period: nil)
        look = { colors: colors, period: period }.compact
        problem = unfit(point, look) if POINTS.include?(point)
        return refuse(point, plugin, problem) if problem

        register(point, plugin, look: look)
      end

      # Another picture for the ruby of +point+. A picture of a wrong size or
      # colour is refused with the reason, and the built-in one stays.
      def art(point, plugin:, **picture)
        register(point, plugin, look: { art: picture(point, picture) })
      rescue ArgumentError, TypeError, KeyError => error
        refuse(point, plugin, error.message)
      end

      # What shows at +point+: rows for the banner, [characters, style] pairs
      # for streaming_text, else one row of runs.
      def draw(point, motion, scene)
        scene = scene.with(truecolor: motion.truecolor?, background: motion.background)
        scene = scene.with(at: nil) unless motion.moves?
        fallback = scene
        @effects.fetch(point) { [] }.reverse_each do |effect|
          next if effect.state && effect.state != scene.state

          unless @watch.off?(effect.plugin, point)
            shown = shown_by(effect, point, motion, scene)
            return shown if shown && !@watch.off?(effect.plugin, point)
          end
          # A lower registration still gets its own clock. For the default only,
          # keep the first failed frame's time, never its text or tool payload.
          at = @failed_at.fetch(effect.serial) { @failed_at[effect.serial] = scene.at }
          fallback = scene.with(at: at)
        end
        built_in(point, motion, fallback, DEFAULT_LOOK)
      end

      # Whether anything is registered for +point+.
      def any?(point) = @effects.fetch(point) { [] }.any?

      # Every registration as [point, plugin, 0].
      def who = @effects.values.flat_map { |list| list.map { |e| [e.point, e.plugin, 0] } }

      private

      def register(point, plugin, state: nil, draw: nil, look: {}, off: false)
        raise ArgumentError, "there is no effect point #{point}: use #{POINTS.join(", ")}" unless POINTS.include?(point)

        effect = Effect.new(point: point, plugin: plugin, serial: @serial += 1, draw: draw, state: state,
                            look: look.freeze, off: off)
        @effects[point] = [*@effects.fetch(point) { [] }, effect].freeze
        lambda do
          @effects[point] = @effects.fetch(point) { [] }.reject { |e| e.equal?(effect) }.freeze
          @still.clear
          @engines.delete(effect.look)
          @failed_at.delete(effect.serial)
        end
      end

      # Says why a change was not taken; there is nothing to take away again.
      def refuse(point, plugin, problem)
        @watch.failed(plugin, point, problem)
        -> {}
      end

      def unfit(point, look)
        taken = RESTYLED.fetch(point) { [] }
        other = look.keys - taken
        return "restyle changes no #{other.join(" or ")} here" unless other.empty?
        return "restyle was given nothing to change" if look.empty?

        period = look[:period]
        return "the period must be a number of seconds over 0" if period && !(period.is_a?(Numeric) && period.positive?)

        unfit_colors(point, look[:colors]) if look.key?(:colors)
      end

      def unfit_colors(point, colors)
        listed = colors.is_a?(Array) && colors.size >= 2
        if point == :status_words
          "the colours must be two or more [red, green, blue]" unless listed && colors.all? { |c| colour?(c) }
        elsif !(listed && colors.all? { |stop| stop?(stop) })
          "the shades must be two or more [level from 0.0 to 1.0, [red, green, blue]]"
        end
      end

      def stop?(stop) = stop.is_a?(Array) && stop.size == 2 && level?(stop.first) && colour?(stop.last)

      def level?(value) = value.is_a?(Numeric) && (0..1).cover?(value)

      # What +effect+ gives, or nil to go on to the one below it.
      def shown_by(effect, point, motion, scene)
        draw = effect.draw
        return turned_off(point, motion, scene) if effect.off
        return guarded(effect, point, scene) { built_in(point, motion, scene, effect.look) } unless draw

        # Nothing moves: the first picture is the picture.
        key = [effect.serial, scene] unless motion.moves?
        return @still[key] if key && @still.key?(key)

        shown = guarded(effect, point, scene) do
          given = draw.call(scene)
          problem = problem(point, given, scene)
          problem ? problem : finished(point, given, scene)
        end
        keep_still(key, shown) if key && shown
        shown
      end

      def keep_still(key, shown)
        @still.clear if @still.size >= STILL_MOST
        @still[key] = shown
      end

      # Runs the block under the watch; a String it returns says what is wrong.
      def guarded(effect, point, scene)
        # Count a blocked draw against the budget if it missed a whole frame.
        fine, shown = @watch.run(effect.plugin, point, LIMIT, hang: 1.0 / Motion::FRAMES_PER_SECOND) { yield }
        return unless fine
        return shown unless shown.is_a?(String)

        @watch.failed(effect.plugin, point, shown, off: true)
        nil
      end

      def finished(point, given, scene)
        case point
        when :streaming_text then given
        when :banner then given.map { |row| cleaned(row, scene) }
        else cleaned(given, scene)
        end
      end

      def cleaned(row, scene)
        row = Runs.clean(row)
        scene.truecolor ? row : Runs.plain(row)
      end

      def problem(point, given, scene)
        case point
        when :streaming_text
          "answered what is no list of [characters, style]" unless
            given.is_a?(Array) && given.all? { |count, style| count.is_a?(Integer) && style.is_a?(Ratatui::Style) }
        when :banner then Runs.problem(given, scene.width || WORDS_WIDTH, scene.height || 24)
        else
          problem = Runs.problem([given], promised(point, scene), 1)
          return problem if problem
          return "control characters in the drawing" if given.any? { |text, _| text.match?(/[[:cntrl:]]/) }

          "the tool icon must fill one cell" if point == :tool_icon && Runs.cells(given) != 1
        end
      end

      def promised(point, scene)
        case point
        when :status_icon then GemIcon.width(truecolor: scene.truecolor)
        when :tool_icon then 1
        else scene.width || WORDS_WIDTH
        end
      end

      def turned_off(point, motion, scene)
        case point
        when :status_words then [[scene.text, :text].freeze].freeze
        when :streaming_text then Runs::EMPTY
        else built_in(point, motion, scene.with(at: nil), DEFAULT_LOOK)
        end
      end

      # The built-in effect of +point+, with what a plugin changed in +look+.
      def built_in(point, motion, scene, look)
        rows = case point
               when :status_words then words(motion, scene, look)
               when :status_icon then icon(scene, look)
               when :tool_icon then [small(scene, look)]
               when :tool_result
                 engine(motion, look).marker(scene.state || :done, at: scene.at, began: scene.began,
                                                                   ended: scene.ended).last(1)
               when :streaming_text
                 return scene.at ? engine(motion, look).glow(scene.arrivals || [], at: scene.at) : Runs::EMPTY
               else return banner(motion, scene, look)
               end
        rows.map { |span| run(span) }.freeze
      end

      def engine(motion, look)
        @engines[look] ||= begin
          wave = Effects::WAVE
          if look[:colors]
            stops = look.fetch(:colors)
            wave = wave.with(colors: wave.colors.keys.to_h { |background| [background, stops] })
          end
          wave = wave.with(period: look[:period].to_f) if look[:period]
          Effects.new(motion, wave: wave)
        end
      end

      def words(motion, scene, look)
        working = Effects::Activity.new(phase: :working, phrase: scene.text, since: 0.0, changed: 0.0, before: nil,
                                        key: nil)
        spans = engine(motion, look).frame(working, at: scene.at || 0.0, icon: false)
        # The time the work has taken is not an effect's to draw.
        # The frame is kept for the next time it is asked for.
        motion.moves? ? spans[0...-1].to_a : spans
      end

      def icon(scene, look)
        ruby = look[:art] || GemIcon::RUBY
        ruby = ruby.with(shades: GemIcon::RUBY.shades.transform_values { look.fetch(:colors) }) if look[:colors]
        GemIcon.spans(scene.state || :working, at: scene.at, truecolor: scene.truecolor, ruby: ruby)
      end

      def small(scene, look)
        state = scene.state == :working ? :running : (scene.state || :running)
        GemIcon.small(state, at: scene.at, truecolor: scene.truecolor, stone: look[:art] || GemIcon::SMALL)
      end

      def banner(motion, scene, look)
        lines = Logo.rows(width: scene.width || WORDS_WIDTH, height: scene.height || 24, motion: motion,
                          version: scene.version, model: scene.model, folder: scene.text, at: scene.at,
                          since: scene.began || 0.0, art: look[:art] || Logo::RUBY)
        lines.map { |line| line.spans.map { |span| run(span) }.freeze }.freeze
      end

      def run(span)
        made = [span.content, span.style] #: Runs::run
        made.freeze
      end

      def colour?(parts)
        parts.is_a?(Array) && parts.size == 3 && parts.all? { |p| p.is_a?(Integer) && (0..255).cover?(p) }
      end

      def picture(point, given)
        case point
        when :status_icon then cut(given)
        when :tool_icon then stone(given)
        when :banner then gem_art(given)
        else raise ArgumentError, "there is no picture at #{point}"
        end
      end

      def gem_art(given)
        raise ArgumentError, "a gem picture is grid, palette and highlight" unless
          given.keys.sort == %i[grid highlight palette]

        GemArt.new(grid: given.fetch(:grid), palette: given.fetch(:palette), highlight: given.fetch(:highlight))
      end

      def cut(given)
        rows = given.fetch(:rows)
        width = GemIcon.width(truecolor: true)
        sized = rows.is_a?(Array) && rows.size == 2 && rows.all?(Array) && rows.map(&:size).uniq.size == 1 &&
                (1..width).cover?(rows.first.size)
        raise ArgumentError, "a ruby is two rows of the same size, at most #{width} wide" unless sized
        unless rows.flatten(1).all? { |v| v.nil? || level?(v) }
          raise ArgumentError, "each facet of a ruby is nil or a number from 0.0 to 1.0"
        end

        GemIcon::RUBY.with(rows: rows.map { |row| row.map { |v| v&.to_f }.freeze }.freeze)
      end

      def stone(given)
        given.values_at(:symbol, :spark).compact.each do |symbol|
          raise ArgumentError, "a small stone is one cell: #{symbol.inspect}" unless Ratatui::Span.raw(symbol).width == 1
        end
        GemIcon::SMALL.with(**given)
      end
    end
  end
end
