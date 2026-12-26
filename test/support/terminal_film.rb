# frozen_string_literal: true

# Draws the cells of a terminal screen, as PTYScreen::Grid keeps them, as SVG,
# and turns a recording of screens into the pictures of a GIF. script/demo uses
# it. Blocks, lines of boxes and Braille are drawn as shapes, so that they join
# whatever the font does.
module TerminalFilm
  CELL_WIDTH = 10
  CELL_HEIGHT = 20
  PADDING = 12
  FONT = "JetBrains Mono, D2Coding, DejaVu Sans Mono, monospace"
  # JetBrains Mono is 0.6 of its size wide.
  FONT_SIZE = (CELL_WIDTH / 0.6).round(3)
  # From the top of a cell to the line letters stand on.
  BASELINE = 15
  # The terminal's own colours and its 16 named ones, of a dark terminal.
  GROUND = "#16151a"
  TEXT = "#d8d6de"
  PALETTE = %w[#2a2830 #e0626e #8fc56f #d9b45b #6c9ee8 #c285d6 #5fbdb5 #c9c7d0
               #6b6876 #f07c87 #a6da86 #edc972 #86b2f4 #d69be8 #79d3ca #f2f0f6].freeze
  # How much of its own colour dim text keeps.
  DIM = 0.6

  # One screen of a recording: when it was seen, its cells, where the cursor was
  # or nil, and whether the program was at work then.
  Frame = Data.define(:at, :rows, :cursor, :waiting)

  # The parts of a cell a block element fills, as [left, top, width, height] in
  # eighths of the cell.
  BLOCKS = {
    "▀" => [[0, 0, 8, 4]],
    **(1..8).to_h { [(0x2580 + it).chr(Encoding::UTF_8), [[0, 8 - it, 8, it]]] },
    **(1..7).to_h { [(0x2590 - it).chr(Encoding::UTF_8), [[0, 0, it, 8]]] },
    "▐" => [[4, 0, 4, 8]], "▔" => [[0, 0, 8, 1]], "▕" => [[7, 0, 1, 8]],
    "▖" => [[0, 4, 4, 4]], "▗" => [[4, 4, 4, 4]], "▘" => [[0, 0, 4, 4]], "▝" => [[4, 0, 4, 4]],
    "▙" => [[0, 0, 4, 8], [4, 4, 4, 4]], "▚" => [[0, 0, 4, 4], [4, 4, 4, 4]],
    "▛" => [[0, 0, 8, 4], [0, 4, 4, 4]], "▜" => [[0, 0, 8, 4], [4, 4, 4, 4]],
    "▞" => [[4, 0, 4, 4], [0, 4, 4, 4]], "▟" => [[4, 0, 4, 8], [0, 4, 4, 4]]
  }.freeze
  SHADES = { "░" => 0.25, "▒" => 0.5, "▓" => 0.75 }.freeze
  # The arms of a line character (up, down, left, right) and their thickness.
  LINES = {
    "─" => ["lr", 2], "│" => ["ud", 2], "┌" => ["dr", 2], "┐" => ["dl", 2], "└" => ["ur", 2], "┘" => ["ul", 2],
    "├" => ["udr", 2], "┤" => ["udl", 2], "┬" => ["dlr", 2], "┴" => ["ulr", 2], "┼" => ["udlr", 2],
    "━" => ["lr", 4], "┃" => ["ud", 4], "╴" => ["l", 2], "╵" => ["u", 2], "╶" => ["r", 2], "╷" => ["d", 2]
  }.freeze
  # A rounded corner: where it starts and ends, as parts of the cell.
  CORNERS = {
    "╭" => [[0.5, 1.0], [1.0, 0.5]], "╮" => [[0.5, 1.0], [0.0, 0.5]],
    "╯" => [[0.5, 0.0], [0.0, 0.5]], "╰" => [[0.5, 0.0], [1.0, 0.5]]
  }.freeze
  BRAILLE = 0x2800..0x28FF
  # Where the eight dots of Braille are, in the order of their bits.
  DOTS = [[0, 0], [0, 1], [0, 2], [1, 0], [1, 1], [1, 2], [0, 3], [1, 3]].freeze
  ADDRESS = /[\w.+-]+@[\w-]+\.[a-z]{2,}/i

  # The picture of +rows+, each a list of [character, Pen], with the cell at
  # +cursor+, [column, row], in swapped colours.
  def self.svg(rows, cursor: nil)
    width = (rows.first.size * CELL_WIDTH) + (2 * PADDING)
    height = (rows.size * CELL_HEIGHT) + (2 * PADDING)
    grounds = []
    marks = []
    rows.each_with_index do |cells, row|
      looks = cells.each_with_index.map { |(_, pen), col| look(pen, cursor == [col, row]) }
      top = PADDING + (row * CELL_HEIGHT)
      grounds.concat(backgrounds(looks, top))
      marks.concat(glyphs(cells, looks, top))
    end
    <<~SVG
      <svg xmlns="http://www.w3.org/2000/svg" width="#{width}" height="#{height}" font-family="#{FONT}" font-size="#{FONT_SIZE}">
      #{rect(0, 0, width, height, GROUND)}
      #{(grounds + marks).join("\n")}
      </svg>
    SVG
  end

  # What a cell is drawn with.
  Look = Data.define(:fg, :bg, :bold, :italic, :underline)

  def self.look(pen, cursor)
    fg = colour(pen.fg) || TEXT
    bg = colour(pen.bg) || GROUND
    fg, bg = bg, fg if pen.reverse ^ cursor
    fg = blend(fg, bg, DIM) if pen.dim
    Look.new(fg: fg, bg: bg, bold: pen.bold, italic: pen.italic, underline: pen.underline)
  end

  # A colour of a Pen as "#rrggbb", or nil for the terminal's own.
  def self.colour(value)
    case value
    when nil then nil
    when Array then hex(value)
    when 0...16 then PALETTE.fetch(value)
    when 16...232 then hex((value - 16).digits(6).then { |d| [d[2] || 0, d[1] || 0, d[0] || 0] }.map { level(it) })
    else hex([8 + ((value - 232) * 10)] * 3)
    end
  end

  def self.level(step) = step.zero? ? 0 : 55 + (step * 40)

  def self.hex(parts) = format("#%02x%02x%02x", *parts)

  def self.blend(colour, other, share)
    pairs = [colour, other].map { |one| one[1..].scan(/../).map { it.to_i(16) } }
    hex(pairs.transpose.map { |mine, theirs| ((mine * share) + (theirs * (1 - share))).round })
  end

  # One rectangle for each run of cells with the same ground of their own.
  def self.backgrounds(looks, top)
    left = PADDING
    looks.chunk_while { |a, b| a.bg == b.bg }.filter_map do |run|
      at = left
      left += run.size * CELL_WIDTH
      rect(at, top, run.size * CELL_WIDTH, CELL_HEIGHT, run.first.bg) unless run.first.bg == GROUND
    end
  end

  # What stands on the ground of a row. Plain letters next to each other with
  # one look are one text; every other character is placed by itself, so that
  # nothing drifts from its cell.
  def self.glyphs(cells, looks, top)
    marks = []
    word = nil
    cells.each_with_index do |(char, _), col|
      look = looks[col]
      left = PADDING + (col * CELL_WIDTH)
      marks << rect(left, top + CELL_HEIGHT - 3, CELL_WIDTH, 1, look.fg) if look.underline
      if word && word[:look] == look && letter?(char)
        word[:text] << char
      else
        marks << text(word, top) if word
        word = ({ left: left, look: look, text: char.dup } if letter?(char))
        marks.concat(shape(char, left, top, look)) unless word || char == " " || char.empty?
      end
    end
    marks << text(word, top) if word
    marks
  end

  def self.letter?(char) = char.match?(/\A[!-~]\z/)

  def self.shape(char, left, top, look)
    if BLOCKS.key?(char) then BLOCKS[char].map { |part| block(part, left, top, look.fg) }
    elsif SHADES.key?(char) then [rect(left, top, CELL_WIDTH, CELL_HEIGHT, blend(look.fg, look.bg, SHADES[char]))]
    elsif LINES.key?(char) then arms(*LINES[char], left, top, look.fg)
    elsif CORNERS.key?(char) then [corner(*CORNERS[char], left, top, look.fg)]
    elsif BRAILLE.cover?(char.ord) then dots(char.ord - BRAILLE.first, left, top, look.fg)
    else [text({ left: left, look: look, text: char }, top)]
    end
  end

  def self.block((x, y, width, height), left, top, fill)
    rect(left + (x * CELL_WIDTH / 8), top + (y * CELL_HEIGHT / 8), width * CELL_WIDTH / 8, height * CELL_HEIGHT / 8,
         fill)
  end

  # Each arm runs from the middle of the cell to its edge, and covers the middle.
  def self.arms(which, thick, left, top, fill)
    x = left + (CELL_WIDTH / 2) - (thick / 2)
    y = top + (CELL_HEIGHT / 2) - (thick / 2)
    across = (CELL_WIDTH / 2) + (thick / 2)
    down = (CELL_HEIGHT / 2) + (thick / 2)
    which.chars.map do |arm|
      case arm
      when "u" then rect(x, top, thick, down, fill)
      when "d" then rect(x, y, thick, down, fill)
      when "l" then rect(left, y, across, thick, fill)
      else rect(x, y, across, thick, fill)
      end
    end
  end

  def self.corner(from, to, left, top, stroke)
    point = ->((x, y)) { "#{left + (x * CELL_WIDTH).round} #{top + (y * CELL_HEIGHT).round}" }
    %(<path d="M #{point.call(from)} Q #{point.call([0.5, 0.5])} #{point.call(to)}" ) +
      %(fill="none" stroke="#{stroke}" stroke-width="2"/>)
  end

  def self.dots(bits, left, top, fill)
    DOTS.each_with_index.filter_map do |(x, y), bit|
      next if bits[bit].zero?

      rect(left + 2 + (x * 4), top + 3 + (y * 4), 2, 2, fill)
    end
  end

  def self.rect(x, y, width, height, fill) = %(<rect x="#{x}" y="#{y}" width="#{width}" height="#{height}" fill="#{fill}"/>)

  def self.text(word, top)
    look = word[:look]
    style = +%(fill="#{look.fg}")
    style << ' font-weight="bold"' if look.bold
    style << ' font-style="italic"' if look.italic
    %(<text x="#{word[:left]}" y="#{top + BASELINE}" #{style}>#{word[:text].encode(xml: :text)}</text>)
  end

  # The frames to show and for how many seconds each, as [Frame, seconds].
  #
  # Frames that look alike are one. While the program is at work, a stretch in
  # which next to nothing new appears, only a turning mark and a clock, is cut
  # to +idle+ seconds. The last frame stays +last+ seconds. +holds+ gives the
  # least seconds for the first frame whose text matches a pattern.
  def self.cut(frames, idle:, last:, holds: {}, small: 8)
    shown = timed(frames, last)
    waited = 0.0
    told = nil
    kept = shown.filter_map do |frame, seconds|
      if frame.waiting && told && changed(told, frame.rows) <= small
        allowed = [seconds, idle - waited].min
        waited += seconds
        [frame, allowed] if allowed.positive?
      else
        waited = 0.0
        told = frame.rows
        [frame, seconds]
      end
    end
    held(kept, holds)
  end

  def self.timed(frames, last)
    alike = frames.chunk_while { |a, b| a.rows == b.rows && a.cursor == b.cursor }.map(&:first)
    alike.each_with_index.map do |frame, index|
      [frame, index + 1 < alike.size ? alike[index + 1].at - frame.at : last]
    end
  end

  # How many cells show another character.
  def self.changed(before, after)
    before.zip(after).sum { |was, now| was.zip(now).count { |one, other| one.first != other&.first } }
  end

  def self.held(shown, holds)
    left = holds.dup
    shown.map do |frame, seconds|
      screen = text_of(frame.rows)
      found = left.keys.select { screen.match?(it) }
      [frame, [seconds, *found.map { left.delete(it) }].max]
    end
  end

  def self.text_of(rows) = rows.map { |cells| cells.map(&:first).join.rstrip }.join("\n")

  # What must not be in a picture and is in +text+: the names of those of
  # +secrets+, name => String, and an e-mail address.
  def self.leaks(text, secrets)
    found = secrets.filter_map { |name, secret| name if text.include?(secret) }
    found << "an e-mail address" if text.match?(ADDRESS)
    found
  end
end
