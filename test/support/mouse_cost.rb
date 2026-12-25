# frozen_string_literal: true

# Run by the cost test in a plain child process: the CPU time of one frame while
# a selection is dragged through a long conversation, in three rounds.
require "tlruby/tui/mouse"
require "support/conversation"
require "support/scrollback_layout"

view = TLRuby::TUI::Scrollback.new(ScrollbackLayout)
view.resize(80, 40)
lines = ConversationLines.new
2_000.times do
  view.append([TLRuby::TUI::Scrollback::Line.new(kind: :blank)])
  view.append(Array.new(49) { |number| lines.line(number) })
end
mouse = TLRuby::TUI::Mouse.new(view, width: ScrollbackLayout.method(:width))
2_000.times { |number| mouse.buttons.attach((number * 2) + 1, :assistant) { "source" } }
areas = TLRuby::TUI::Mouse::Areas.new(conversation: 40, columns: 80)
view.page_up(2_000)
mouse.draw(view.shown, areas)

send_mouse = lambda do |action, column, row|
  mouse.handle({ type: :mouse, action: action, button: :left, column: column, row: row, modifiers: [] }, 0.0)
end
send_mouse.call(:down, 3, 2)

3.times do |round|
  times = Array.new(200) do |number|
    started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    send_mouse.call(:drag, 1 + (number % 70), 3 + (number % 35))
    mouse.draw(view.shown, areas)
    (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
  end.sort
  abort "nothing selected" if mouse.selection.text.nil?

  puts format("frame while selecting, round %d of 3: n=%d p95 %.2f ms, worst %.2f ms",
              round + 1, times.size, times[(times.size * 0.95).ceil - 1], times.last)
end
