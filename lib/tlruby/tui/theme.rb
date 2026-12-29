# frozen_string_literal: true

require_relative "../theme_name"

module TLRuby
  module TUI
    # Every colour of the screen. What is written by name takes its style from
    # the current set by its role; what is drawn from parts takes them from here.
    # The terminal's own ground is never painted over, but for the band of what
    # the user said. Ratatui is required by whoever draws with these.
    module Theme
      # The theme asked for: its name, the settings file a choice is saved in,
      # nil for none, and +flag+ when it is for this run alone.
      Choice = Data.define(:name, :file, :flag)

      class Choice
        # @dynamic name, file, flag
        def initialize(name: ThemeName::DEFAULT, file: nil, flag: false) = super
      end

      # The wine red of the logo and the ruby, from its shadow to its highlight,
      # and the shades a stone has when it is done, has failed or waits.
      WINE = [[0.0, [38, 4, 16]], [0.25, [62, 4, 20]], [0.5, [102, 8, 32]], [0.72, [146, 18, 48]],
              [0.88, [204, 74, 96]], [1.0, [248, 184, 192]]].freeze #: GemIcon::shades
      GREEN = [[0.0, [0, 46, 22]], [0.25, [6, 122, 44]], [0.5, [18, 205, 68]], [0.72, [72, 255, 114]],
               [0.88, [170, 255, 202]], [1.0, [246, 255, 255]]].freeze #: GemIcon::shades
      ORANGE = [[0.0, [46, 25, 20]], [0.25, [122, 67, 20]], [0.5, [205, 113, 20]], [0.72, [255, 140, 20]],
                [1.0, [255, 140, 20]]].freeze #: GemIcon::shades
      STONE_GREY = [[0.0, [15, 15, 15]], [0.25, [39, 39, 39]], [0.5, [67, 67, 67]], [0.72, [100, 100, 100]],
                    [0.88, [142, 142, 142]], [1.0, [174, 174, 174]]].freeze #: GemIcon::shades

      # The colours below are by ground: :dark, :light, or nil for one that is
      # not known, where they read on black as on white.
      SUCCESS = { nil => [18, 150, 102], dark: [18, 152, 102], light: [0, 110, 75] }.freeze
      WARNING = { nil => [196, 122, 10], dark: [196, 122, 10], light: [142, 86, 0] }.freeze
      # What a stone is whitened towards while the word beside it flashes.
      FLASH_WHITE = [255, 255, 255].freeze
      # The word of a call that just ended, on its flash of colour.
      INK = { nil => [16, 16, 16], dark: [16, 16, 16], light: [255, 255, 255] }.freeze
      # The newest characters of an answer: at first, and as they fade.
      GLOW = { nil => [[232, 92, 122], [185, 115, 130]], dark: [[232, 92, 122], [185, 115, 130]],
               light: [[176, 32, 72], [133, 61, 81]] }.freeze
      # The colours that run through the words of the work.
      WAVE = { nil => [[230, 90, 158], [255, 36, 134], [230, 30, 50], [190, 102, 110]].freeze,
               dark: [[255, 222, 230], [240, 100, 140], [252, 58, 96]].freeze,
               light: [[218, 18, 106], [196, 16, 20], [96, 6, 34]].freeze }.freeze
      # The small stone of a tool call while it runs: dim to bright, its flare
      # and at rest.
      STONE = { nil => { dim: [150, 28, 58], bright: [214, 92, 114], flare: [240, 112, 140], still: [176, 48, 78] },
                dark: { dim: [150, 28, 58], bright: [214, 92, 114], flare: [240, 112, 140], still: [190, 52, 84] },
                light: { dim: [120, 16, 42], bright: [176, 48, 78], flare: [200, 60, 90], still: [146, 18, 48] } }
              .freeze #: Hash[Symbol?, { dim: Array[Integer], bright: Array[Integer], flare: Array[Integer], still: Array[Integer] }]
      # The levels of the art's colours its name is drawn in, from top to bottom.
      NAME_LEVELS = { dark: [0.95, 0.94, 0.93, 0.92, 0.91].freeze, light: [0.72, 0.68, 0.64, 0.6, 0.56].freeze,
                      nil => [0.91, 0.9, 0.89, 0.88, 0.87].freeze }.freeze
      # The colour of the logo's name without 24 bit colour.
      LETTERS = :red
      # The one letter that stands for the ruby and the stone without 24 bit
      # colour, by the state they show.
      CUT_PLAIN = { working: :red, done: :green, failed: :yellow, waiting: :dark_gray }.freeze
      STONE_PLAIN = { running: :red, done: :green, failed: :yellow }.freeze
      # The input box while it holds a shell line, the one the model is told and
      # the private one: ruby wine tones in 24 bits and out of 256.
      SHELL = { dark: { shell: [[236, 126, 152], 211], private_shell: [[206, 132, 152], 174] },
                light: { shell: [[138, 16, 48], 89], private_shell: [[116, 38, 60], 89] },
                nil => { shell: [[214, 92, 114], 168], private_shell: [[176, 86, 110], 132] } }
              .freeze #: Hash[Symbol?, Hash[Symbol, [Array[Integer], Integer]]]
      # The same by name on sixteen colours and a light ground.
      SHELL_NAMED = { shell: :magenta, private_shell: :red }.freeze

      # What differs on a light ground: the number among the 256 colours, and
      # the name among the sixteen. Yellow is not read on white.
      LIGHT = { heading: [94, :magenta], bullet: [24, :blue], code: [22, :green], inline: [24, :blue],
                output: [239, :dark_gray], note: [94, :magenta], dim: [241, :dark_gray],
                thinking: [241, :dark_gray], error: [124, :red], user_bar: [88, :red], selected: [24, :blue],
                match: [94, :magenta], button: [241, :dark_gray], copied: [22, :green], strike: [241, :dark_gray] }
              .freeze #: Hash[Symbol, [Integer, Symbol]]
      # The one letters and the marks on a light ground, out of 256.
      LIGHT_PLAIN = { red: 88, green: 29, yellow: 94, dark_gray: 241 }.freeze
      LIGHT_NAMED = { red: :red, green: :green, yellow: :magenta, dark_gray: :dark_gray }.freeze
      # Words in the band of what the user said, where the theme is not the one
      # of the terminal: out of 256 and by name.
      BAND = { light: [235, :black], dark: [255, :white] }.freeze #: Hash[Symbol, [Integer, Symbol]]

      # The roles of the ruby's colours, for plugins to name in their runs as
      # they name the others: :body, the theme's own tint for words; :muted;
      # :accent; :ruby; :added and :removed lines, with :added_word and
      # :removed_word for what changed in one; :warning; and :track, the
      # part of a bar that is not filled. nil is the terminal's own colour. On
      # sixteen colours they have none, but the weight of a strong one. With
      # them go :strong, bold and no colour, and those below.
      TONES = {
        dark: { body: [0xD8, 0xCC, 0xD0], muted: [0x8D, 0x83, 0x87], accent: [0xF8, 0xB8, 0xC0],
                ruby: [0xD3, 0x62, 0x75], added: [0x6C, 0xB8, 0x8C], removed: [0xD3, 0x62, 0x75],
                warning: [0xE8, 0xA8, 0x48], track: [0x4A, 0x40, 0x44] },
        light: { body: [0x2A, 0x1A, 0x1E], muted: [0x62, 0x55, 0x59], accent: [0x8A, 0x10, 0x30],
                 ruby: [0xA8, 0x24, 0x3F], added: [0x00, 0x5F, 0x3A], removed: [0xA8, 0x24, 0x3F],
                 warning: [0x87, 0x50, 0x00], track: [0xD8, 0xCC, 0xD0] },
        nil => { body: nil, muted: [0x76, 0x76, 0x76], accent: [0xAF, 0x5F, 0x5F], ruby: [0xAF, 0x5F, 0x5F],
                 added: [0x00, 0x87, 0x5F], removed: [0xAF, 0x5F, 0x5F], warning: nil, track: [0x80, 0x80, 0x80] }
      }.freeze #: Hash[Symbol?, Hash[Symbol, Array[Integer]?]]
      # Those of TONES that a strong role, such as :ruby_strong, has in bold.
      STRONG = %i[accent ruby warning].freeze
      # The roles :ribbon_1 to :ribbon_4, blocks side by side, each as [words,
      # ground]. An unknown ground takes the dark ones, which bring their own.
      DARK_RIBBON = [[[0xFF, 0xE8, 0xEC], [0x92, 0x12, 0x30]], [[0xF8, 0xB8, 0xC0], [0x66, 0x08, 0x20]],
                     [[0xF8, 0xB8, 0xC0], [0x3E, 0x04, 0x14]], [[0xF8, 0xB8, 0xC0], [0x26, 0x04, 0x10]]].freeze
      RIBBONS = { dark: DARK_RIBBON, nil => DARK_RIBBON,
                  light: [[[0x3E, 0x04, 0x14], [0xE8, 0xA0, 0xAC]], [[0x3E, 0x04, 0x14], [0xF0, 0xBC, 0xC4]],
                          [[0x3E, 0x04, 0x14], [0xF6, 0xD4, 0xDA]], [[0x3E, 0x04, 0x14], [0xFB, 0xE8, 0xEB]]] }
                .freeze #: Hash[Symbol?, Array[Array[Array[Integer]]]]
      # The role :alert, a block of what runs low, as [words, ground].
      ALERT = [[0x26, 0x10, 0x04], [0xE8, 0xA8, 0x48]].freeze
      # Warm ruby-tinted surfaces for user messages and tool blocks, replacing
      # cold gray bands with harmonized [words, ground] pairs.
      SURFACES = {
        user_dark: [[0xF4, 0xE4, 0xE8], [0x3A, 0x16, 0x22]],
        user_light: [[0x2A, 0x1A, 0x1E], [0xF4, 0xE2, 0xE7]],
        user_active_dark: [[0xFF, 0xF0, 0xE6], [0x5B, 0x18, 0x2E]],
        user_active_light: [[0x38, 0x0A, 0x18], [0xF8, 0xCE, 0xDB]],
        tool_dark: [[0xD8, 0xCC, 0xD0], [0x20, 0x14, 0x18]],
        tool_light: [[0x2A, 0x1A, 0x1E], [0xEA, 0xDC, 0xE0]]
      }.freeze #: Hash[Symbol, [Array[Integer], Array[Integer]]]
      # Interactive pills and highlights (search bar, selection, active match,
      # and bottom hints), each as [words, ground]. On sixteen colours they fall
      # back to reversed styling.
      DARK_PILLS = {
        bar: [[0xFA, 0xDC, 0xE2], [0x56, 0x12, 0x26]],
        marked: [[0xFF, 0xEC, 0xF0], [0x6E, 0x16, 0x30]],
        current: [[0xFF, 0xF5, 0xF8], [0xA8, 0x1E, 0x3C]],
        hint: [[0xFF, 0xE8, 0xEC], [0x66, 0x10, 0x28]],
        queued_badge: [[0xFA, 0xDF, 0xB8], [0x46, 0x2D, 0x12]],
        queued_next: [[0xE8, 0xD4, 0xDC], [0x36, 0x24, 0x2C]],
        shell_box: [[0xFC, 0xE6, 0xEC], [0x56, 0x12, 0x26]],
        private_shell_box: [[0xEC, 0xD4, 0xDC], [0x42, 0x12, 0x22]],
        shell_sigil: [[0xFF, 0xE6, 0x9A], [0x8B, 0x1E, 0x3F]],
        private_shell_sigil: [[0xF8, 0xD8, 0xE4], [0x6E, 0x1A, 0x38]]
      }.freeze
      PILLS = {
        dark: DARK_PILLS,
        nil => DARK_PILLS,
        light: {
          bar: [[0x3E, 0x04, 0x14], [0xF0, 0xCC, 0xD4]],
          marked: [[0x3E, 0x04, 0x14], [0xEB, 0xB8, 0xC4]],
          current: [[0xFF, 0xF5, 0xF7], [0xA8, 0x24, 0x3F]],
          hint: [[0xFF, 0xF5, 0xF7], [0x8A, 0x10, 0x30]],
          queued_badge: [[0x5C, 0x34, 0x00], [0xFA, 0xE8, 0xC8]],
          queued_next: [[0x4A, 0x2A, 0x36], [0xEE, 0xDF, 0xE5]],
          shell_box: [[0x3E, 0x04, 0x14], [0xF5, 0xD6, 0xDF]],
          private_shell_box: [[0x3E, 0x04, 0x14], [0xF0, 0xDC, 0xE2]],
          shell_sigil: [[0xFF, 0xF8, 0xFA], [0x9E, 0x1B, 0x42]],
          private_shell_sigil: [[0xFF, 0xF5, 0xF8], [0x74, 0x20, 0x40]]
        }
      }.freeze #: Hash[Symbol?, Hash[Symbol, [Array[Integer], Array[Integer]]]]
      BOLD_PILLS = %i[current hint queued_badge shell_sigil private_shell_sigil].freeze
      # Ruby wine shades for the ↓ Bottom pill, deepening with scroll height.
      DARK_BOTTOM_WINE = [
        [[0xF8, 0xB8, 0xC0], [0x38, 0x0E, 0x1A]],
        [[0xFA, 0xC8, 0xD0], [0x56, 0x0E, 0x22]],
        [[0xFF, 0xE0, 0xE6], [0x7C, 0x10, 0x2C]],
        [[0xFF, 0xEC, 0xF0], [0x9C, 0x14, 0x34]],
        [[0xFF, 0xF5, 0xF8], [0xBA, 0x18, 0x3E]]
      ].freeze
      BOTTOM_WINE = {
        dark: DARK_BOTTOM_WINE,
        nil => DARK_BOTTOM_WINE,
        light: [
          [[0x66, 0x08, 0x20], [0xFA, 0xE4, 0xE8]],
          [[0x5C, 0x06, 0x1C], [0xF0, 0xC0, 0xCA]],
          [[0xFF, 0xF0, 0xF4], [0xB0, 0x2A, 0x44]],
          [[0xFF, 0xF2, 0xF5], [0x8A, 0x12, 0x2E]],
          [[0xFF, 0xF8, 0xFA], [0x66, 0x08, 0x20]]
        ]
      }.freeze #: Hash[Symbol?, Array[Array[Array[Integer]]]]
      # The shades a bar runs along from left to right, for the roles
      # :ramp_AT_of_LAST, the colour AT steps of LAST along.
      RAMP = { dark: [[0x66, 0x08, 0x20], [0x92, 0x12, 0x30], [0xCC, 0x4A, 0x60], [0xF8, 0xB8, 0xC0]],
               light: [[0x66, 0x08, 0x20], [0x92, 0x12, 0x30], [0xB8, 0x34, 0x50], [0xCC, 0x4A, 0x60]],
               nil => [[0xAF, 0x5F, 0x5F], [0xD7, 0x5F, 0x87]] }.freeze #: Hash[Symbol?, Array[Array[Integer]]]
      RAMP_ROLE = /\Aramp_(\d{1,3})_of_(\d{1,3})\z/
      # The levels of red, green and blue in the cube of the 256 colours.
      LEVELS = [0, 95, 135, 175, 215, 255].freeze

      # The styles of one ground, depth of colour and terminal.
      class Set
        # @dynamic ground, roles
        attr_reader :ground, :roles

        # +depth+ is :truecolor, :indexed for 256 colours or :basic for
        # sixteen. +terminal+ is the ground of the terminal, nil when it is not
        # known.
        def initialize(ground, depth, terminal = nil)
          @ground = ground
          @depth = depth
          styles = base
          styles = styles.merge(lightened(styles)) if ground == :light
          styles = styles.merge(band(styles, terminal))
          @roles = styles.merge(marks(styles), shell, toned, surfaces).freeze
          @ramps = {} #: Hash[Symbol, Ratatui::Style]
        end

        def fetch(role) = @roles.fetch(role) { @ramps[role] ||= ramp(role) }

        def key?(role) = @roles.key?(role) || !share(role).nil?

        # The colour in +plain+ of a letter standing for a stone.
        def plain(colour)
          return colour unless @ground == :light

          @depth == :basic ? LIGHT_NAMED.fetch(colour) : Ratatui::Color.indexed(LIGHT_PLAIN.fetch(colour))
        end

        private

        def base
          plain = Ratatui::Style.new
          dim = plain.fg(:dark_gray)
          bold = plain.add_modifier(:bold)
          { text: plain,
            # What the user said: filled where the background is known, else
            # bold behind a bar.
            user_dark: plain.bg(Ratatui::Color.indexed(238)), user_light: plain.bg(Ratatui::Color.indexed(254)),
            user_active_dark: plain.bg(Ratatui::Color.indexed(88)), user_active_light: plain.bg(Ratatui::Color.indexed(224)),
            tool_dark: plain.bg(Ratatui::Color.indexed(235)), tool_light: plain.bg(Ratatui::Color.indexed(252)),
            user: bold, user_bar: plain.fg(Ratatui::Color.indexed(168)),
            thinking: dim.add_modifier(:italic),
            heading: bold.fg(:yellow),
            bullet: plain.fg(:cyan),
            code: plain.fg(:green), inline: plain.fg(:cyan),
            tool: bold, output: plain.fg(:gray),
            note: plain.fg(:yellow),
            dim: dim, error: plain.fg(:red),
            italic: plain.add_modifier(:italic),
            strike: dim.add_modifier(:crossed_out),
            # In a list: the item chosen and what the typed text matched.
            selected: bold.fg(:cyan), match: plain.fg(:yellow),
            # What is laid over the conversation.
            marked: plain.add_modifier(:reversed), found: plain.add_modifier(:underlined),
            current: bold.add_modifier(:reversed), hint: bold.add_modifier(:reversed),
            queued_badge: bold.add_modifier(:reversed), queued_next: plain.add_modifier(:reversed),
            shell_box: plain, private_shell_box: plain,
            shell_sigil: bold, private_shell_sigil: bold,
            button: dim, copied: plain.fg(:green), bar: plain.add_modifier(:reversed) }
        end

        def lightened(styles)
          LIGHT.to_h do |role, (number, name)|
            colour = @depth == :basic ? name : Ratatui::Color.indexed(number)
            [role, styles.fetch(role).fg(colour)]
          end
        end

        # A band in the other ground's colour carries words of its own.
        def band(styles, terminal)
          ground = @ground
          return {} unless ground && terminal && ground != terminal

          number, name = BAND.fetch(ground)
          role = :"user_#{ground}"
          { role => styles.fetch(role).fg(@depth == :basic ? name : Ratatui::Color.indexed(number)) }
        end

        # The marks of calls, which are kept in the conversation by their role.
        def marks(styles)
          { mark_running: running, mark_done: finished(SUCCESS, :done), mark_failed: finished(WARNING, :failed),
            word_running: pill_word(WARNING, :yellow), word_done: pill_word(SUCCESS, :green),
            word_failed: word(WARNING, styles.fetch(:error)) }
        end

        def pill_word(colours, fallback_bg)
          fg = @depth == :truecolor ? rgb(INK.fetch(@ground)) : (@ground == :light ? :white : :black)
          bg = @depth == :truecolor ? rgb(colours.fetch(@ground)) : plain(fallback_bg)
          Ratatui::Style.new.fg(fg).bg(bg)
        end

        def running
          return Ratatui::Style.new.fg(rgb(STONE.fetch(@ground).fetch(:still))) if @depth == :truecolor

          Ratatui::Style.new.fg(plain(STONE_PLAIN.fetch(:running)))
        end

        def finished(colours, state)
          return Ratatui::Style.new.fg(rgb(colours.fetch(@ground))) if @depth == :truecolor

          Ratatui::Style.new.fg(plain(STONE_PLAIN.fetch(state)))
        end

        def word(colours, without)
          return Ratatui::Style.new.fg(rgb(colours.fetch(@ground))) if @depth == :truecolor

          without
        end

        def shell
          SHELL.fetch(@ground).to_h do |role, (parts, number)|
            [role, Ratatui::Style.new.fg(shell_colour(role, parts, number))]
          end
        end

        def shell_colour(role, parts, number)
          return rgb(parts) if @depth == :truecolor
          return SHELL_NAMED.fetch(role) if @depth == :basic && @ground == :light

          Ratatui::Color.indexed(number)
        end

        def toned
          tones = TONES.fetch(@ground).transform_values { |parts| painted(parts) }
          strong = STRONG.to_h { |name| [:"#{name}_strong", tones.fetch(name).add_modifier(:bold)] }
          blocks = RIBBONS.fetch(@ground).each_with_index.to_h do |(front, back), at|
            [:"ribbon_#{at + 1}", painted(front, back)]
          end
          bottoms = BOTTOM_WINE.fetch(@ground).each_with_index.to_h do |(front, back), at|
            style = @depth == :basic ? Ratatui::Style.new.add_modifier(:reversed) : painted(front, back)
            style = style.add_modifier(:bold) if at >= 3
            [:"bottom_wine_#{at + 1}", style]
          end
          # The words that changed within an added or a removed line.
          words = %i[added removed].to_h { |name| [:"#{name}_word", tones.fetch(name).add_modifier(:reversed)] }
          tones.merge(strong, words, blocks, bottoms, alert: painted(ALERT.fetch(0), ALERT.fetch(1)),
                                      strong: Ratatui::Style.new.add_modifier(:bold))
        end

        def surfaces
          if @depth == :basic
            empty = {} #: Hash[Symbol, Ratatui::Style]
            return empty
          end

          bands = SURFACES.transform_values { |(front, back)| painted(front, back) }
          pills = PILLS.fetch(@ground).to_h do |role, (front, back)|
            style = painted(front, back)
            style = style.add_modifier(:bold) if BOLD_PILLS.include?(role)
            [role, style]
          end
          bands.merge(pills)
        end

        # Words of +front+ on +back+, each [red, green, blue] or nil for the
        # terminal's own.
        def painted(front, back = nil)
          made = Ratatui::Style.new
          return made if @depth == :basic

          made = made.fg(at_depth(front)) if front
          made = made.bg(at_depth(back)) if back
          made
        end

        def at_depth(parts) = @depth == :indexed ? Ratatui::Color.indexed(Theme.nearest(parts)) : rgb(parts)

        # How far along the ramp +role+ is, nil for any other role.
        def share(role)
          at, last = RAMP_ROLE.match(role.to_s)&.captures&.map(&:to_i) if role.is_a?(Symbol)
          at.fdiv(last) if at && last && last.positive? && at <= last
        end

        def ramp(role)
          along = share(role) or raise KeyError, "the theme has no role #{role.inspect}"
          shades = RAMP.fetch(@ground)
          place = along * (shades.size - 1)
          low = place.floor.clamp(0, shades.size - 2).to_i
          part = place - low
          mixed = shades.fetch(low).zip(shades.fetch(low + 1)).map do |from, to|
            (from + ((to.to_i - from) * part)).round
          end
          painted(mixed)
        end

        def rgb(parts) = Ratatui::Color.rgb(parts.fetch(0), parts.fetch(1), parts.fetch(2))
      end

      @sets = {} #: Hash[[Symbol?, Symbol, Symbol?], Set]
      @current = nil #: Set?

      class << self
        # The number among the 256 colours that is nearest to +parts+. The
        # first sixteen are left out: each terminal has its own.
        def nearest(parts)
          cube = parts.map { |part| LEVELS.each_index.min_by { (LEVELS.fetch(_1) - part).abs }.to_i }
          # The grey ramp goes from 8 in steps of 10, against the mean of three.
          total = parts.sum #: Integer
          step = (total - 9).div(30).clamp(0, 23).to_i
          grey = Array.new(3, 8 + (10 * step)) #: Array[Integer]
          near = cube.map { LEVELS.fetch(_1) }
          return 232 + step if distance(parts, grey) < distance(parts, near)

          16 + (36 * cube.fetch(0)) + (6 * cube.fetch(1)) + cube.fetch(2)
        end

        # The set for that ground, depth and terminal; the same one each time.
        def of(ground, depth, terminal = nil) = @sets[[ground, depth, terminal]] ||= Set.new(ground, depth, terminal)

        # The set of the screen +motion+ draws.
        def for(motion) = of(motion.background, motion.depth, motion.terminal)

        # The set whose styles are written by name from now on.
        def use(set)
          @current = set
        end

        def current = @current || of(nil, :truecolor)

        def fetch(role) = current.fetch(role)

        def key?(role) = current.key?(role)

        # The colours of words that no role names, on +ground+.
        def text_colours(ground)
          { wave: WAVE.fetch(ground), glow: GLOW.fetch(ground),
            marks: [SUCCESS.fetch(ground), WARNING.fetch(ground)],
            shell: SHELL.fetch(ground).values.map(&:first) }
        end

        # The colour of the stone of a call at rest, which is a mark and no word.
        def mark_colours(ground) = [STONE.fetch(ground).fetch(:still)]

        private

        def distance(one, two) = one.zip(two).sum { |a, b| (a - b.to_i)**2 }
      end
    end

    # The styles of the current theme, by role. These are the names of styles
    # that lines of the screen, and plugins, are written with.
    STYLES = Theme
  end
end
