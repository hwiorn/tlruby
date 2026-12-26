# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"

# Times measured often enough to judge them on a busy machine.
module Timing
  Result = Struct.new(:median, :p95, :worst, keyword_init: true)
  ROUNDS = 3

  # Times three rounds of the block and returns the lowest 95th percentile: what
  # else the machine does can only add to a time, and what is slow in itself is
  # slow in every round. All three are printed.
  def best_p95(name)
    Array.new(ROUNDS) { |round| timing("#{name}, round #{round + 1} of #{ROUNDS}", yield).p95 }.min
  end

  # The times a scene of support/frame_times.rb measured, in a process of its
  # own with no runtime type check.
  def scene_times(scene)
    root = File.expand_path("../..", __dir__)
    script = File.join(__dir__, "frame_times.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", script, scene, chdir: root)
    assert_predicate status, :success?, err
    JSON.parse(out).fetch("times")
  end

  def timed(clock = Process::CLOCK_MONOTONIC)
    started = Process.clock_gettime(clock)
    yield
    (Process.clock_gettime(clock) - started) * 1000
  end

  # Prints and returns what +times+, in milliseconds, came to. A script that
  # only measures is no test and has no lists to be in.
  def timing(name, times)
    speed_guard! if respond_to?(:speed_guard!)
    sorted = times.sort
    result = Result.new(median: sorted[sorted.size / 2], p95: sorted[(sorted.size * 0.95).ceil - 1],
                        worst: sorted.last)
    puts format("%s: n=%d median %.1f ms, p95 %.1f ms, worst %.1f ms", name, sorted.size, result.median,
                result.p95, result.worst)
    result
  end
end
