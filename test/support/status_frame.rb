# frozen_string_literal: true

# One frame of the mod in a plain child process, with a git that hangs behind
# it: the part, the place and the lines they become on an 80 cell terminal.
# Three fixed rounds; CPU time of this process.

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__), File.expand_path("..", __dir__)

require "fileutils"
require "tmpdir"
require "ratatui"
require "tlruby"
require "tlruby/registrations"
require "tlruby/mods/status_area"
require "support/status_scene"

FRAMES = 200
ROUNDS = 3

Dir.mktmpdir do |root|
  bin = stub_git(root, "exec sleep 30")
  git = TLRuby::GitState.new(root, env: { "PATH" => "#{bin}:#{ENV.fetch("PATH")}" }, timeout: 60)
  motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor", "COLORFGBG" => "15;0" })
  plugin = TLRuby::Mods::StatusArea.new(cwd: root, motion:, env: { "LANG" => "C.UTF-8" }, profile: "work", git:)
  scene = StatusScene.new(plugin, watch_clock: TLRuby::Watch::MONOTONIC)
  usage = TLRuby::LLM::Usage.new
  usage.input = 10
  usage.cache_read = 990
  scene.emit("status_values", { provider: "anthropic", context_tokens: 483_000, context_window: 1_000_000,
                                last: usage, cost: 0.42 })
  reset = (Time.now + 7000).utc.iso8601
  scene.emit("after_provider_response",
             { headers: { "anthropic-ratelimit-tokens-limit" => "100",
                          "anthropic-ratelimit-tokens-remaining" => "41",
                          "anthropic-ratelimit-tokens-reset" => reset } })
  lead = [["⬥ Running bash", :text], [" esc to interrupt", :dim]]
  best = Array.new(ROUNDS) do |round|
    times = Array.new(FRAMES) do |frame|
      scene.turns = frame
      began = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      scene.rows(width: 80, lead:).each { |row| TLRuby::TUI::Runs.line(row) }
      (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - began) * 1000
    end.sort
    p95 = times[(FRAMES * 0.95).floor]
    puts format("round %d: %d frames, median %.3f ms, p95 %.3f ms, max %.3f ms", round + 1, FRAMES,
                times[FRAMES / 2], p95, times.last)
    p95
  end.min
  abort "the git read ended early" unless git.busy?
  abort "the mod was dropped: #{scene.log.string}" unless scene.text.include?("483k") || scene.text.include?("48%")

  puts format("lowest p95 CPU %.3f ms", best)
  git.close
end
