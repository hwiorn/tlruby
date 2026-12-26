# frozen_string_literal: true

# Usage: explanation_times.rb. Moves through 500 commands with long
# descriptions and prints, as JSON, the CPU milliseconds of each move with the
# rows of the list and of what is told under it. The test runs it in a process
# of its own, without the runtime type check.

require "json"
require "tlruby/tui/completion"
require "tlruby/tui/editor"

commands = TLRuby::TUI::Commands.new { |_text, _kind| nil }
500.times do |number|
  commands.add("zz#{number}", description: "Patterns for #{"long words here " * 100}") { |_argument| nil }
end
completion = TLRuby::TUI::Completion.new(commands)
editor = TLRuby::TUI::Editor.new
"/zz".each_char do |char|
  editor.type(char)
  completion.update(editor)
end
times = Array.new(60) do
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  completion.perform("tui.select.down", editor)
  completion.rows(80, 20)
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end
abort "no explanation was drawn" unless completion.rows(80, 20).flatten.join.include?("from a mod")
puts JSON.generate(times)
