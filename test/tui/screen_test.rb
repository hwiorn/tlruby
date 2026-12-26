# frozen_string_literal: true

require "test_helper"
require "tlruby/tui/screen"

# What the screen takes for a terminal that is gone, as after its window is
# closed. Linux then refuses to tell its size. macOS still tells it and refuses
# what is written to it: in XNU the other end of a closed pty answers a write
# with EIO, and an ioctl as before. That is played here, as no test on Linux can
# make a terminal behave so.
class ScreenTest < Minitest::Test
  # The console of a process, whose writes +taken+ answers.
  Console = Struct.new(:taken) do
    def winsize = [24, 80]
    def write(text) = taken.call(text)
    def flush = self
  end

  def gone_with(console)
    own = IO.singleton_class.instance_method(:console)
    IO.singleton_class.define_method(:console) { console }
    TLRuby::TUI::Screen.new({}).send(:gone?)
  ensure
    IO.singleton_class.define_method(:console, own)
  end

  def test_a_terminal_that_tells_its_size_but_takes_nothing_is_gone
    assert gone_with(Console.new(->(_) { raise Errno::EIO })), "a closed window of macOS passed for open"
    refute gone_with(Console.new(lambda(&:bytesize)))
    refute gone_with(nil), "a process without a terminal has none to lose"
  end
end
