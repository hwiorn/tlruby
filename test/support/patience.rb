# frozen_string_literal: true

# A shared runner is slow and busy: what judges its speed is left out there
# (support/left_out.rb), and what only waits for something waits longer. Both
# follow one switch, which ci.yml sets.
module Patience
  SWITCH = "TLRUBY_TEST_LEAVE_OUT_TIMES"
  # How many times longer a wait, or a limit that only says "it did not hang", is.
  # A screen's wait must stay under the 30 s the commands of the cancel tests
  # sleep, or one that was never stopped would end in time by itself.
  FACTOR = 3

  def self.patient(seconds, env = ENV)
    return seconds unless env[SWITCH]

    rbs = env.keys.any? { |key| key.start_with?("RBS_TEST_") }
    seconds * (rbs ? FACTOR * 2 : FACTOR)
  end

  def patient(seconds) = Patience.patient(seconds)
end
