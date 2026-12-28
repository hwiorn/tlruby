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
    def write_nonblock(text, exception:) = taken.call(text)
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

  def test_a_full_terminal_output_queue_cannot_prevent_cleanup
    require "pty"
    require "support/images"
    original = IO.singleton_class.instance_method(:console)
    PTY.open do |master, slave|
      slave.winsize = [24, 80]
      slave.sync = true
      IO.singleton_class.define_method(:console) { slave }
      state = -> { IO.popen(%w[stty -g], in: slave, &:read) }
      before = state.call
      env = { "TERM" => "xterm-kitty", "SSH_CONNECTION" => "test", "TLRUBY_NO_KEYBOARD_QUERY" => "1" }
      screen = TLRuby::TUI::Screen.new(env, regular: true)
      screen.use_remote_input
      screen.open
      decoder = screen.instance_variable_get(:@decoder).instance_variable_get(:@pid)
      screen.viewer = true
      screen.farewell = -> { "farewell" }
      image = TLRuby::LLM::Image.new(data: [TestImages.png(4, 4)].pack("m0"), mime_type: "image/png")
      screen.graphics.show(:editor, 1, image, 1, 1, 5, 3)
      screen.graphics.present
      ["a" * 4096, "b"].each do |chunk|
        nil until slave.write_nonblock(chunk, exception: false) == :wait_writable
      end
      closing = Thread.new do
        screen.close
      rescue TLRuby::TUI::Inline::Failure => error
        error
      end
      begin
        assert closing.join(1.6), "closing blocked on output before restoring the tty"
        refute_predicate screen, :open?
        # macOS can flip PENDIN (0x20000000) in lflag when the PTY output queue fills.
        normalize = ->(stty) { stty.sub(/(lflag=)([0-9a-f]+)/) { "#{Regexp.last_match(1)}#{(Regexp.last_match(2).to_i(16) & ~0x20000000).to_s(16)}" } }
        assert_equal normalize.call(before), normalize.call(state.call)
        assert_raises(Errno::ECHILD) { Process.waitpid(decoder, Process::WNOHANG) }
      ensure
        nil while master.read_nonblock(4096, exception: false).is_a?(String)
        closing.join
        screen.close if screen.open?
      end
    end
  ensure
    IO.singleton_class.define_method(:console, original)
  end
end
