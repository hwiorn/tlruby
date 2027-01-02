# frozen_string_literal: true

require "test_helper"
require "support/timer_helpers"
require "json"
require "securerandom"
require "support/tui_session"

# Timers that could not fire when due: a suspended or closed program, a changed
# clock, a conversation that was left and a damaged record.
class TimerRecoveryEndToEndTest < Minitest::Test
  include TUISession
  include TimerHelpers

  # Moves the wall clock of the program by the seconds in the file
  # TLRUBY_TEST_CLOCK names; the monotonic clock stays as it is.
  CLOCK = <<~RUBY
    module TestWallClock
      def self.offset = Float(File.read(ENV.fetch("TLRUBY_TEST_CLOCK")))

      module Now
        def now(*, **) = super + TestWallClock.offset
      end

      module Gettime
        def clock_gettime(id, unit = :float_second)
          return super unless id == Process::CLOCK_REALTIME

          super(id, :float_second).then do |seconds|
            shifted = seconds + TestWallClock.offset
            { float_second: shifted, second: shifted.to_i, millisecond: (shifted * 1000).to_i,
              microsecond: (shifted * 1_000_000).to_i, nanosecond: (shifted * 1_000_000_000).to_i,
              float_millisecond: shifted * 1000, float_microsecond: shifted * 1_000_000 }.fetch(unit)
          end
        end
      end
    end
    Time.singleton_class.prepend(TestWallClock::Now)
    Process.singleton_class.prepend(TestWallClock::Gettime)
  RUBY
  CONSENT = /(?:resume|continue|re-?arm|restart)[^?]*timers?|timers?[^?]*(?:resume|continue|re-?arm|restart)/i
  SOON = 15

  # allium:confirm-reopened-timers
  def test_wall_deadlines_are_rechecked_on_continue_and_clock_changes
    with_clock do |clock, env|
      armed = arm("LATE-MARK" => 900, "EARLY-MARK" => 600, "TWIN-MARK" => 600)
      with_screen(armed, says("armed"), says("woke"), says("overdue done"), env: env, shell: PTYScreen::JOB_SHELL) do |screen, server, _|
        ready(screen)
        ask(screen, "set them")
        answered(screen, "armed")
        assert_armed(server, 3)

        move(clock, -3600)
        ask(screen, "after rollback")
        answered(screen, "woke")
        assert_empty delivered(server.requests.last), "a clock turned back fired a timer"

        screen.key(:ctrl_z)
        screen.wait_for("STOPPED")
        move(clock, 1200)
        assert_equal 3, server.requests.size, "a stopped program asked the model"
        screen.type("\n")
        3.times { Process.kill("CONT", screen.command_pid) }
        screen.wait_until("overdue timers never fired after CONT", within: SOON) do
          delivered(server.requests.last).size == 3
        end
        assert_equal %w[EARLY-MARK TWIN-MARK LATE-MARK], delivered(server.requests.last)
        screen.wait_for(/timer/i)
        answered(screen, "overdue done")

        move(clock, -3600)
        move(clock, 7200)
        before = screen.output.bytesize
        Process.kill("CONT", screen.command_pid)
        screen.wait_until("CONT did not redraw") do
          screen.output.byteslice(before..).include?("\e[?1049h") && screen.alternate? && screen.text.include?("overdue done")
        end
        screen.type("after it all")
        input_shows(screen, "after it all")
        screen.key(:enter)
        screen.wait_until("the last message was never sent") { server.requests.last.last_said == "after it all" }
        assert_equal %w[EARLY-MARK TWIN-MARK LATE-MARK], delivered(server.requests.last)
        quit(screen)
      end
    end
  end

  # allium:confirm-reopened-timers
  def test_reopen_lists_pending_timers_and_requires_confirmation_even_when_overdue
    with_saved do |clock, env, home, project|
      armed = arm("FIRED-MARK" => 0.05, "DUE-MARK" => 600, "FUTURE-MARK" => 36_000, "GONE-MARK" => 700)
      replies = [armed, says("armed"), says("woke")]
      with_screen(*replies, env: env, home: home, project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "set them")
        screen.wait_until("the first timer never fired", within: SOON) do
          server.requests.size >= 3 && delivered(server.requests.last) == ["FIRED-MARK"]
        end
        assert_armed(server, 4)
        answered(screen, "woke")
        cancel_row(screen, "GONE-MARK")
        quit(screen)
      end
      move(clock, 1200)

      reopen(env, home, project) do |screen, server|
        screen.wait_for(CONSENT, "no question about the saved timers", within: SOON)
        assert_includes screen.text, "DUE-MARK"
        assert_includes screen.text, "FUTURE-MARK"
        assert_match(/overdue|past due/i, screen.text)
        assert_match(/#\s?\d+|\bID\b/i, screen.text)
        assert_match(/\d{1,2}:\d\d|\bin \d|\d+\s?(?:h|m|min)\b/, screen.text)
        assert_empty server.requests
        screen.key(:esc)
        screen.wait_gone("Resume saved timers?")
        quit(screen)
      end

      reopen(env, home, project) do |screen, server|
        screen.wait_for(CONSENT, "a declined timer was not asked about again", within: SOON)
        screen.type("\e[B")
        screen.key(:enter)
        screen.wait_until("the overdue timer never ran after consent", within: SOON) do
          server.requests.any? && delivered(server.requests.last).include?("DUE-MARK")
        end
        answered(screen, "reopened")
        ask(screen, "once more")
        screen.wait_until("the message was never sent") { server.requests.last.last_said == "once more" }
        assert_equal %w[FIRED-MARK DUE-MARK], delivered(server.requests.last)
        quit(screen)
      end

      reopen(env, home, project) do |screen, server|
        screen.wait_for(CONSENT, within: SOON)
        refute_includes screen.text, "overdue"
        screen.key(:esc)
        screen.wait_gone("Resume saved timers?")
        ask(screen, "nothing due")
        wait_requests(screen, server, 1)
        assert_equal %w[FIRED-MARK DUE-MARK], delivered(server.requests.last)
        quit(screen)
      end
    end
  end

  # allium:confirm-reopened-timers
  def test_switch_rewind_and_fork_cannot_inherit_an_old_timer_claim
    with_saved do |clock, env, home, project|
      replies = [arm("SWITCH-MARK" => 600), says("armed"), says("fine")]
      with_screen(*replies, env: env, home: home, project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "set it")
        answered(screen, "armed")
        assert_armed(server, 1)
        ask(screen, "/resume no-such-session")
        screen.wait_for(/no session|not found|no-such-session/i)
        move(clock, 700)
        screen.wait_until("a failed switch lost the timer", within: SOON) do
          delivered(server.requests.last) == ["SWITCH-MARK"]
        end
        quit(screen)
      end

      %w[/new /rewind].each do |leave|
        mark = "#{leave.delete("/").upcase}-MARK"
        with_screen(arm(mark => 600), says("armed"), says("fine"), env: env, home: home,
                                                                  project: project) do |screen, server, _|
          ready(screen)
          ask(screen, "set it")
          answered(screen, "armed")
          assert_armed(server, 1)
          ask(screen, leave)
          if leave == "/rewind"
            screen.wait_for("Rewind")
            screen.key(:enter)
            screen.wait_for("Files on disk remain untouched.")
            screen.key(:ctrl_c)
          end
          move(clock, clock_offset(clock) + 700)
          ask(screen, "elsewhere")
          screen.wait_until("the message was never sent") { server.requests.last.last_said.to_s.end_with?("elsewhere") }
          assert_empty delivered(server.requests.last), "#{leave} kept the claim of the conversation that was left"
          quit(screen)
        end
      end

      with_screen(arm("FORK-MARK" => 600), says("armed"), env: env, home: home, project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "set it")
        answered(screen, "armed")
        assert_armed(server, 1)
        quit(screen)
      end
      original = session_with(home, "FORK-MARK")
      sentinel = spawn("sleep", "60")
      begin
        rewrite_timers(original) { |data| data.is_a?(Hash) ? data.merge("pid" => sentinel) : data }
        move(clock, clock_offset(clock) + 700)
        with_screen(says("forked"), args: ["--fork", original], env: env, home: home,
                                    project: project) do |screen, server, _|
          ready(screen)
          ask(screen, "in the fork")
          answered(screen, "forked")
          refute_match CONSENT, screen.text
          assert_empty delivered(server.requests.last)
          quit(screen)
        end
        assert_nil Process.wait(sentinel, Process::WNOHANG), "a PID from a record was signalled"
      ensure
        Process.kill("KILL", sentinel)
        Process.wait(sentinel)
      end
    end
  end

  # allium:confirm-reopened-timers
  def test_damaged_or_uncommitted_timer_records_cannot_trigger_delivery
    with_saved do |clock, env, home, project|
      %w[MALFORMED DUPLICATE].each do |damage|
        mark = "#{damage}-MARK"
        with_screen(arm(mark => 600), says("armed"), env: env, home: home, project: project) do |screen, server, _|
          ready(screen)
          ask(screen, "set it")
          answered(screen, "armed")
          assert_armed(server, 1)
          quit(screen)
        end
        path = session_with(home, mark)
        damage == "MALFORMED" ? rewrite_timers(path) { "garbage" } : duplicate_timer(path)
        move(clock, clock_offset(clock) + 700)
        with_screen(says("still usable"), args: ["--resume", path], env: env, home: home,
                                          project: project) do |screen, server, _|
          screen.wait_for(/(?:damaged|invalid|malformed|duplicate|ignor|could not|cannot)[^\n]*|timer[^\n]*warning/i,
                          "no warning about the #{damage.downcase} record", within: SOON)
          assert_empty server.requests
          screen.key(:esc) if screen.text.match?(CONSENT)
          ask(screen, "go on")
          answered(screen, "still usable")
          assert_empty delivered(server.requests.last)
          quit(screen)
        end
      end

      with_screen(arm("CLAIM-MARK" => 600), says("armed"), env: env, home: home,
                                                           project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "set it")
        answered(screen, "armed")
        assert_armed(server, 1)
        path = session_with(home, "CLAIM-MARK")
        unwritable(path) do
          move(clock, clock_offset(clock) + 700)
          screen.wait_for(/cannot save|could not|failed/i, "the failed claim was not shown", within: SOON)
          assert_equal 2, server.requests.size, "a timer ran without a durable claim"
        end
        quit(screen)
      end
    end
  end

  # allium:confirm-reopened-timers
  def test_declining_or_reopening_without_input_never_replays_work
    with_saved do |clock, env, home, project|
      with_screen(arm("DECLINE-MARK" => 600), says("armed"), env: env, home: home,
                                                             project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "set it")
        answered(screen, "armed")
        assert_armed(server, 1)
        quit(screen)
      end
      path = session_with(home, "DECLINE-MARK")
      move(clock, 700)

      %i[enter esc].each do |refusal|
        reopen(env, home, project, path) do |screen, server|
          screen.wait_for(CONSENT, "no question about the saved timer", within: SOON)
          screen.key(refusal)
          screen.wait_gone("Resume saved timers?")
          ask(screen, "after #{refusal}")
          wait_requests(screen, server, 1)
          assert_empty delivered(server.requests.last), "#{refusal} was taken as consent"
          quit(screen)
        end
      end

      FakeLLM.run(says("printed")) do |url, server|
        environment = FakeLLM.environment(url, home, env)
        _, _, status = FakeLLM.tlruby(url, "--resume", path, "-p", "no screen", env: environment, home: home)
        assert_predicate status, :success?
        assert_equal 1, server.requests.size
        assert_empty delivered(server.requests.last)
      end

      with_screen(arm("MEMORY-MARK" => 600), says("armed"), args: ["--no-session"], env: env, home: home,
                                                            project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "set it")
        answered(screen, "armed")
        assert_armed(server, 1)
        quit(screen)
      end
      assert_empty saved(home).select { |file| File.read(file).include?("MEMORY-MARK") }
    end
  end

  private

  def with_clock
    Dir.mktmpdir("tlruby-clock") do |dir|
      script = File.join(dir, "wall_clock.rb")
      clock = File.join(dir, "offset")
      File.write(script, CLOCK)
      File.write(clock, "0")
      yield clock, { "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), "-r#{script}"].compact.join(" "),
                     "TLRUBY_TEST_CLOCK" => clock }
    end
  end

  def with_saved
    with_clock do |clock, env|
      ScreenFolder.make do |base|
        home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
        yield clock, env, home, project
      end
    end
  end

  # Sets the offset of the program's wall clock, in one step.
  def move(clock, seconds)
    File.write("#{clock}.next", seconds.to_s)
    File.rename("#{clock}.next", clock)
  end

  def clock_offset(clock) = Float(File.read(clock))

  def arm(timers)
    grant_calls(*timers.map { |task, seconds| ["t", "timer", { seconds: seconds, task: task }] })
    calls(*timers.map.with_index(1) { |(task, seconds), index| ["t#{index}", "timer", { seconds: seconds, task: task }] })
  end

  # The request after the calls carries a result for each, none an error.
  def assert_armed(server, count)
    results = server.requests[1].json.fetch("messages").flat_map { |message| Array(message["content"]) }
                    .grep(Hash).select { |block| block["type"] == "tool_result" }
    assert_equal count, results.size
    assert_empty results.select { |result| result["is_error"] }, "the timer was not armed: #{results.inspect}"
  end

  # The marks of the timer notes a request carries, in their order.
  def delivered(request)
    request.json.fetch("messages").select { |message| message["role"] == "user" }.flat_map do |message|
      content = message.fetch("content")
      texts = content.is_a?(String) ? [content] : content.filter_map { |block| block["text"] }
      texts.select { |text| FakeLLM.note?(text) }.flat_map { |text| text.scan(/\b[A-Z]+-MARK\b/) }
    end
  end

  def wait_requests(screen, server, count)
    screen.wait_until("request #{count} never came") { server.requests.size >= count }
  end

  def cancel_row(screen, task)
    ask(screen, "/tasks")
    screen.wait_for("╭─ Tasks ")
    screen.wait_for(/waiting/i)
    5.times do
      before = screen.lines.find { |line| line.match?(/→ .*#\d/) }
      break if before&.include?(task)

      screen.type("\e[B")
      screen.wait_until("selection did not move") { !screen.lines.include?(before) }
    end
    assert screen.lines.any? { |line| line.match?(/→ .*#\d/) && line.include?(task) }
    screen.type("x")
    screen.wait_for(/cancell?ed/i)
    screen.key(:esc)
    screen.wait_gone("╭─ Tasks ")
  end

  def reopen(env, home, project, path = saved(home).fetch(0))
    with_screen(says("reopened"), args: ["--resume", path], env: env, home: home, project: project) do |screen, server, _|
      yield screen, server
    end
  end

  def saved(home) = Dir.glob(File.join(home, "**", "*.jsonl"), File::FNM_DOTMATCH).grep(%r{/sessions/})

  def session_with(home, mark) = saved(home).find { |file| File.read(file).include?(mark) } || flunk("#{mark} not saved")

  def timer_record?(entry) = entry["type"] == "custom" && entry["customType"].to_s.match?(/timer/i)

  def records(path) = File.readlines(path).map { |line| JSON.parse(line) }

  def rewrite_timers(path)
    entries = records(path)
    refute_empty entries.select { |entry| timer_record?(entry) }, "no timer record was saved"
    entries.each { |entry| entry["data"] = yield(entry["data"]) if timer_record?(entry) }
    File.write(path, entries.map { |entry| "#{JSON.generate(entry)}\n" }.join)
  end

  def duplicate_timer(path)
    entries = records(path)
    record = entries.find { |entry| timer_record?(entry) } || flunk("no timer record was saved")
    copy = record.merge("id" => SecureRandom.hex(4), "parentId" => entries.last.fetch("id"))
    File.write(path, "#{JSON.generate(copy)}\n", mode: "a")
  end

  # Puts a folder where the session file was, so that no record can be added.
  def unwritable(path)
    File.rename(path, "#{path}.kept")
    Dir.mkdir(path)
    yield
  ensure
    if File.exist?("#{path}.kept")
      Dir.rmdir(path) if File.directory?(path)
      File.rename("#{path}.kept", path)
    end
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end
end
