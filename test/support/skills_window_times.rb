# frozen_string_literal: true

# Usage: skills_window_times.rb HOME CWD. Opens /skills over what is there and
# prints, as JSON, the CPU milliseconds of each key with the drawing after it.
# The test runs it in a process of its own, without the runtime type check.

require "json"
require "tlruby/skill_manager"
require "tlruby/tui/skills_window"

home, cwd = ARGV
manager = TLRuby::SkillManager.new(home: home, cwd: cwd, trusted: true, env: {},
                                   agent_dir: File.join(home, ".tlruby/agent"))
window = TLRuby::TUI::SkillsWindow.new(manager)
window.resize(120, 30)
window.rows
typed = "skill-4".chars.map { |key| [:type, key] }
erased = [[:perform, "tui.editor.deleteCharBackward"]] * 7
moved = ([[:perform, "tui.select.down"]] * 12) + ([[:perform, "tui.select.pageDown"]] * 4)
switched = [[:type, " "]] * 6
times = (typed + erased + moved + switched + typed + switched).map do |call, key|
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  window.public_send(call, key)
  window.rows
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end
puts JSON.generate(times)
