# frozen_string_literal: true

# A kernel with the mod loaded and a screen that asks it for its rows the way
# the program will: the status line part first, then the place below the input.
require "support/git_repo"
require_relative "patience"
require "tlruby/tui/slots"

class StatusScene
  State = TLRuby::TUI::Slots::State
  Given = TLRuby::TUI::Parts::StatusGiven

  attr_accessor :running, :turns, :tools, :model
  # The seconds of the screen's own time, as the last draw had them.
  attr_reader :log, :kernel, :cwd, :now

  # A clock that stands still: no draw is ever slow, whatever the machine or
  # the RBS runtime check adds. status_frame.rb judges the time a frame takes.
  STILL = -> { 0.0 }

  # +watch_clock+ times the plugin's code, as the program does.
  def initialize(*plugins, cwd: "/tmp/project", watch_clock: STILL)
    @log = StringIO.new
    report = ->(where, owner, text, *) { @log.puts("#{where} #{owner}: #{text}") }
    @kernel = TLRuby::Kernel.new(warnings: @log, registry: TLRuby::Registry.new(report, clock: watch_clock))
    plugins.each { |plugin| @kernel.load(plugin) }
    @cwd = cwd
    @model = "Opus 5.6 · high"
    @running = false
    @turns = 0
    @tools = []
    @now = 0.0
  end

  # A response of the provider is told to the Pi hooks, as the program tells it;
  # everything else is the program's own event.
  def emit(event, payload = {})
    return kernel.registry.pi.fire(event) { payload } if event == "after_provider_response"

    kernel.emit(event, payload)
  end

  # Lets +seconds+ of the screen's own time pass, so what asked to be drawn
  # again is due.
  def wait(seconds) = @now += seconds

  # What was reported about plugins, without the notes on a slow draw, which a
  # busy machine brings about.
  def problems = log.string.lines.grep_v(/took \d+ ms, over \d+ ms/).join

  def rows(width: 120, height: 40, lead: [])
    given = Given.new(width:, height: 1, screen_height: height, lead:, folder: "project", model:,
                      tokens: "↑1 ↓2 $0.000")
    top = kernel.registry.parts.draw(:status_line, given).rows
    top + below(width)
  end

  def below(width = 120)
    state = State.new(model:, cwd:, thinking: "high", running:, tools: tools.dup.freeze, turns:, seconds: 0.0,
                      tokens_in: 0, tokens_out: 0)
    kernel.registry.slots.draw(:below_input, state, width:, room: 4, now: @now += 1.0)
  end

  def lines(**) = rows(**).map { |row| row.map(&:first).join }

  def text(**) = lines(**).join("\n")

  # The style of the first run that holds +part+.
  def style(part, **)
    rows(**).flat_map(&:itself).find { |text, _| text.include?(part) }&.last
  end

  def due = kernel.registry.slots.due(@now)

  # Draws until no read of git is under way, and once more.
  def settle(git, **)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Patience.patient(10)
    loop do
      rows(**)
      break unless git.busy?
      raise "git never settled" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
    text(**)
  end
end

# Stands in for git where a test is about what is drawn.
class FakeGit
  attr_accessor :snapshot
  attr_reader :reads

  def initialize(snapshot = TLRuby::GitState::Snapshot.new(branch: "feature/stage1", commit: nil, added: 23,
                                                           removed: 7))
    @snapshot = snapshot
    @reads = 0
  end

  def refresh = @reads += 1
  def busy? = false
  def close = nil
end
