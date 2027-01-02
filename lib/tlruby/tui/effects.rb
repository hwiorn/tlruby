# frozen_string_literal: true

# The colours that travel through the words of a running state are after the
# shimmer of Codex's status line; the idea only, no code.

require "ratatui"
require "ratatui/tachyonfx"
require_relative "compat"
require_relative "gem_icon"
require_relative "theme"
require_relative "transcript"

module TLRuby
  module TUI
    # What moves, as pictures of a state at a time. The same state at the same
    # time gives the same picture, however many frames were left out. Without
    # motion each is the still picture of its state.
    class Effects
      # What the row under the input box says: +phase+ is :working, :waiting,
      # :done or :failed, +since+ when the work began, +changed+ when the words
      # became +phrase+ and +before+ what they were. +key+ stops the work, and
      # +late+ says that it is not the key of the words before.
      Activity = Data.define(:phase, :phrase, :since, :changed, :before, :key, :late)

      class Activity
        # @dynamic phase, phrase, since, changed, before, key, late, with
        def initialize(phase:, phrase:, since:, changed:, before:, key:, late: false) = super
      end

      # The wave of colour on the words of work. +colors+ holds, for a dark and
      # a light background and for one not known, the shades it goes round, the
      # light first. It goes +travel+ cells in +period+ seconds from cell +first+
      # as the glint of the ruby does, and the words begin +lead+ cells after
      # the ruby.
      Wave = Data.define(:colors, :steps, :period, :travel, :first, :lead)

      WAVE = Wave.new(
        colors: Theme::WAVE,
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
      WORDS = { running: "run", done: "ran", failed: "err" }.freeze
      SPACE = Ratatui::Span.raw(" ")
      DIM_STYLE = Ratatui::Style.new.add_modifier(:dim)
      LETTER_SPAN_CACHE_LIMIT = 1024
      WAVE_FRAME_CACHE_LIMIT = 256
      EMPTY_GLOW = (
        [] #: Array[[Integer, Ratatui::Style, Integer?]]
      ).freeze

      def initialize(motion, ruby: GemIcon::RUBY, stone: GemIcon::SMALL, wave: WAVE)
        @motion = motion
        @given_ruby = ruby
        @given_stone = stone
        @wave = wave
        @phrase = nil #: String?
        @letters = [] #: Array[[String, Integer]]
        take(Theme.for(motion))
      end

      def moves? = @motion.moves?

      # Who changes the marks and adds rows for plugins (TUI::App), or nil.
      # @dynamic plugins, plugins=
      attr_accessor :plugins

      def background = @motion.background

      # Takes up what the terminal has said since the start.
      def repaint = take(Theme.for(@motion))

      # The icon, the words and what goes with them. +timed+ false leaves out the
      # time that work still going on has taken, for a row with little room.
      def frame(activity, at:, icon: true, timed: true)
        icon_spans = icon ? gem(activity.phase, (at - activity.since if moves?)) : nil
        phrase_spans = phrase(activity, at)
        note_spans = note(activity, at, timed)
        if @last_frame_icon.equal?(icon_spans) &&
           @last_frame_phrase.equal?(phrase_spans) &&
           @last_frame_note.equal?(note_spans)
          return @last_frame
        end

        built = [] #: Array[Ratatui::Span]
        if icon_spans
          built.concat(icon_spans)
          built << SPACE
        end
        built.concat(phrase_spans)
        built.concat(note_spans) unless note_spans.empty?
        @last_frame_icon = icon_spans
        @last_frame_phrase = phrase_spans
        @last_frame_note = note_spans
        @last_frame = built.freeze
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
        keep_up
        plugins = @plugins
        if !age && state != :running && !plugins
          cached = @quiet_markers[state]
          return cached if cached
        end
        stone = if age
                  lift = FLASH_LIFT * (1 - (age / FLASH_SECONDS))
                  GemIcon.small(state, at: nil, truecolor: @motion.truecolor?, lift: lift, stone: @stone)
                else
                  small(state, live, began)
                end
        if !age && state == :running && !plugins
          cached = @running_markers[stone]
          return cached if cached
        end
        word_style = age ? flash(state, age) : @quiet.fetch(state)
        word = Ratatui::Span.styled(WORDS.fetch(state), word_style)
        pill_bg = word_style.bg
        pad = pill_bg ? Ratatui::Span.styled(" ", word_style) : SPACE
        bullet = if pill_bg && state == :running
                   sparkle = stone.style ? stone.style.bg(pill_bg) : word_style
                   Ratatui::Span.styled(stone.content, sparkle)
                 elsif pill_bg && state == :done
                   # A stone of another make keeps its own colour.
                   own = stone.style unless @given_stone.equal?(GemIcon::SMALL)
                   Ratatui::Span.styled(stone.content, own ? own.bg(pill_bg) : @theme.fetch(:bullet_done))
                 elsif pill_bg
                   Ratatui::Span.styled(stone.content, word_style)
                 else
                   stone
                 end
        built = [bullet, pad, word].freeze
        if !age
          if state == :running
            @running_markers[stone] = built
          else
            @quiet_markers[state] = built
          end
        end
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
        return false if state == :done

        !ended.nil? && at - ended < FLASH_SECONDS
      end

      # For +arrivals+, oldest first, how many of the newest characters take
      # which style, newest first, and in 24 bit colour the milliseconds that
      # the style has faded.
      def glow(arrivals, at:)
        return EMPTY_GLOW if !moves? || arrivals.empty?

        styles = [] #: Array[[Integer, Ratatui::Style, Integer?]]
        keep_up
        fades = @motion.truecolor?
        left = GLOW_CHARACTERS
        arrivals.reverse_each do |arrival|
          age = at - arrival[0]
          count = arrival.last.to_i
          break if age >= GLOW_SECONDS || !left.positive?

          taken = count < left ? count : left
          styles << [taken, @glow_style, ((age * 1000).round.clamp(0, nil) if fades)]
          left -= taken
        end
        styles
      end

      # Puts the styles of #glow on the last characters drawn in +rows+. With
      # the +lines+ the frame shows from its first row on, nothing is looked
      # for right of them.
      def light(frame, glow, rows:, width:, lines: nil)
        y = rows.end
        x = drawn_width(lines, y, width)
        glow.each do |count, style, faded|
          reached = [x, y] #: [Integer, Integer]
          while count.positive?
            x -= 1
            if x.negative?
              if y <= rows.begin
                x = 0
                y = rows.begin
                break
              end
              y -= 1
              x = drawn_width(lines, y, width)
              next
            end

            drawn = frame.cell(x, y)
            next if !drawn || drawn.symbol == " "

            frame.set_cell_style(x, y, style)
            count -= 1
          end
          fade(frame, [x, y], reached, width, faded) if faded
          return if count.positive?
        end
      end

      def drawn_width(lines, y, width)
        line = lines[y] if lines && !y.negative?
        line ? line.width.clamp(0, width) : width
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

      # Fades what stands from +first+ up to before +ending+, both a column and
      # a row, to the second colour of the glow.
      def fade(frame, first, ending, width, elapsed)
        (first[1]..ending[1]).each do |y|
          left = y == first[1] ? first[0] : 0
          right = y == ending[1] ? ending[0] : width
          next unless right > left && y < frame.area.height

          @fade.render(frame, Ratatui::Rect.new(left, y, right - left, 1), elapsed_ms: elapsed)
        end
      end

      # Takes up a theme that changed since the last picture.
      def keep_up
        theme = Theme.for(@motion)
        take(theme) unless theme.equal?(@theme)
      end

      # What a frame needs again and again is made once for each theme. A stone
      # or a ruby of another make keeps its own colours.
      def take(theme)
        @theme = theme
        @stone = @given_stone.equal?(GemIcon::SMALL) ? themed_stone : @given_stone
        @ruby = @given_ruby.equal?(GemIcon::RUBY) ? themed_ruby : @given_ruby
        @wheel = wheel
        @glow_style = glow_style
        @fade = Ratatui::Tachyonfx::FadeTo.new(Theme::GLOW.fetch(@theme.ground).fetch(1),
                                               duration_ms: (GLOW_SECONDS * 1000).to_i)
        @quiet = quiet_styles
        @gems = {} #: Hash[[Symbol, Integer?], Array[Ratatui::Span]]
        @working_gems = Array.new(GEM_STEPS) #: Array[Array[Ratatui::Span]?]
        @stones = {} #: Hash[[Symbol, Integer?], Ratatui::Span]
        @running_stones = Array.new(STONE_STEPS) #: Array[Ratatui::Span?]
        @quiet_markers = {} #: Hash[Symbol, Array[Ratatui::Span]]
        @running_markers = {} #: Hash[Ratatui::Span, Array[Ratatui::Span]]
        @letter_span_rows = Array.new(@wheel.size) { {} } #: Array[Hash[String, Ratatui::Span]]
        @letter_span_count = 0 #: Integer
        @wave_frames = {} #: Hash[[String, Integer], Array[Ratatui::Span]]
        @quiet_phrase_key = nil #: [Symbol, String]?
        @quiet_phrase_spans = [] #: Array[Ratatui::Span]
        @note_key = nil #: String?
        @note_spans = [] #: Array[Ratatui::Span]
        @note_phase = nil #: Symbol?
        @note_counted = nil #: bool?
        @note_key_arg = nil #: String?
        @note_whole = nil #: Integer?
        @last_frame_icon = nil #: Array[Ratatui::Span]?
        @last_frame_phrase = nil #: Array[Ratatui::Span]?
        @last_frame_note = nil #: Array[Ratatui::Span]?
        @last_frame = [] #: Array[Ratatui::Span]
        # Cache of optional tachyonfx Effect instances.
      end

      def themed_stone
        ground = @theme.ground
        GemIcon::SMALL.with(**Theme::STONE.fetch(ground),
                            colors: { done: Theme::SUCCESS.fetch(ground), failed: Theme::WARNING.fetch(ground) },
                            plain_colors: Theme::STONE_PLAIN.transform_values { |colour| @theme.plain(colour) })
      end

      def themed_ruby
        GemIcon::RUBY.with(plain_colors: Theme::CUT_PLAIN.transform_values { |colour| @theme.plain(colour) })
      end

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

      def glow_style
        bold = Ratatui::Style.new.add_modifier(:bold)
        @motion.truecolor? ? bold.fg(GemIcon.rgb(Theme::GLOW.fetch(@theme.ground).fetch(0))) : bold
      end

      # How the word of a state looks that does not move.
      def quiet_styles
        plain = Ratatui::Style.new
        { working: plain, waiting: plain, running: @theme.fetch(:word_running), done: @theme.fetch(:word_done),
          failed: @theme.fetch(:word_failed) }
      end

      def gem(phase, at)
        keep_up
        period = @ruby.period
        if at && phase == :working
          step = ((at % period) / period * GEM_STEPS).round % GEM_STEPS
          cached = @working_gems[step]
          return cached if cached

          return @working_gems[step] = GemIcon.spans(phase, at: step * period / GEM_STEPS,
                                                            truecolor: @motion.truecolor?, ruby: @ruby)
        end
        @gems[[phase, nil]] ||= GemIcon.spans(phase, at: nil, truecolor: @motion.truecolor?, ruby: @ruby)
      end

      # The stone of a call that began at +began+, as it stands at +at+. Its
      # place in the cycle comes from when it began.
      def small(state, at, began)
        keep_up
        period = @stone.period
        if state == :running && at && began
          seconds = at - began + ((began * @stone.scatter % 1.0) * period)
          step = ((seconds % period) / period * STONE_STEPS).round % STONE_STEPS
          cached = @running_stones[step]
          return cached if cached

          return @running_stones[step] = stone_at(state, step)
        end
        @stones[[state, nil]] ||= stone_at(state, nil)
      end

      # A still stone of the theme is styled by its role, so that one that is
      # kept in the conversation changes with the theme.
      def stone_at(state, step)
        if !step && @given_stone.equal?(GemIcon::SMALL)
          return Ratatui::Span.styled(@stone.symbol, @theme.fetch(:"mark_#{state}"))
        end

        at = step && (step * @stone.period / STONE_STEPS)
        GemIcon.small(state, at: at, truecolor: @motion.truecolor?, stone: @stone)
      end

      def phrase(activity, at)
        keep_up
        before = activity.before
        age = at - activity.changed
        words = activity.phrase
        if moves? && before && age < CHANGE_SECONDS
          return [Ratatui::Span.styled(before, DIM_STYLE)] if age < DIM_SECONDS

          share = (age - DIM_SECONDS) / (CHANGE_SECONDS - DIM_SECONDS)
          clusters = words.grapheme_clusters
          words = clusters.take((clusters.size * share).ceil).join
        end
        return waved(words, at - activity.since) if activity.phase == :working && moves?

        key = [activity.phase, words] #: [Symbol, String]
        return @quiet_phrase_spans if @quiet_phrase_key == key

        @quiet_phrase_key = key
        @quiet_phrase_spans = [Ratatui::Span.styled(words, @quiet.fetch(activity.phase))].freeze
      end

      # The time the work has taken and the key that stops it.
      def note(activity, at, timed)
        phase = activity.phase
        counted = timed
        # Another key than that of the words on their way out waits for the new
        # ones.
        key = activity.key unless activity.late && moves? && at - activity.changed < CHANGE_SECONDS
        whole = case phase
                when :working then counted ? [((at - activity.since).to_f), 0.0].max.to_i : nil
                when :done then [((activity.changed - activity.since).to_f), 0.0].max.to_i
                else nil
                end
        if phase == @note_phase && counted == @note_counted && key == @note_key_arg && whole == @note_whole
          return @note_spans
        end

        @note_phase = phase
        @note_counted = counted
        @note_key_arg = key
        @note_whole = whole
        said = case phase
               when :working then [(elapsed(at - activity.since) if counted), key].compact.join(" · ")
               when :done then elapsed(activity.changed - activity.since)
               else ""
               end
        if said.empty?
          @note_key = ""
          return @note_spans = []
        end

        said = "· #{said}" if phase == :working && !counted
        return @note_spans if said == @note_key

        @note_key = said
        @note_spans = [Ratatui::Span.styled(" #{said}", STYLES.fetch(:dim))].freeze
      end

      def self.format_duration(seconds, precise: false)
        return nil unless seconds

        value = [seconds.to_f, 0.0].max.to_f
        if precise && value < 10.0
          rounded = value.round(1)
          return "#{rounded.to_i}s" if (rounded * 10).round % 10 == 0

          return format("%.1fs", rounded)
        end

        whole = precise ? value.round : value.to_i
        return "#{whole}s" if whole < 60

        format("%<minutes>dm %<seconds>02ds", minutes: whole / 60, seconds: whole % 60)
      end

      def elapsed(seconds) = self.class.format_duration(seconds, precise: false).to_s

      # +text+ with a colour for each character, +seconds+ into the work.
      def waved(text, seconds)
        turn = seconds / @wave.period
        size = @wheel.size
        shift = (turn * size).round % size
        frame_key = [text, shift] #: [String, Integer]
        cached_frame = @wave_frames[frame_key]
        return cached_frame if cached_frame

        @wave_frames.clear if @wave_frames.size >= WAVE_FRAME_CACHE_LIMIT
        @wave_frames[frame_key] = letters(text).map do |letter, column|
          share = ((column - @wave.first).fdiv(@wave.travel) - shift.fdiv(size)) % 1.0
          idx = (share * size).round % size
          row = @letter_span_rows.fetch(idx)
          cached = row[letter]
          next cached if cached

          if @letter_span_count >= LETTER_SPAN_CACHE_LIMIT
            @letter_span_rows.each(&:clear)
            @letter_span_count = 0
          end
          @letter_span_count += 1
          row[letter] = Ratatui::Span.styled(letter, @wheel.fetch(idx))
        end.freeze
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

        ground = @theme.ground
        colour = GemIcon.rgb((state == :failed ? Theme::WARNING : Theme::SUCCESS).fetch(ground))
        early ? style.fg(GemIcon.rgb(Theme::INK.fetch(ground))).bg(colour) : style.fg(colour)
      end

      # A plugin's words or icon stand beside these.
      public :phrase, :note
    end
  end
end
