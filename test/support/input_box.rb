# frozen_string_literal: true

require "ratatui"
require_relative "patience"

# The app's input box without a terminal or an agent: keys go in, and what the
# screen shows is read back.
class InputBox
  # +keys+ is what keybindings.json left, or nil for the defaults.
  def initialize(width: 80, height: 24, keys: nil)
    require "tlruby/tui/app"
    options = { cwd: "/tmp/project", model: "claude-opus-5-5", thinking: nil }
    options[:keys] = keys if keys
    @app = TLRuby::TUI::App.new(**options)
    @terminal = Ratatui::Terminal.test(width, height)
    @width = width
    @height = height
  end

  def press(key, *modifiers)
    @app.handle({ type: :key, key: key, modifiers: modifiers, kind: :press })
    self
  end

  def type(text)
    text.each_char { |character| press(character) }
    self
  end

  def paste(text)
    @app.handle({ type: :paste, text: text })
    self
  end

  # Asks as a plugin does and returns the thread that waits for the answer,
  # once the question is on the screen and takes one.
  def ask(question)
    require "tlruby/llm/message"
    call = TLRuby::LLM::ToolCall.new(id: "toolu_1", name: "bash", arguments: {})
    waiting = Thread.new { @app.ask(question, call) }
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Patience.patient(5)
    until screen.include?(question)
      raise "the question never showed" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      Thread.pass
    end
    sleep TLRuby::TUI::Popup::Approval::QUIET
    waiting
  end

  def draw = @app.draw(@terminal)

  # Every row of the screen.
  def rows
    draw
    (0...@height).map { |y| row(y).rstrip }
  end

  def screen = rows.join("\n")

  # What stands between the two rules of the input box.
  def text
    shown = rows
    rules = shown.each_index.select { |y| shown[y].start_with?("───") }.last(2)
    shown[(rules.first + 1)...rules.last].join("\n")
  end

  private

  # A wide character fills two cells, of which the second says nothing.
  def row(y)
    text = +""
    x = 0
    while x < @width
      symbol = @terminal.cell(x, y).symbol
      text << symbol
      x += [Ratatui::Span.raw(symbol).width, 1].max
    end
    text
  end
end
