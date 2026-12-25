# frozen_string_literal: true

# The look agreed for tlruby's status area: A's first row with C's bar, and
# B's ribbon for the usage. Run: ruby status-mixed.rb
WINE = [[0x66, 0x08, 0x20], [0x92, 0x12, 0x30], [0xCC, 0x4A, 0x60], [0xF8, 0xB8, 0xC0]].freeze
ROSE = WINE[3]
RUBY = WINE[2]
GREY = [0x8A, 0x80, 0x84].freeze
TEXT = [0xD8, 0xCC, 0xD0].freeze
PALE = [0xFF, 0xE8, 0xEC].freeze
AMBER = [0xE8, 0xA8, 0x48].freeze
GREEN = [0x6C, 0xB8, 0x8C].freeze
EMPTY = [0x4A, 0x40, 0x44].freeze
DARK = [0x26, 0x10, 0x04].freeze
# The backgrounds of the ribbon, left to right.
BACKS = [WINE[1], WINE[0], [0x3E, 0x04, 0x14], [0x26, 0x04, 0x10]].freeze

def fg(text, colour, bold: false) = "\e[#{"1;" if bold}38;2;#{colour.join(";")}m#{text}\e[0m"
def on(text, colour, back) = "\e[38;2;#{colour.join(";")};48;2;#{back.join(";")}m#{text}\e[0m"
def mix(from, to, part) = from.zip(to).map { |a, b| (a + ((b - a) * part)).round }

def shade(at, size)
  place = at.fdiv(size - 1) * (WINE.size - 1)
  low = [place.floor, WINE.size - 2].min
  mix(WINE[low], WINE[low + 1], place - low)
end

def bar(share, size, low)
  filled = (share * size).round
  (0...size).map { |at| at < filled ? fg("━", low ? AMBER : shade(at, size)) : fg("╌", EMPTY) }.join
end

def first(share, tokens, size: 16, low: false)
  " #{fg("◆", RUBY, bold: true)} #{fg("Opus 5.6", ROSE, bold: true)} #{fg("high", GREY)}   " \
    "#{fg("⎇", RUBY)} #{fg("feature/stage1", TEXT)} #{fg("+23", GREEN)} #{fg("−7", RUBY)}   " \
    "#{bar(share, size, low)} #{fg("#{(share * 100).round}%", low ? AMBER : ROSE)} #{fg(tokens, GREY)}" \
    "#{fg(" nearly full", AMBER, bold: true) if low}"
end

# Each part is a text and whether it runs low.
def ribbon(*parts)
  " #{parts.each_with_index.map { |(text, low), at| on(" #{text} ", low ? DARK : (at.zero? ? PALE : ROSE), low ? AMBER : BACKS.fetch(at)) }.join}"
end

puts "", first(0.48, "483k/1.0M"), ribbon(["$0.42"], ["5h 59% · 2h 13m"], ["7d 8% · 6d 21h"], ["cache 99%"])
puts "", "   when the context and a limit run low:", first(0.92, "921k/1.0M", low: true),
     ribbon(["$3.10"], ["5h 92% · 0h 21m nearly used up", true], ["7d 61% · 2d 4h"], ["cache 99%"])
puts "", "   with an API key (no 5 hour and weekly limits):", first(0.12, "24k/200k"), ribbon(["$0.08"], ["cache 87%"])
puts ""
