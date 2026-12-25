# frozen_string_literal: true

# Usage: skills_times.rb HOME CWD [CLAUDE_CONFIG_DIR]. Prints, as JSON, how many
# skills were loaded and the CPU milliseconds of each of five loads after a first
# one. With a CLAUDE_CONFIG_DIR, Claude's skills are turned on and read from it.
# The test runs it in a process of its own, without the runtime type check.

require "json"
require "tlruby/skills"
require "tlruby/skill_settings"

home, cwd, claude = ARGV
env = claude ? { "CLAUDE_CONFIG_DIR" => claude } : {}
load = lambda do
  agent = File.join(home, ".tlruby/agent")
  settings = TLRuby::SkillSettings.read({ "claudeSkills" => !claude.nil? }, {}, home: home, cwd: cwd, env: env,
                                                                                agent_dir: agent)
  TLRuby::Skills.load(home: home, cwd: cwd, trusted: true, agent_dir: agent, settings: settings).skills.size
end
count = load.call
times = Array.new(5) do
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  load.call
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end
puts JSON.generate([count, times])
