# frozen_string_literal: true

# Run in a plain process of its own: opens the details of the session named by
# the first argument, again and again, and prints as JSON the CPU time each took
# in all and the longest step of each, in milliseconds.

require "json"
require "tlruby"
require "tlruby/session/list"
require "tlruby/tui/effects"
require "tlruby/tui/keybindings"
require "tlruby/tui/motion"
require "tlruby/tui/session_details"

def cpu
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  yield
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end

folder = ARGV.fetch(0)
keys = TLRuby::TUI::Keybindings.new
effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
source = ->(_, order) { TLRuby::Session::List.new(folder, order: order) }
browser = TLRuby::TUI::SessionBrowser.new(source, effects: effects, keys: keys)
browser.resize(100, 40)
browser.step while browser.busy?

totals = []
steps = []
12.times do
  longest = 0.0
  shown = ""
  total = cpu do
    card = browser.key(keys.actions("e", %i[ctrl]), nil)
    while card.busy?
      longest = [longest, cpu do
        card.step
        card.text
      end].max
    end
    shown = card.text
  end
  abort "no details" unless shown.include?("Messages:")

  totals << total
  steps << longest
end
puts JSON.generate("total" => totals, "step" => steps)
