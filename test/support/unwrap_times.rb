# frozen_string_literal: true

# Usage: ruby -Ilib support/unwrap_times.rb
# Times the joining of a megabyte of several shapes, in processor time, and
# prints the milliseconds of each try as JSON.

require "json"
require "tlruby/tui/unwrap"

TRIES = 20
MEGABYTE = 1_048_576

def filled(piece) = piece * ((MEGABYTE / piece.bytesize) + 1)

SHAPES = {
  "wrapped English" => filled("#{"word " * 15}word\n#{"word " * 15}word\nend of it.\n\n"),
  "wrapped Korean" => filled("#{"낱말 " * 13}낱말\n#{"낱말 " * 13}낱말\n끝.\n\n"),
  "cut at the column" => filled("#{"x" * 80}\n"),
  "short lines" => filled("short\n"),
  "one line" => "x" * MEGABYTE,
  "one long line, then short ones" => ("x" * 80) + "\n" + filled("ab\n"),
  "logs" => filled("2026-12-25 09:14:02 INFO request served in 12 milliseconds by worker number four\n")
}.freeze

times = SHAPES.transform_values do |text|
  Array.new(TRIES) do
    GC.start
    began = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    TLRuby::TUI::Unwrap.join(text)
    (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - began) * 1000
  end
end
puts JSON.generate(times)
