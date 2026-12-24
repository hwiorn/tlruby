# frozen_string_literal: true

# Times measured often enough to judge them on a busy machine.
module Timing
  Result = Struct.new(:median, :p95, :worst, keyword_init: true)

  def timed(clock = Process::CLOCK_MONOTONIC)
    started = Process.clock_gettime(clock)
    yield
    (Process.clock_gettime(clock) - started) * 1000
  end

  # Prints and returns what +times+, in milliseconds, came to.
  def timing(name, times)
    sorted = times.sort
    result = Result.new(median: sorted[sorted.size / 2], p95: sorted[(sorted.size * 0.95).ceil - 1],
                        worst: sorted.last)
    puts format("%s: n=%d median %.1f ms, p95 %.1f ms, worst %.1f ms", name, sorted.size, result.median,
                result.p95, result.worst)
    result
  end
end
