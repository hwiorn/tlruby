# frozen_string_literal: true

# What places cost, measured in a process of its own, without the runtime type
# check. Prints three rounds of thread CPU times in milliseconds of frames with
# five places filled, as JSON; with "allocations", the objects 1000 draws of an
# empty place make.

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__), File.expand_path("..", __dir__)

require "json"
require "stringio"
require "ratatui"
require "tlruby"
require "tlruby/registrations"
require "tlruby/tui/runs"
require "tlruby/tui/slots"
require "tlruby/tui/slots"
require "support/plugins"

module FrameScene
  Slots = TLRuby::TUI::Slots

  class Five
    def name = "five"

    def apply(context)
      %i[above_input below_input notices].each do |place|
        context.screen.place(place) do |state, width, room|
          Array.new([room, 3].min) { |n| [["#{place} #{n} #{state.seconds.round(2)}"[0, width], :dim]] }
        end
      end
    end
  end

  def self.kernel
    kernel = TLRuby::Kernel.new(warnings: StringIO.new)
    [TestPlugins::StatusItem.new, TestPlugins::SidePanel.new, Five.new].each { |plugin| kernel.load(plugin) }
    kernel
  end

  def self.state(number)
    Slots::State.new(model: "claude-opus-5-5", cwd: "/tmp/project", thinking: "high", running: true,
                     tools: %w[bash read grep].freeze, turns: number, seconds: number / 30.0, tokens_in: number,
                     tokens_out: number)
  end

  PLACES = { above_input: [90, 5], below_input: [90, 3], side_panel: [30, 20], notices: [90, 3],
             status_items: [90, 1] }.freeze

  def self.frame(registry, terminal, transcript, number)
    terminal.draw do |frame|
      transcript.each_with_index { |row, y| frame.render_widget(row, Ratatui::Rect.new(0, y, 90, 1)) }
      y = 20
      PLACES.each do |place, (width, room)|
        rows = registry.slots.draw(place, state(number), width: width, room: room, now: number / 30.0)
        x = place == :side_panel ? 90 : 0
        rows.each_with_index do |runs, index|
          frame.render_widget(TLRuby::TUI::Runs.line(runs), Ratatui::Rect.new(x, (place == :side_panel ? 0 : y) + index, width, 1))
        end
        y += rows.size unless place == :side_panel
      end
    end
  end

  def self.rounds
    registry = kernel.registry
    terminal = Ratatui::Terminal.test(120, 40)
    transcript = Array.new(20) { |n| Ratatui::Line.raw("conversation row #{n} " * 4) }
    empty = PLACES.reject { |place, (width, room)| registry.slots.draw(place, state(0), width: width, room: room, now: 0.0).any? }
    raise "nothing drew at #{empty.keys.join(", ")}" unless empty.empty?

    Array.new(3) do
      Array.new(200) do |number|
        began = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)
        frame(registry, terminal, transcript, number)
        (Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) - began) * 1000
      end
    end
  end

  def self.allocations
    registry = TLRuby::Kernel.new(warnings: StringIO.new).registry
    state_now = state(0)
    rows = registry.slots.draw(:above_input, state_now, width: 80, room: 5, now: 0.0)
    before = GC.stat(:total_allocated_objects)
    1000.times { rows = registry.slots.draw(:above_input, state_now, width: 80, room: 5, now: 0.0) }
    made = GC.stat(:total_allocated_objects) - before
    raise "an empty place drew #{rows.size} rows" unless rows.empty?

    made
  end
end

puts JSON.generate(ARGV == ["allocations"] ? FrameScene.allocations : FrameScene.rounds)
