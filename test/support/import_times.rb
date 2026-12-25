# frozen_string_literal: true

# The CPU time of reading the instruction files of the folder given, measured
# once in a plain process of its own. Usage: import_times.rb <cwd> <agent_dir>
require "json"
require "tlruby"

cwd, agent_dir = ARGV
from = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)
prompt = TLRuby::SystemPrompt.build(cwd: cwd, agent_dir: agent_dir, tools: %w[read], model: "claude-opus-5-5",
                                    provider: "anthropic")
times = [(Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) - from) * 1000]
puts JSON.generate(times: times, files: prompt.files.size)
