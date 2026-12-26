# frozen_string_literal: true

# Usage: ruby -Ilib -Itest support/frame_times.rb (long_answer | many_messages | effects | long_input | banner
#          | banner_large | theme_change | status_area | long_diff | long_window)
# Times frames of the screen and prints what it saw as JSON. It is a process of
# its own, so that no runtime type check is measured with the frames.

require "json"
require "ratatui"
require "tlruby"
require "tlruby/tui/app"
require "tlruby/agent/events"
require "tlruby/llm/message"
require "support/input_box"
require "support/timing"

MODEL = "claude-opus-5-5"
# What a frame costs is the processor time of the thread that draws it: the wall
# clock would add what a busy machine keeps it waiting.
FRAME_CLOCK = Process::CLOCK_THREAD_CPUTIME_ID
MARKDOWN = "## Title\n\n- first item\n- second item\n\n```ruby\nputs 1\n```\n\nUse `x` now.\n\n| a | b |\n"

include Timing

def event(type, message) = TLRuby::Agent::Event.new(type: type, message: message)

def assistant(text)
  TLRuby::LLM::AssistantMessage.new(model: MODEL, content: [TLRuby::LLM::Text.new(text)], stop_reason: "stop")
end

def shown(terminal) = (0...40).map { |row| terminal.line(row) }.join("\n")

def converse(app, number)
  app.receive(event("message_end", TLRuby::LLM::UserMessage.new(content: "질문 #{number} with words " * 8)))
  app.receive(event("message_end", assistant("#{MARKDOWN}answer #{number} 🙂 " * 3)))
end

# The resident memory of this process, in kilobytes.
# In KB, from ps where there is no /proc (macOS).
def resident
  return Integer(File.read("/proc/self/status")[/VmRSS:\s+(\d+)/, 1]) if File.directory?("/proc/self")

  Integer(IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read).strip)
end

# 300 frames of an answer that grows under 200 exchanges, some at another width.
def long_answer(app)
  200.times { |number| converse(app, number) }
  live = assistant("")
  app.receive(event("message_start", live))
  terminals = [Ratatui::Terminal.test(120, 40), Ratatui::Terminal.test(90, 40)]
  text = +""
  times = Array.new(300) do |number|
    text << "more#{number} words"
    text << ((number % 12) == 11 ? "\n" : " ")
    live.content = [TLRuby::LLM::Text.new(text.dup)]
    app.receive(event("message_update", live))
    timed(FRAME_CLOCK) { app.draw(terminals[(number % 50) == 49 ? 1 : 0]) }
  end
  # The words appear at an even pace: what still waits is drawn once it is due.
  sleep TLRuby::TUI::Pacing::LIMIT_SECONDS
  app.draw(terminals[0])
  { times: times, shown: shown(terminals[0]) }
end

# The memory 1,000 exchanges take, and frames after them.
def many_messages(app)
  terminal = Ratatui::Terminal.test(120, 40)
  app.draw(terminal)
  GC.start
  before = resident
  1000.times do |number|
    converse(app, number)
    app.draw(terminal)
  end
  GC.start
  grown = resident - before
  { times: Array.new(200) { timed(FRAME_CLOCK) { app.draw(terminal) } }, shown: shown(terminal), grown: grown }
end

# What the effects add to one frame: the status row, three tool lines and the
# light on 240 new characters.
def effects(_app)
  subject = TLRuby::TUI::Effects.new(COLOUR)
  working = TLRuby::TUI::Effects::Activity.new(phase: :working, phrase: "Running bash, read, grep", since: 0.0,
                                              changed: 0.0, before: nil, key: "esc to interrupt")
  arrivals = Array.new(20) { |number| [10.0 + (number * 0.01), 12] }
  terminal = Ratatui::Terminal.test(120, 40)
  text = Ratatui::Line.raw("word " * 24)
  times = [] #: Array[Float]
  terminal.draw do |frame|
    40.times { |row| frame.render_widget(text, Ratatui::Rect.new(0, row, 120, 1)) }
    500.times do |number|
      at = 10.2 + (number * 0.0001)
      times << timed(FRAME_CLOCK) do
        subject.frame(working, at: at)
        3.times { subject.marker(:running, at: at, began: 9.0, ended: nil) }
        subject.light(frame, subject.glow(arrivals, at: at), rows: 0..39, width: 120)
      end
    end
  end
  { times: times, shown: "" }
end

# The processor time of a key and its frame in an input of 10,000 lines.
def long_input(_app)
  box = InputBox.new
  lines = Array.new(10_000) { |number| "line #{number} 한글 내용 and some words" }
  # A paste of more than ten lines is one marker, so the lines go in by ten.
  lines.each_slice(9) { |some| box.paste("#{some.join("\n")}\n") }
  abort "long_input: a paste was folded" if box.screen.include?("[paste #")
  keys = [["x"], [:backspace], [:up], [:down], [:left, :ctrl], [:right, :ctrl], ["w", :ctrl], ["y", :ctrl],
          ["-", :ctrl], [:enter, :shift], ["k", :ctrl], ["a", :ctrl], ["u", :ctrl], [:page_up], [:page_down],
          ["]", :ctrl], ["w"], ["?"]]
  box.draw
  times = 12.times.flat_map do
    keys.map do |key|
      timed(Process::CLOCK_PROCESS_CPUTIME_ID) do
        box.press(*key)
        box.draw
      end
    end
  end
  { times: times, shown: box.screen }
end

# Three rounds of 480 of the banner's frames while its light passes, on a
# screen of +width+ by +height+ with the stone of +art+.
def banner_frames(art, width, height)
  Array.new(Timing::ROUNDS * 480) do |number|
    frame = number % 480
    timed(FRAME_CLOCK) do
      TLRuby::TUI::Logo.rows(width: width, height: height, motion: COLOUR, version: "0.1.0", model: MODEL,
                             folder: "~/work/tlruby", at: 100.0 + (frame / 30.0), since: 100.0, art: art)
    end
  end
end

def banner(_app) = { times: banner_frames(TLRuby::TUI::Logo::RUBY, 80, 24), shown: "" }

# Changes of the theme under 10,000 rows of answers, and the frames after them.
def theme_change(app)
  text = (1..50).map { |number| "line #{number} 한글 and `code` words" }.join("\n\n")
  102.times { app.receive(event("message_end", assistant(text))) }
  terminal = Ratatui::Terminal.test(120, 40)
  app.draw(terminal)
  switches = Array.new(21) do |number|
    timed(FRAME_CLOCK) do
      app.background(number.even? ? :light : :dark)
      app.draw(terminal)
    end
  end
  { times: { switches: switches, frames: Array.new(200) { timed(FRAME_CLOCK) { app.draw(terminal) } } },
    shown: shown(terminal) }
end

# A diff of 10,000 lines, opened and scrolled through: what its rows cost at a
# frame, and what the whole frame costs.
def long_diff(app)
  diff = (1..5000).flat_map { |number| ["-#{number} old #{number} 한글 value", "+#{number} new #{number} 한글 value"] }
  result = TLRuby::Tools::Result.new([TLRuby::LLM::Text.new("Successfully wrote to big.txt")],
                                     details: { diff: diff.join("\n") })
  app.receive(TLRuby::Agent::Event.new(type: "tool_execution_start", tool_call_id: "d1", tool_name: "write",
                                       args: { "path" => "big.txt" }))
  app.receive(TLRuby::Agent::Event.new(type: "tool_execution_end", tool_call_id: "d1", result: result,
                                       is_error: false))
  app.receive(event("message_end", assistant("done")))
  app.handle({ type: :key, key: "o", modifiers: [:ctrl], kind: :press })
  terminal = Ratatui::Terminal.test(120, 40)
  app.draw(terminal)
  transcript = app.instance_variable_get(:@transcript)
  rows = Array.new(Timing::ROUNDS * 100) do |number|
    transcript.view.page_up if number % 2 == 0
    timed(FRAME_CLOCK) { transcript.shown(120, 30) }
  end
  frames = Array.new(200) { timed(FRAME_CLOCK) { app.draw(terminal) } }
  { times: { rows: rows, frames: frames }, shown: shown(terminal) }
end

# The same with a stone of the largest size.
def banner_large(_app)
  grid = Array.new(24) { |y| Array.new(32) { |x| ((x + y) % 7) / 7.0 } }
  art = TLRuby::TUI::GemArt.new(grid: grid, palette: TLRuby::TUI::Logo::RUBY.palette,
                                highlight: TLRuby::TUI::Logo::RUBY.highlight)
  { times: banner_frames(art, 80, 40), shown: "" }
end

# The same answer with the built-in status area under the input box, as the
# program has it by default, and every figure of it there to be drawn.
def status_area(_app)
  require "tlruby/mods/status_area"
  kernel = TLRuby::Kernel.new
  kernel.load(TLRuby::Mods::StatusArea.new(cwd: Dir.pwd, motion: COLOUR, env: { "LANG" => "C.UTF-8" }))
  usage = TLRuby::LLM::Usage.new
  usage.input = 10
  usage.cache_read = 990
  kernel.emit("status_values", { provider: "anthropic", context_tokens: 483_000, context_window: 1_000_000,
                                 last: usage, cost: 0.42 })
  long_answer(TLRuby::TUI::App.new(cwd: "/tmp/project", model: MODEL, thinking: "high", motion: COLOUR,
                                   registry: kernel.registry))
end

# A window of 10,000 rows over a long conversation: what it costs to open, and
# frames of it while it is scrolled through and while it stands.
def long_window(app)
  200.times { |number| converse(app, number) }
  terminal = Ratatui::Terminal.test(120, 40)
  app.draw(terminal)
  behind = Array.new(100) { timed(FRAME_CLOCK) { app.draw(terminal) } }
  text = (1..10_000).map { |number| "row #{number}. 한글 and words that fill a row of the window " * 2 }.join("\n")
  opening = timed(FRAME_CLOCK) do
    app.open_popup("Long", text)
    app.draw(terminal)
  end
  times = Array.new(300) do |number|
    key = number < 100 ? :page_down : :up
    key = :end if number == 100
    app.handle({ type: :key, key: key, modifiers: [], kind: :press })
    timed(FRAME_CLOCK) { app.draw(terminal) }
  end
  app.handle({ type: :key, key: :end, modifiers: [], kind: :press })
  app.draw(terminal)
  { times: times, shown: (0...40).map { |row| terminal.line(row) }, behind: behind, opening: opening }
end

COLOUR = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
app = TLRuby::TUI::App.new(cwd: "/tmp/project", model: MODEL, thinking: "high", motion: COLOUR)
puts JSON.generate(send(ARGV.fetch(0), app))
