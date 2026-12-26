# frozen_string_literal: true

require "test_helper"
require "support/pty_screen"

# What the tests read of a program on a terminal, where a read ends in the
# middle of a character.
class PTYScreenTest < Minitest::Test
  # Writes "ab" and two of the three bytes of 안, and the last with what follows
  # once it is sent a line, which the terminal is not to write back in between.
  CUT = ["sh", "-c", "stty -echo; printf 'ab\\354\\225'; read line; printf '\\210 end\\n'"].freeze

  def test_what_was_written_so_far_never_ends_in_a_cut_character
    PTYScreen.run(CUT, env: {}) do |screen|
      screen.wait_until("nothing was written") { screen.output.include?("ab") }

      assert_predicate screen.output, :valid_encoding?, "the cut character is in the output"
      assert_equal 1, screen.output.scan("ab").size

      screen.type("\r")
      screen.wait_until("the rest never came") { screen.output.include?("end") }
      assert_includes screen.output, "안 end"
    end
  end

  # `stty -g` as it was printed on the macOS runner before tlruby ran.
  BSD = "gfmt1:cflag=4b00:iflag=2b02:lflag=5cb:oflag=3:discard=f:dsusp=19:eof=4:eol=ff:eol2=ff:erase=7f:intr=3:" \
        "kill=15:lnext=16:min=1:quit=1c:reprint=12:start=11:status=14:stop=13:susp=1a:time=0:werase=17:" \
        "ispeed=9600:ospeed=9600"

  # Whether a terminal counts as restored when stty printed +settings+.
  def restored?(*settings)
    PTYScreen.run(["sh", "-c", 'printf "%s\n" "$@"; echo DONE', "sh", *settings], env: {}, shell: nil) do |screen|
      screen.wait_for("DONE")
      screen.restored?
    end
  end

  # PENDIN (0x20000000) is the kernel's: BSD sets it on a return to canonical
  # mode and clears it with the next input. Every other bit is the program's.
  def test_the_settings_of_a_bsd_stty_are_compared_but_for_the_bit_the_kernel_manages
    assert restored?(BSD, BSD)
    assert restored?(BSD, BSD.sub("lflag=5cb", "lflag=200005cb")), "PENDIN was counted as a change"
    refute restored?(BSD, BSD.sub("lflag=5cb", "lflag=200005c3")), "a terminal left without ICANON passed"
    refute restored?(BSD, BSD.sub("oflag=3", "oflag=2")), "a changed setting passed"
    refute restored?(BSD), "one dump is nothing to compare with"
  end

  # What the tests of Ctrl+Z rest on, without tlruby: a command that stops
  # itself is seen to stop, and goes on when it is brought back.
  def test_the_job_control_shell_goes_on_when_its_command_stops
    PTYScreen.run(["sh", "-c", "kill -TSTP 0; echo resumed"], env: {}, shell: PTYScreen::JOB_SHELL) do |screen|
      screen.wait_for("STOPPED", "the shell never saw the command stop")
      screen.type("\r")
      screen.wait_for("DONE")

      assert_includes screen.output, "resumed"
    end
  end

  # Where there is no /proc (macOS) the processes are asked of ps, and ending a
  # screen still has to end all of them.
  def test_ps_finds_the_same_processes_of_a_screen_as_proc_does
    PTYScreen.run(["sh", "-c", "sleep 30 & echo started; wait"], env: {}) do |screen|
      screen.wait_for("started")
      pids = ->(found) { found.map { |process| process[:pid] }.sort }
      by_proc = pids.call(screen.send(:processes))

      assert_operator by_proc.size, :>=, 3
      assert_equal by_proc, pids.call(screen.send(:processes, screen.send(:listed_by_ps)))
    end
  end
end
