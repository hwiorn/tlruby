# frozen_string_literal: true

# Usage: ruby -Ilib -Itest support/frame_times.rb (long_answer | many_messages)
# Times frames of the screen and prints what it saw as JSON. It is a process of
# its own, so that no runtime type check is measured with the frames.

require "json"
require "ratatui"
require "tlruby"
require "tlruby/tui/app"
require "tlruby/agent/events"
require "tlruby/llm/message"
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
def resident = Integer(File.read("/proc/self/status")[/VmRSS:\s+(\d+)/, 1])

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

app = TLRuby::TUI::App.new(cwd: "/tmp/project", model: MODEL, thinking: "high")
puts JSON.generate(send(ARGV.fetch(0), app))
