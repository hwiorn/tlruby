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

      assert_match(/ Limit reached\. Resumes at \w{3} \d+ 1\d:\d\d \(in 1d 0h\)(?: \d+s)? · esc to stop waiting/, row)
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

  # The other rows of work under way follow the same rule as the rows of a wait.
  def test_the_key_that_interrupts_a_run_stays_on_a_narrow_screen_while_it_thinks
    assert_row_of_work_keeps("Thinking", "esc to interrupt") { |clocked| run_prompt(clocked) }
  end

  def test_the_key_that_interrupts_a_run_stays_on_a_narrow_screen_while_it_writes
    assert_row_of_work_keeps(nil, "esc to interrupt") do |clocked|
      run_prompt(clocked)
      clocked.answer("word")
    end
  end

  def test_the_key_that_interrupts_a_run_stays_on_a_narrow_screen_while_tools_run
    assert_row_of_work_keeps(nil, "esc to interrupt") do |clocked|
      clocked.start_tool("c1", "read", { "path" => "a" })
      clocked.start_tool("c2", "bash", { "command" => "sleep 9" })
      clocked.start_tool("c3", "grep", { "pattern" => "a" })
    end
  end

  def test_the_key_that_cancels_a_summary_stays_on_a_narrow_screen
    assert_row_of_work_keeps("Compacting context", "esc to cancel") do |clocked|
      clocked.app.receive(TLRuby::Agent::CompactionEvent.new(type: "compaction_start", reason: "manual"))
    end
  end

  def test_the_key_stays_while_the_words_of_a_longer_row_are_still_on_their_way_out
    clocked = ClockedApp.new(cols: 60, profile: "work")
    run_prompt(clocked)
    tools = %w[read bash grep find edit write]
    tools.each { |name| clocked.start_tool(name, name, { "command" => "a", "path" => "a", "pattern" => "a" }) }
    clocked.settle
    clocked.end_tool("read", said: "a")
    clocked.draw

    ["esc to interrupt", "profile work"].each do |said|
      assert(clocked.lines.any? { |line| line.include?(said) }, "no #{said.inspect}:\n#{screen(clocked)}")
    end
  end

  # Words on their way out would else stand beside the key of what follows.
  def test_the_words_and_the_key_of_a_row_belong_together_in_every_frame
    clocked = ClockedApp.new(cols: 80)
    run_prompt(clocked)
    clocked.settle
    clocked.app.receive(TLRuby::Agent::Event.new(type: "limit_wait_start", resets_at: Time.now + 3600))
    shown = Array.new(40) do
      clocked.draw
      clocked.jump(0.01)
      clocked.lines.find { |line| line.include?("▀▀▀") && (line.include?("Think") || line.include?("esc to ")) }
    end.compact

    assert_includes shown.first, "Thinking", "the old words went at once"
    shown.grep(/Thinking/).each { |line| refute_includes line, "esc to stop", "old words beside the new key" }
    assert_includes shown.last, "esc to stop waiting"
  end

  def test_a_row_of_work_with_room_keeps_its_words_and_key_on_one_row
    clocked = ClockedApp.new(cols: 80, profile: "work")
    run_prompt(clocked)
    clocked.settle

    assert(clocked.lines.any? { |line| line.match?(/Thinking.*esc to interrupt.*profile work/) }, screen(clocked))
  end

  private

  # As after a prompt was sent: the app has a run under way.
  def run_prompt(clocked)
    clocked.app.instance_variable_set(:@running, true)
    clocked.start_answer
  end

  # Starts work with the block on a screen of 40 columns with a profile. The
  # +words+ are nil where they give way to the key.
  def assert_row_of_work_keeps(words, key)
    clocked = ClockedApp.new(cols: 40, profile: "work")
    yield clocked
    clocked.settle

    [words, key, "profile work"].compact.each do |said|
      assert(clocked.lines.any? { |line| line.include?(said) }, "no #{said.inspect}:\n#{screen(clocked)}")
    end
  end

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
