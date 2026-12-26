# frozen_string_literal: true

# Prints, as JSON, what a search of every session of a folder takes, measured in
# a process of its own without the runtime type check, whose cost is not the
# program's: CPU milliseconds of each key with the rows then drawn, and of each
# step of the reading; the bytes of the texts kept; how much the resident memory
# grew, in KB.
#
# search_times.rb FOLDER

require "json"
require "tlruby/session/list"
require "tlruby/tui/effects"
require "tlruby/tui/keybindings"
require "tlruby/tui/motion"
require "tlruby/tui/session_details"

def cpu_milliseconds
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  yield
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end

# In KB, from ps where there is no /proc (macOS).
def resident
  return File.read("/proc/self/status")[/^VmRSS:\s+(\d+)/, 1].to_i if File.directory?("/proc/self")

  Integer(IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read).strip)
end

folder = ARGV.fetch(0)
source = ->(_everywhere, _order) { TLRuby::Session::List.new(folder, cwd: "/w") }
effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "TERM" => "dumb" }))
browser = TLRuby::TUI::SessionBrowser.new(source, effects: effects, keys: TLRuby::TUI::Keybindings.new)
browser.resize(100, 40)
browser.step while browser.busy?
browser.rows
GC.start
before = resident

keys = []
steps = []
key = lambda do |actions, typed|
  keys << cpu_milliseconds do
    browser.key(actions, typed)
    browser.rows
  end
end
read = lambda do
  cpu_milliseconds do
    while browser.busy?
      steps << cpu_milliseconds do
        browser.step
        browser.rows
      end
    end
  end
end

"needle".each_char { |char| key.call([], char) }
whole = read.call
found = browser.picker.items.size
grown = resident - before
# Typed again from the start, with the texts read once.
6.times { key.call(["tui.editor.deleteCharBackward"], nil) }
"long wor".each_char do |char|
  key.call([], char)
  3.times do
    next unless browser.busy?

    steps << cpu_milliseconds do
      browser.step
      browser.rows
    end
  end
end
read.call
3.times { key.call(["tui.select.down"], nil) }

kept = browser.instance_variable_get(:@finder).instance_variable_get(:@texts).bytes
puts JSON.generate({ "keys" => keys, "steps" => steps, "whole" => whole, "found" => found, "grown" => grown,
                     "kept" => kept })
