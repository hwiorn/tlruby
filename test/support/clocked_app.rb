# frozen_string_literal: true

require "ratatui"
require "tlruby"
require "tlruby/tui/app"

# The App with a clock the test turns, drawn on a test terminal when its own
# schedule says so, as its paint loop draws it.
class ClockedApp
  TRUECOLOR = { "COLORTERM" => "truecolor" }.freeze
  MODEL = "claude-opus-5-5"

  attr_reader :app, :draws, :motion, :time

  # +app+ goes to App as it is: a clipboard of the test's, or no mouse.
  def initialize(env = TRUECOLOR, strength: "subtle", cols: 80, rows: 24, **app)
    @time = 100.0
    @motion = TLRuby::TUI::Motion.new(env, strength: strength)
    @app = TLRuby::TUI::App.new(cwd: "/tmp/project", model: MODEL, thinking: "high",
                                motion: @motion, clock: -> { @time }, **app)
    @terminal = Ratatui::Terminal.test(cols, rows)
    @cols = cols
    @rows = rows
    @draws = 0
  end

  def draw
    @app.draw(@terminal)
    @draws += 1
  end

  # Runs the schedule of the app for +seconds+.
  def advance(seconds)
    target = @time + seconds
    while (due = @app.due) && due <= target
      @time = due if due > @time
      draw
    end
    @time = target
  end

  # Turns the clock without drawing anything.
  def jump(seconds) = @time += seconds

  # Long enough for every effect that ends by itself to have ended.
  def settle = advance(1.0)

  def lines = @terminal.lines

  def row_of(text) = lines.index { |line| line.include?(text) }

  # The cell at the column and row as [symbol, foreground, background, bold, dim].
  def cell(x, y)
    cell = @terminal.cell(x, y)
    style = cell.style
    [cell.symbol, style.fg&.to_s, style.bg&.to_s, style.has_modifier?(:bold), style.has_modifier?(:dim)]
  end

  # The cells of the first place +text+ is shown in.
  def cells_of(text)
    y = row_of(text) or raise Minitest::Assertion, "#{text.inspect} is not on the screen:\n#{lines.join("\n")}"
    x = column(y, text)
    (x...(x + Ratatui::Span.raw(text).width)).map { |col| cell(col, y) }
  end

  def picture = Array.new(@rows) { |y| Array.new(@cols) { |x| cell(x, y) } }

  # The characters of the first place +text+ is shown in that are drawn with
  # the colours swapped.
  def reversed_in(text)
    y = row_of(text) or raise Minitest::Assertion, "#{text.inspect} is not on the screen:\n#{lines.join("\n")}"
    x = column(y, text)
    (x...(x + Ratatui::Span.raw(text).width)).filter_map do |col|
      cell = @terminal.cell(col, y)
      cell.symbol if cell.style.has_modifier?(:reversed)
    end.join
  end

  # The window has this size from the next frame on.
  def resize(cols, rows)
    @terminal = Ratatui::Terminal.test(cols, rows)
    @cols = cols
    @rows = rows
    draw
  end

  def start_answer
    event("message_start", message: TLRuby::LLM::AssistantMessage.new(model: MODEL))
  end

  def answer(text) = event("message_update", message: reply(text))

  def finish_answer(text, stop: "stop") = event("message_end", message: reply(text, stop: stop))

  def start_tool(id = "c1", name = "bash", args = { "command" => "sleep 9" })
    event("tool_execution_start", tool_call_id: id, tool_name: name, args: args)
  end

  def end_tool(id = "c1", failed: false, said: "ok")
    result = TLRuby::Tools::Result.new([TLRuby::LLM::Text.new(said)], is_error: failed)
    event("tool_execution_end", tool_call_id: id, result: result, is_error: failed)
  end

  # A turn that ran one tool and ended with an answer.
  def finish_turn(failed: false)
    start_tool
    draw
    end_tool(failed: failed)
    finish_answer("done")
    draw
  end

  private

  def column(y, text)
    symbols = Array.new(@cols) { |x| @terminal.cell(x, y).symbol }
    width = Ratatui::Span.raw(text).width
    first = text.grapheme_clusters.first
    # The second half of a wide character reads as a blank.
    (0..(@cols - width)).find { |x| symbols[x] == first && symbols[x, width].join.delete(" ") == text.delete(" ") } ||
      raise(Minitest::Assertion, "#{text.inspect} is not on row #{y}")
  end

  def reply(text, stop: "stop")
    TLRuby::LLM::AssistantMessage.new(model: MODEL, content: [TLRuby::LLM::Text.new(text)], stop_reason: stop)
  end

  def event(type, **fields) = @app.receive(TLRuby::Agent::Event.new(type: type, **fields))
end
