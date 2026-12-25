# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"

# The status row of a wait for a provider where it has too little room: the key
# that stops the wait is always there.
class WaitRowTest < Minitest::Test
  HOUR = 3600
  DAY = 24 * HOUR

  def test_the_stop_key_and_the_reset_time_stay_for_a_reset_today = assert_the_row_keeps(HOUR, "%H:%M")

  def test_the_stop_key_and_the_reset_time_stay_for_a_reset_tomorrow = assert_the_row_keeps(DAY, "%b %-d %H:%M")

  def test_the_stop_key_and_the_reset_time_stay_for_a_reset_in_six_days = assert_the_row_keeps(6 * DAY, "%b %-d %H:%M")

  def test_the_time_waited_gives_way_before_any_word_of_the_wait
    at_noon do
      wide = waiting(HOUR, cols: 120)
      narrower = waiting(HOUR, cols: 80)
      [wide, narrower].each do |clocked|
        clocked.jump(70)
        clocked.draw
      end

      assert_match(/Usage limit reached\. Resumes at 1\d:\d\d \(in 1h 0m\) 1m 1\ds · esc to stop waiting/, screen(wide))
      assert_match(/Usage limit reached\. Resumes at 1\d:\d\d \(in 1h 0m\) · esc to stop waiting/, screen(narrower))
    end
  end

  def test_the_first_word_of_the_wait_gives_way_before_the_stop_key
    at_noon do
      row = screen(waiting(DAY, cols: 80))

      assert_match(/ Limit reached\. Resumes at \w{3} \d+ 1\d:\d\d \(in 1d 0h\) · esc to stop waiting/, row)
      refute_includes row, "Usage"
    end
  end

  def test_the_key_that_cancels_a_retry_stays_on_a_narrow_screen
    clocked = ClockedApp.new(cols: 40)
    clocked.app.receive(TLRuby::Agent::Event.new(type: "auto_retry_start", attempt: 3, max_attempts: 10,
                                                 delay_ms: 24_000, error_message: "429 slow down"))
    clocked.settle

    assert(clocked.lines.any? { |line| line.include?("Rate limited. Retry 3/10 in 24s") }, screen(clocked))
    assert(clocked.lines.any? { |line| line.include?("esc to cancel") }, screen(clocked))
  end

  private

  # Runs the block where it is about noon now, whatever the hour of the run: an
  # hour from now is then today, and a day from now tomorrow.
  def at_noon
    before = ENV.fetch("TZ", nil)
    ENV["TZ"] = format("XXX%+d", Time.now.utc.hour - 12)
    yield
  ensure
    ENV["TZ"] = before
  end

  # An app with a profile, waiting for a limit that lifts in +seconds+.
  def waiting(seconds, cols:, resets_at: Time.now + seconds, **app)
    clocked = ClockedApp.new(cols: cols, **app)
    clocked.app.receive(TLRuby::Agent::Event.new(type: "limit_wait_start", resets_at: resets_at))
    clocked.settle
    clocked
  end

  def screen(clocked) = clocked.lines.join("\n")

  # At 80 columns and at 40, with a profile and the model at the right.
  def assert_the_row_keeps(seconds, form)
    at_noon do
      resets_at = Time.now + seconds
      [80, 40].each do |cols|
        lines = waiting(seconds, cols: cols, resets_at: resets_at, profile: "work").lines
        shown = lines.join("\n")

        ["Resumes at #{resets_at.getlocal.strftime(form)}", "esc to stop waiting", "profile work"].each do |words|
          assert(lines.any? { |line| line.include?(words) }, "#{cols} columns, no #{words.inspect}:\n#{shown}")
        end
      end
    end
  end
end
