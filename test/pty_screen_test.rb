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
end
