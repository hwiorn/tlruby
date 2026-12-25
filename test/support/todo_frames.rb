# frozen_string_literal: true

# Times frames of the whole screen with a to-do list of 100 items above the
# input box and prints the milliseconds of processor time as JSON. It is a
# process of its own, so that no runtime type check is measured with the frames.

require "json"
require "support/clocked_app"

FRAMES = 300

screen = ClockedApp.new(cols: 120, rows: 40)
board = screen.app.todo_board
board.write(Array.new(100) do |number|
  { "text" => "#{number + 1}번째 할 일: 요청 처리 코드를 고치고 검증한다 " * 2, "status" => "pending" }
end)
screen.start_answer
screen.answer("진행 상황을 알려 드립니다.\n" * 60)

times = Array.new(FRAMES) do |frame|
  board.mark((frame % 99) + 1, "in_progress")
  screen.jump(0.05)
  started = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)
  screen.draw
  taken = (Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) - started) * 1000
  board.mark((frame % 99) + 1, "completed")
  taken
end
board.mark(100, "in_progress")
screen.draw
shown = screen.lines.join("\n")
abort "the panel was not drawn:\n#{shown}" unless shown.delete(" ").include?("할일")
puts JSON.generate(times: times, shown: shown)
