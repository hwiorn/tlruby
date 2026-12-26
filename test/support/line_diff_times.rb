# frozen_string_literal: true

# Prints, as JSON, how many hunks the patch of 900 changes scattered over
# 250,000 lines has and the milliseconds it takes to write that patch. The test
# runs it in a process of its own, without the runtime type check.

require "json"
require "tlruby/tools/line_diff"

# One letter a line, so that both texts stay under the 512 KB a diff is made for.
lines = Array.new(250_000) { "#{(97 + (_1 % 26)).chr}\n" }
changed = lines.dup
900.times { changed[(_1 * 277) + 100] = "Z\n" }
diff = TLRuby::Tools::LineDiff.new(lines.join, changed.join)
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
patch = diff.patch("a.txt", 4)
took = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
puts JSON.generate([patch.scan(/^@@ /).size, took])
