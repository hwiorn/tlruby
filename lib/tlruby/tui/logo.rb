# frozen_string_literal: true

require "ratatui"
require_relative "gem_art"
require_relative "gem_icon"
require_relative "theme"
require_relative "transcript"

module TLRuby
  module TUI
    # The banner at the top of a new conversation: a large cut ruby in half
    # blocks beside the name, the version, the model and the folder. A glint
    # crosses the ruby every few seconds. The picture depends on nothing but
    # what is passed in, the times too.
    module Logo
      # The empty cells left of the stone and between it and the words.
      MARGIN = 2
      GAP = 3
      # Below this many columns, or without room for the stone, one line is shown.
      WIDE_COLUMNS = 60
      # The rows a screen keeps free beside the banner's own, for the blank rows
      # around it, the input box, the status row and what the run says.
      SPARE_ROWS = 9
      # A glint sets out this often and takes this long to cross.
      PERIOD = 3.0
      PASS_SECONDS = GemIcon::RUBY.period
      # No glint sets out this long after the last key or message.
      REST_SECONDS = 60.0
      # The glint is a slanting band. Its place is the column, from -1 at the
      # left of the grid to 1 at the right, plus GLINT_SLANT of the depth, from
      # 0 at the top to DEPTH at the bottom. It starts and ends off any stone.
      DEPTH = 1.62
      GLINT_SLANT = 0.55
      GLINT_FROM = -1.4
      GLINT_TO = 2.3
      GLINT_WIDTH = 0.17
      GLINT_LIGHT = 0.55
      # What stands for a cell of stone without 24 bit colour: the first shade
      # whose level its light does not pass.
      PLAIN_SHADES = [[0.27, "░"], [0.42, "▒"], [0.55, "▓"], [1.0, "█"]].freeze #: Array[[Float, String]]
      # The most spans of the stone that are kept, many times what a gem of
      # the largest size brings in a pass.
      KEPT_SPANS = 20_000
      @spans = {} #: Hash[[String, Array[Integer]?, Array[Integer]?, Integer], Ratatui::Span]
      # The name in half cells, two rows of this to a row of the screen.
      LETTERS = [
        "    #           #        ",
        " #  #           #        ",
        "### # # ## #  # ###  #  #",
        " #  # ##   #  # #  # #  #",
        " #  # #    #  # #  # #  #",
        " #  # #    #  # #  # #  #",
        " ## # #     ### ###   ###",
        "                        #",
        "                      ## ",
        "                         "
      ].freeze
      # The half block for an upper and a lower half of LETTERS.
      BLOCKS = { "##" => "█", "# " => "▀", " #" => "▄", "  " => " " }.freeze
      # Six bits of light to a character of TABLE, "." where there is no stone.
      DIGITS = [*"0".."9", *"A".."Z", *"a".."z", "+", "/"].join.freeze
      # The wine ruby, made by script/gem-table.
      TABLE = %w[
        .....dssssssoWPPPPPPE.....
        ....YYrssssqhhTPPPPOAA....
        ....YYnsssrhhhgSPPPMAA....
        ...YYYissrjhhhhdRPPIAAA...
        ..YYYYdsslhhhhhhaPPEAAAA..
        .YYYYYZsnhhhhhhhhXPBAAAAA.
        YYYYYYYlhhhhhhhhhhRAAAAAAA
        EEEEEEEOVVVVVTTTTTQLLLLLLL
        .EEEEEEGVVVVVTTTTTMLLLLLL.
        ..EEEEEESVVVVTTTTSLLLLLL..
        ...EEEEELVVVVTTTTOLLLLL...
        ....EEEEFVVVVTTTTMLLLL....
        .....EEEEPVVVTTTQLLLL.....
        ......EEEIVVVTTTNLLL......
        ......EEEETVVTTSLLLL......
        .......EEENVVTTPLLL.......
        ........EEGVVTTMLL........
        .........EEQVTRLL.........
        ..........ELVTOL..........
        ...........EUTL...........
        ............OQ............
        ..........................
      ].freeze
      RUBY = GemArt.new(
        grid: TABLE.map { |row| row.each_char.map { |digit| DIGITS.index(digit)&.fdiv(DIGITS.size - 1) } },
        palette: Theme::WINE[0...-1],
        highlight: Theme::WINE.fetch(-1).fetch(1)
      )

      # The banner as the first entry of a new conversation. Its light passes
      # until the first message is sent.
      class Banner < Transcript::Entry
        # The pictures of one pass, one for each frame of it.
        STEPS = 32
        # A slow band of light needs no more pictures a second than these, and
        # fewer keep the program near idle while it passes.
        STEP_SECONDS = PASS_SECONDS / STEPS

        # The rows of the screen, which say whether the stone has room.
        # @dynamic height=, plugins=
        attr_writer :height
        # Who draws the banner and adds rows under it for plugins, or nil.
        attr_writer :plugins

        # +at+ is when the screen opened.
        def initialize(motion:, version:, model:, folder:, at:)
          @motion = motion
          @version = version
          @model = model
          @folder = folder
          @since = @keyed = at
          @sent = @crowded = @shown = false
          @height = 0
          @plugins = nil
          super()
        end

        def sent? = @sent

        def sent
          @sent = true
        end

        # A key at +at+ sets the light off again after it rested.
        def key(at)
          @since = Logo.woken(at: at, since: @since, keyed: @keyed)
          @keyed = at
        end

        # The time of the next picture that differs from the one at +at+, nil
        # when nothing moves or the banner is not on the screen.
        def due(at)
          Logo.due(motion: @motion, at: at, since: @since, keyed: @keyed) if @shown && !@sent
        end

        def forget
          super
          @shown = false
          @pictures = {} #: Hash[Array[Integer | Symbol | bool | nil], Array[Ratatui::Line]]
        end

        # +count+ rows are left for it. Before the first message one line stands
        # in where the stone would not leave what follows on the screen; after
        # it the banner scrolls away as it was.
        def last(width, count, at = nil)
          @crowded = count < Logo.tall(RUBY) + 1 unless @sent
          @shown = true
          rows = picture(width, (at unless @sent))
          plugins = @plugins
          return rows.last(count) unless plugins

          [*rows, *plugins.plugin_banner_rows(width)].last(count)
        end

        private

        # The rows at +at+, each made once: a glint is the same every time it
        # passes, one picture for each frame of it, and between passes the
        # banner stands still.
        def picture(width, at)
          into = (Logo.passing(at, @since, @keyed) if at && due(at) == at)
          step = (into / STEP_SECONDS).floor if into
          key = [width, @height, @crowded, @motion.background, step]
          @pictures[key] ||= rows_at(width, (at - into + (step * STEP_SECONDS) if at && into && step))
        end

        # The entry that follows brings its own empty row.
        def rows_at(width, at)
          drawn = @plugins&.plugin_banner(at: at, text: @folder, width: width, height: @height, began: @since,
                                          model: @model, version: @version)
          return drawn if drawn

          rows = Logo.rows(width: width, height: @height, motion: @motion, version: @version, model: @model,
                           folder: @folder, at: at, since: @since, keyed: @keyed, compact: @crowded)
          rows.size > 1 ? rows.take(rows.size - 1) : rows
        end
      end

      # The rows of the wide form of +art+, without the empty ones around it.
      def self.tall(art) = [(art.rows + 1) / 2, (LETTERS.size / 2) + 4].max.to_i

      # The rows of the banner for a screen of +width+ by +height+. +at+ is the
      # time now, nil for the still picture, as after the first message; +since+
      # when the screen opened, or what #woken gave; +keyed+ when a key was last
      # pressed. +art+ is the gem to draw, and +compact+ asks for the one line.
      def self.rows(width:, height:, motion:, version:, model:, folder:, at: nil, since: 0.0, keyed: since, art: RUBY,
                    compact: false)
        into = (passing(at, since, keyed) if at && moves?(motion))
        words = clean_words(version, model, folder)
        beside = art.columns + MARGIN + GAP + LETTERS.fetch(0).size
        if !compact && width >= [WIDE_COLUMNS, beside].max.to_i && height >= tall(art) + SPARE_ROWS
          large(art, into, motion, words, width)
        else
          [small(into, motion.truecolor?, words, width)]
        end
      end

      @last_raw_words = nil #: [String, String, String]?
      @last_clean_words = nil #: Array[String]?

      def self.clean_words(version, model, folder)
        raw = @last_raw_words
        cleaned = @last_clean_words
        if raw && cleaned && raw[0] == version && raw[1] == model && raw[2] == folder
          return cleaned
        end

        @last_raw_words = [version, model, folder]
        @last_clean_words = [version, model, folder].map { |text| TUI.clean(text).tr("\n", " ") }.freeze
      end

      # The time of the next picture that differs from the one at +at+: +at+
      # itself while a glint crosses, and nil when nothing moves before a key.
      def self.due(motion:, at:, since:, keyed:)
        return unless at && moves?(motion)

        passing(at, since, keyed) ? at : following(at, since, keyed)
      end

      # The +since+ to go on with after a key at +at+, +keyed+ being the key
      # before it: the same while glints still pass, and +at+ once they rested,
      # so that they set out again from the left.
      def self.woken(at:, since:, keyed:) = passing(at, since, keyed) || following(at, since, keyed) ? since : at

      def self.moves?(motion) = motion.moves? && motion.truecolor?

      # The seconds into the glint that crosses at +at+, if one does.
      def self.passing(at, since, keyed)
        start = since + (((at - since) / PERIOD).floor * PERIOD)
        into = at - start
        into if into < PASS_SECONDS && start - keyed < REST_SECONDS
      end

      # When the glint after +at+ sets out, if one does.
      def self.following(at, since, keyed)
        start = since + ((((at - since) / PERIOD).floor + 1) * PERIOD)
        start if start - keyed < REST_SECONDS
      end

      def self.large(art, into, motion, words, width)
        truecolor = motion.truecolor?
        version, model, folder = words
        room = width - MARGIN - art.columns - GAP
        dim = STYLES.fetch(:dim)
        nothing = [] #: row
        beside = [*wordmark(art, truecolor, motion.background), nothing,
                  *[version, model, ending(folder.to_s, room)].map { |text| [Ratatui::Span.styled(text.to_s, dim)] }]
        beside = beside.map { |spans| cut(spans, room) }
        stone = stone(art, into, truecolor)
        height = [stone.size, beside.size].max.to_i
        pairs = centred(stone, height, [Ratatui::Span.raw(" " * art.columns)]).zip(centred(beside, height, nothing))
        rows = pairs.map do |left, right|
          spans = [Ratatui::Span.raw(" " * MARGIN), *left]
          after = right.to_a
          spans.push(Ratatui::Span.raw(" " * GAP), *after) unless after.empty?
          Ratatui::Line.new(spans)
        end
        [Ratatui::Line.new([]), *rows, Ratatui::Line.new([])]
      end

      SMALL_NAME = Ratatui::Span.styled(" tlruby", Ratatui::Style.new.add_modifier(:bold)).freeze
      SMALL_NAME_WIDTH = SMALL_NAME.width
      MAX_SMALL_RESTS = 16
      @small_rests = {} #: Hash[[Array[String], Integer, Integer], Ratatui::Span]

      # The one line of a screen that has no room for the stone.
      def self.small(into, truecolor, words, width)
        version, model, folder = words
        icon = GemIcon.spans(:working, at: into, truecolor: truecolor)
        icon_width = icon.sum(&:width)
        rest_key = [words, width, icon_width] #: [Array[String], Integer, Integer]
        rest = @small_rests[rest_key] ||= begin
          @small_rests.clear if @small_rests.size >= MAX_SMALL_RESTS
          before = " #{version} · #{model} · "
          room = width - icon_width - SMALL_NAME_WIDTH - cells(before)
          Ratatui::Span.styled("#{before}#{ending(folder.to_s, room)}", STYLES.fetch(:dim))
        end
        Ratatui::Line.new(cut([*icon, SMALL_NAME, rest], width))
      end

      # +rows+ in the middle of +height+ rows.
      def self.centred(rows, height, blank)
        above = (height - rows.size) / 2
        Array.new(above) { blank } + rows + Array.new(height - rows.size - above) { blank }
      end

      # The rows of the gem, each as wide as its grid. The gem is asked once a
      # row, not once a cell.
      def self.stone(art, into, truecolor)
        centre = (GLINT_FROM + ((GLINT_TO - GLINT_FROM) * into / PASS_SECONDS) if into)
        columns = art.columns
        height = art.rows
        empty_lower = Array.new(columns).freeze #: Array[Float?]
        art.grid.each_slice(2).with_index.map do |(top, bottom), row|
          upper = lit(top.to_a, row * 2, columns, height, centre)
          lower = lit(bottom || empty_lower, (row * 2) + 1, columns, height, centre)
          truecolor ? painted(art.colors(upper), art.colors(lower)) : runs(carved(upper, lower))
        end
      end

      # The light of row +y+ of a grid of +columns+ by +height+ half cells with
      # the glint at +centre+ on it.
      def self.lit(values, y, columns, height, centre)
        return values unless centre

        slant = (y + 0.5) / height * DEPTH * GLINT_SLANT
        # Where a cell is further from the glint than this it gets no light
        # that would show, and only the columns about the glint are gone over.
        reach = GLINT_WIDTH * 3
        middle = ((centre - slant + 1) * columns / 2) - 0.5
        half = reach * columns / 2
        glinting = values.dup
        [(middle - half).floor, 0].max.to_i.upto([(middle + half).ceil, columns - 1].min.to_i) do |x|
          value = values[x] or next

          off = ((x + 0.5) / columns * 2) - 1 + slant - centre
          glinting[x] = value + (GLINT_LIGHT * Math.exp(-((off / GLINT_WIDTH)**2))) if off.abs < reach
        end
        glinting
      end

      # A row of the gem from the colours of the upper and the lower halves of
      # its cells. Cells that look the same, one after another, are one span.
      def self.painted(tops, bottoms)
        spans = [] #: Array[Ratatui::Span]
        from = 0
        1.upto(tops.size) do |x|
          top = tops[from]
          bottom = bottoms[from]
          next if x < tops.size && tops[x] == top && bottoms[x] == bottom

          spans << half_blocks(top, bottom, x - from)
          from = x
        end
        spans
      end

      def self.half_blocks(top, bottom, count)
        return span("▀", top, bottom, count) if top

        bottom ? span("▄", bottom, nil, count) : span(" ", nil, nil, count)
      end

      # The characters of the same without 24 bit colour, where shades of one
      # character show the facets, also on a terminal that shows no colour at
      # all. A cell that is stone in one half only is one shade sparser, which
      # softens the outline.
      def self.carved(tops, bottoms)
        tops.zip(bottoms).map do |top, bottom|
          next " " unless top || bottom

          light = [top, bottom].compact.sum / [top, bottom].compact.size
          place = PLAIN_SHADES.index { |level, _| light <= level } || (PLAIN_SHADES.size - 1)
          place = (place - 1).clamp(0, PLAIN_SHADES.size - 1) unless top && bottom
          PLAIN_SHADES.fetch(place).last.to_s
        end
      end

      # Characters that are the same, one after another, as one span.
      def self.runs(glyphs)
        glyphs.chunk_while { |one, two| one == two }.map { |same| span(same.fetch(0), nil, nil, same.size) }
      end

      # +count+ cells of +glyph+ in the colours +front+ and +back+; a shade with
      # no colour of its own takes the one of the letters. A span made is kept:
      # the glint brings the same cells back every few seconds, and a span costs
      # far more to make, and to collect, than to find.
      def self.span(glyph, front, back, count)
        @spans.clear if @spans.size >= KEPT_SPANS
        @spans[[glyph, front, back, count]] ||= begin
          style = Ratatui::Style.new
          style = style.fg(rgb(front)) if front
          style = style.bg(rgb(back)) if back
          style = style.fg(Ratatui::Color.named(Theme::LETTERS)) unless front || glyph == " "
          Ratatui::Span.styled(glyph * count, style)
        end
      end

      MAX_WORDMARKS = 32
      @wordmarks = {} #: Hash[[Integer, bool, Symbol?], Array[row]]

      # The name, in shades of the gem that read on the background.
      def self.wordmark(art, truecolor, background)
        key = [art.object_id, truecolor, background] #: [Integer, bool, Symbol?]
        cached = @wordmarks[key]
        return cached if cached

        @wordmarks.clear if @wordmarks.size >= MAX_WORDMARKS
        levels = Theme::NAME_LEVELS.fetch(background)
        @wordmarks[key] = LETTERS.each_slice(2).with_index.map do |(top, bottom), row|
          halves = top.to_s.chars.zip(bottom.to_s.chars)
          text = halves.map { |upper, lower| BLOCKS.fetch("#{upper}#{lower}") }.join
          color = truecolor ? rgb(art.color(levels.fetch(row))) : Ratatui::Color.named(Theme::LETTERS)
          [Ratatui::Span.styled(text, Ratatui::Style.new.fg(color))].freeze
        end.freeze
      end

      def self.rgb(parts) = Ratatui::Color.rgb(parts.fetch(0), parts.fetch(1), parts.fetch(2))

      # +spans+ in no more than +width+ cells, ending in "…" when they were cut.
      def self.cut(spans, width)
        return spans if spans.sum(&:width) <= width

        room = width - 1
        kept = [] #: Array[Ratatui::Span]
        spans.each do |span|
          text = head(span.content.grapheme_clusters, room).join
          kept << Ratatui::Span.styled(text, span.style) unless text.empty?
          # Nothing follows a span that did not fit whole.
          room = text == span.content ? room - cells(text) : 0
        end
        kept << Ratatui::Span.styled("…", STYLES.fetch(:dim)) if width.positive?
        kept
      end

      # The end of +text+ in no more than +room+ cells: of a folder's path the
      # last names say the most.
      def self.ending(text, room)
        return text if cells(text) <= room

        "…#{head(text.grapheme_clusters.reverse, room - 1).reverse.join}"
      end

      # As many of +clusters+, from the first, as +room+ cells hold.
      def self.head(clusters, room)
        clusters.take_while { |cluster| (room -= Cells.width(cluster)) >= 0 }
      end

      def self.cells(text) = Ratatui::Span.raw(text).width

      private_class_method :moves?, :following, :clean_words, :large, :small, :centred, :stone, :lit, :painted, :half_blocks,
                           :carved, :runs, :span, :wordmark, :rgb, :cut, :ending, :head, :cells
    end
  end
end
