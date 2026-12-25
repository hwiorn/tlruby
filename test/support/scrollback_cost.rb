# frozen_string_literal: true

# Measures the scrollback with 100,000 lines in a process of its own, with no
# runtime type check. Prints one line per figure and ends with them as JSON.
# Usage: ruby -Ilib -Itest test/support/scrollback_cost.rb memory|page|search

require "json"
require "tlruby/tui/scrollback"
require "tlruby/tui/search"
require "support/conversation"
require "support/scrollback_layout"

LINES = 100_000
ROUNDS = 3
QUERIES = {
  "rare word" => "99998 ", "common word" => "the", "Korean" => "다시 시도한다", "two words" => "agent reads",
  "no match" => "zzz-not-there"
}.freeze

def filled
  view = TLRuby::TUI::Scrollback.new(ScrollbackLayout)
  lines = ConversationLines.new
  (LINES / 10).times { |block| view.append(Array.new(10) { |line| lines.line((block * 10) + line) }) }
  view.resize(80, 40)
  view
end

def resident_kilobytes
  GC.start
  Integer(IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read).strip)
end

def milliseconds
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  yield
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end

def p95(times) = times.sort[(times.size * 0.95).ceil - 1]

# The lowest 95th percentile of three rounds: what else the machine does can
# only add to a time.
def best(name)
  rounds = Array.new(ROUNDS) do |round|
    times = yield
    puts format("%<name>s, round %<round>d of %<all>d: n=%<n>d p95 %<p95>.2f ms, worst %<worst>.2f ms",
                name: name, round: round + 1, all: ROUNDS, n: times.size, p95: p95(times), worst: times.max)
    p95(times)
  end
  rounds.min
end

def search_all(view, query)
  search = TLRuby::TUI::Search.new(view, query, width: ScrollbackLayout.method(:width))
  search.step until search.done?
  search
end

def memory
  before = resident_kilobytes
  view = filled
  held = resident_kilobytes
  view.top
  200.times do
    view.page_down
    view.visible
  end
  search_all(view, "the")
  used = resident_kilobytes
  puts format("memory: %<held>.1f MB after 100,000 lines, %<used>.1f MB after paging and a search, " \
              "%<packed>.1f MB compressed",
              held: (held - before) / 1024.0, used: (used - before) / 1024.0, packed: view.packed_bytes / 1048576.0)
  { "held" => (held - before) / 1024.0, "used" => (used - before) / 1024.0 }
end

def page
  view = filled
  moves = {
    "page up" => -> { view.page_up },
    "page down" => -> { view.page_down },
    "top" => -> { view.top },
    "bottom" => -> { view.bottom }
  }
  moves.to_h do |name, move|
    time = best(name) do
      name == "page down" ? view.top : view.bottom
      Array.new(200) do
        milliseconds do
          move.call
          view.visible
        end
      end
    end
    [name, time]
  end
end

def search
  view = filled
  view.top
  QUERIES.to_h do |name, query|
    first = best("first match, #{name}") do
      Array.new(5) do
        milliseconds do
          found = TLRuby::TUI::Search.new(view, query, width: ScrollbackLayout.method(:width))
          found.step until found.current || found.done?
        end
      end
    end
    whole = best("whole search, #{name}") { Array.new(5) { milliseconds { search_all(view, query) } } }
    slice = best("one slice, #{name}") do
      found = TLRuby::TUI::Search.new(view, query, width: ScrollbackLayout.method(:width))
      times = []
      times << milliseconds { found.step } until found.done?
      times
    end
    puts "#{name}: #{search_all(view, query).count} matches"
    [name, { "first" => first, "whole" => whole, "slice" => slice }]
  end
end

figures = { "memory" => :memory, "page" => :page, "search" => :search }.fetch(ARGV.fetch(0))
puts JSON.generate("figures" => send(figures))
