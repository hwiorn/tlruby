# frozen_string_literal: true

require "test_helper"
require "support/timer_helpers"
require "json"
require "support/tui_session"

# Waiting timers are listed and cancelled one by one, and timers alone cannot
# keep the model working for ever.
class TimerLimitsEndToEndTest < Minitest::Test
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
  CAPPED = /20 unattended wakes reached/i
  CONSENT = /(?:resume|continue|re-?arm|restart)[^?]*timers?|timers?[^?]*(?:resume|continue|re-?arm|restart)/i
  REMAINING = /\d+\s?(?:h|m|min|s)\b|\d{1,2}:\d\d/
  RELEASE = "while [ ! -f release-job ]; do sleep 0.05; done"
  SOON = 15
  # Long enough for twenty turns that follow each other.
  CHAIN = 60

  # allium:bounded-unattended-task-wakes
  def test_tasks_shows_remaining_work_and_cancels_only_one_timer
    with_clock do |clock, env|
      armed = arm(["ALPHA-MARK", 600], ["BRAVO-MARK", 900])
      with_screen(armed, says("armed"), says("woke"), env: env, cols: 100, rows: 40) do |screen, server, _|
        ready(screen)
        ask(screen, "set both")
        answered(screen, "armed")
        assert_armed(server, 2)

        ask(screen, "/tasks")
        screen.wait_for(/waiting/i)
        assert_includes screen.text, "ALPHA-MARK"
        assert_includes screen.text, "BRAVO-MARK"
        assert_match REMAINING, screen.text
        before = screen.text
        move(clock, 120)
        screen.wait_until("the countdown never moved", within: SOON) { screen.text != before }

        screen.type("\e[B")
        screen.key(:enter)
        screen.wait_for(/Task #2 [─━]/)
        screen.wait_for("BRAVO-MARK")
        screen.key(:esc)
        screen.wait_until("the details stayed open") { !screen.text.match?(/Task #2 [─━]/) }
        screen.type("x")
        screen.wait_for(/cancell?ed/i)
        assert_match(/waiting/i, screen.text)
        screen.key(:esc)
        assert_equal 2, server.requests.size, "looking at timers asked the model"

        move(clock, 2000)
        screen.wait_until("the other timer never fired", within: SOON) { server.requests.size >= 3 }
        answered(screen, "woke")
        ask(screen, "after both deadlines")
        screen.wait_until("the message was never sent") { server.requests.last.last_said == "after both deadlines" }
        assert_equal ["ALPHA-MARK"], delivered(server.requests.last)
        quit(screen)
      end
    end
  end

  # allium:bounded-unattended-task-wakes
  def test_the_twenty_first_unattended_turn_is_blocked_and_disclosed
    # Keep the timer delay long enough that it never fires mid-turn before the
    # loop reaches tasks.claim(automatic: ...), which would claim it with
    # automatic: false and inflate the turn count on busy CI runners.
    delay = ENV.keys.any? { |key| key.start_with?("RBS_TEST_") } ? 0.8 : 0.5
    grant_chain("ONE-MARK" => delay, "TWO-MARK" => delay, "LOOP-MARK" => delay)
    turns = 0
    model = lambda do |request|
      next says("armed") if tool_result?(request)

      turns += 1
      # The first turn is the user's; the twenty-first is the twentieth wake.
      turns == 21 ? arm(["ONE-MARK", delay], ["TWO-MARK", delay]) : arm(["LOOP-MARK", delay])
    end
    with_screen(model, cols: 100, rows: 40) do |screen, server, _|
      ready(screen)
      ask(screen, "start")
      wait_requests(screen, server, 2)
      assert_armed(server, 1)
      screen.wait_for(CAPPED, "the limit was never announced", within: CHAIN)

      assert_match(/(?:send|type|enter)[^\n]*(?:message|prompt)|to continue/i, screen.text)
      assert_equal 21, turns, "exactly twenty unattended turns follow the user's"
      assert_equal 42, server.requests.size
      assert_equal 20, delivered(server.requests.last).size
      ask(screen, "/tasks")
      screen.wait_for("╭─ Tasks ")
      screen.wait_for(/waiting|completed/i)
      screen.key(:esc)
      screen.wait_gone("╭─ Tasks ")
      assert_equal 42, server.requests.size
      quit(screen)
    end
  end

  # allium:bounded-unattended-task-wakes
  def test_cancellation_racing_expiry_has_one_durable_winner
    with_clock do |clock, env|
      grant_chain("RACE-MARK" => 600, "SUCCESS-MARK" => 600, "WRITE-MARK" => 3000)
      gate = Thread::Queue.new
      model = lambda do |request|
        next says("armed") if tool_result?(request)

        next says("fine") if woken_by_timer?(request)

        case request.last_said
        when "set it" then arm(["RACE-MARK", 600])
        when "stay busy"
          gate.pop(timeout: SOON)
          says("released")
        when "set more" then arm(["SUCCESS-MARK", 600], ["WRITE-MARK", 3000])
        else says("fine")
        end
      end
      ScreenFolder.make do |home|
        with_screen(model, env: env, home: home, cols: 100, rows: 40) do |screen, server, _|
          ready(screen)
          ask(screen, "set it")
          answered(screen, "armed")
          assert_armed(server, 1)

          ask(screen, "stay busy")
          wait_requests(screen, server, 3)
          move(clock, 700)
          ask(screen, "/tasks")
          screen.wait_for("╭─ Tasks ")
          screen.wait_for(/→ .*#\d+.*RACE-MARK/)
          screen.type("x")
          screen.wait_for(/cancell?ed/i)
          screen.type("x")
          screen.key(:esc)
          screen.wait_gone("╭─ Tasks ")
          gate << true
          answered(screen, "released")

          ask(screen, "set more")
          screen.wait_until("the later timers were not armed") { server.requests.size >= 5 }
          move(clock, 1400)
          screen.wait_until("the later timer never fired", within: SOON) do
            delivered(server.requests.last).include?("SUCCESS-MARK")
          end
          refute_includes delivered(server.requests.last), "RACE-MARK"
          answered(screen, "fine")

          path = Dir.glob(File.join(home, "**", "*.jsonl"), File::FNM_DOTMATCH)
                    .find { |file| File.read(file).include?("WRITE-MARK") } || flunk("the session was not saved")
          count = server.requests.size
          unwritable(path) do
            ask(screen, "/tasks")
            screen.wait_for("╭─ Tasks ")
            screen.wait_for(/→ .*#\d+.*WRITE-MARK/)
            screen.type("x")
            screen.wait_for(/cannot save|could not|failed/i, "the failed cancellation was not shown")
            assert_match(/waiting|blocked/i, screen.text)
            screen.key(:esc)
            screen.wait_gone("╭─ Tasks ")
            move(clock, 4000)
            screen.wait_for(/cannot save|could not|failed/i)
            assert_equal count, server.requests.size, "automatic work ran although nothing could be saved"
          end
          quit(screen)
        end
      end
    end
  end

  def unattended_wakes(home)
    path, = Dir.glob(File.join(home, ".tlruby", "agent", "sessions", "*", "*.jsonl"))
    File.readlines(path).count do |line|
      data = JSON.parse(line)["data"]
      data.is_a?(Hash) && data["action"] == "claim" && data["automatic"]
    end
  end

  # allium:bounded-unattended-task-wakes
  def test_only_a_real_user_message_resets_the_unattended_chain
    with_clock do |clock, env|
      grant_chain("LOOP-MARK" => 0.05, "SPARE-MARK" => 1300, "FRESH-MARK" => 0.05)
      grant_chain("LOOP-MARK" => 600)
      grant_calls(["j1", "bash", { command: RELEASE, background: true }])
      wakes = 0
      carried_on = false
      model = lambda do |request|
        next says("summary of the talk") unless request.json.key?("tools")
        next says(wakes == 10 ? "pause-armed" : "armed") if tool_result?(request)

        if request.last_said == "carry on" && !carried_on
          carried_on = true
          arm(["FRESH-MARK", 0.05])
        elsif woken_by_timer?(request) then chain(wakes += 1)
        elsif wakes.zero? then arm(["LOOP-MARK", 0.05])
        else says("noted")
        end
      end
      ScreenFolder.make do |base|
        home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
        with_screen(model, env: env, home: home, project: project, shell: PTYScreen::JOB_SHELL,
                           cols: 100, rows: 40) do |screen, server, _|
          ready(screen)
          ask(screen, "start: user: reset the limit")
          wait_requests(screen, server, 2)
          assert_armed(server, 1)
          screen.wait_until("the chain never reached its pause", within: CHAIN) do
            wakes == 10 && tool_result?(server.requests.last)
          end
          answered(screen, "pause-armed")
          screen.wait_for("Done")
          FileUtils.touch(File.join(project, "release-job"))
          answered(screen, "noted")
          screen.wait_for("Done")

          ask(screen, "/tasks")
          screen.wait_for("╭─ Tasks ")
          screen.wait_for(/waiting/i)
          screen.key(:esc)
          screen.wait_gone("╭─ Tasks ")
          screen.key(:ctrl_z)
          screen.wait_for("STOPPED")
          screen.type("\n")
          ready(screen)
          ask(screen, "/compact")
          screen.wait_for(/summar|compact/i)
          move(clock, 700)
          screen.wait_until("the chain stopped short", within: CHAIN) do
            screen.text.match?(CAPPED) || (wakes == 20 && tool_result?(server.requests.last))
          end
          move(clock, 1400)
          screen.wait_for(CAPPED, "the limit was never announced", within: SOON)
          # A timer that is due before its run has ended is told within that run
          # and wakes nobody, so the wakes are counted where they are recorded.
          assert_equal 20, unattended_wakes(home), "the cap is twenty runs that nobody asked for"
          assert_operator wakes, :>=, 19
          quit(screen)
        end

        with_screen(model, args: ["--continue"], env: env, home: home, project: project,
                           cols: 100, rows: 40) do |screen, server, _|
          ready(screen)
          screen.wait_for(CONSENT)
          screen.wait_for(/→ No/)
          screen.type("\e[B")
          screen.key(:enter)
          screen.wait_gone("Resume saved timers?")
          move(clock, 2600)
          screen.wait_for(CAPPED, "reopening reset the count", within: SOON)
          assert_empty server.requests

          ask(screen, "carry on")
          screen.wait_until("a real message did not reset the count", within: SOON) do
            server.requests.any? && delivered(server.requests.last).include?("FRESH-MARK")
          end
          quit(screen)
        end
      end
    end
  end

  # allium:bounded-unattended-task-wakes
  def test_an_unattended_wake_cannot_grant_consent_or_escape_the_sandbox
    with_clock do |clock, env|
      ScreenFolder.make do |outside|
        escaped = File.join(outside, "escaped")
        touch = calls(["b1", "bash", { command: "touch #{escaped}" }])
        with_screen(arm(["TOUCH-MARK", 600]), says("armed"), touch, says("finished"), env: env,
                                                                    cols: 100, rows: 40) do |screen, server, _|
          ready(screen)
          ask(screen, "set it")
          answered(screen, "armed")
          assert_armed(server, 1)
          move(clock, 700)
          screen.wait_until("the woken turn never acted", within: SOON) do
            screen.text.match?(/approve|allow/i) || server.requests.size >= 4
          end
          refute_path_exists escaped, "a timer's turn wrote outside the project without consent"
          move(clock, 7200)
          if screen.text.match?(/approve|allow/i)
            assert_equal 3, server.requests.size, "a timeout answered the question"
            screen.wait_until("approval not fully drawn") { marked_choice(screen) == "No" }
            assert_asks_for(screen, "touch #{escaped}")
            sleep Patience.patient(QUIET_PASSED)
            screen.key(:esc)
          end
          answered(screen, "finished")
          refute_path_exists escaped
          quit(screen)
        end

        FakeLLM.run(touch, says("refused")) do |url, server|
          ScreenFolder.make do |home|
            environment = FakeLLM.environment(url, home, env)
            FakeLLM.tlruby(url, "-p", "touch it", env: environment, home: home)
            refute_path_exists escaped, "a run without a responder wrote outside the project"
            assert_equal 2, server.requests.size
          end
        end
      end
    end
  end

  # allium:bounded-unattended-task-wakes
  def test_a_headless_timer_grant_does_not_authorize_a_command_on_wake
    check_headless_wake({})
  end

  # allium:bounded-unattended-task-wakes
  def test_a_headless_timer_cannot_run_unconfined_when_the_sandbox_is_unavailable
    Dir.mktmpdir("timer-unavailable") do |folder|
      script = File.join(folder, "unavailable.rb")
      File.write(script, <<~RUBY)
        require #{File.expand_path("../../lib/tlruby/tools/sandbox", __dir__).inspect}
        TLRuby::Tools::Sandbox.prepend(Module.new do
          def available? = false
        end)
      RUBY
      check_headless_wake({ "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), "-r#{script}"].compact.join(" ") },
                          reason: /sandbox is unavailable/i)
    end
  end

  private

  def check_headless_wake(env, reason: nil)
    ScreenFolder.make do |project|
      ScreenFolder.make do |home|
        args = { seconds: 1, task: "PRINT-MARK" }
        approve_operation(home, project, "timer", args)
        replies = [calls(["one", "timer", args]), says("armed"),
                   calls(["b1", "bash", { command: "touch marker" }]), says("refused")]
        FakeLLM.run(*replies) do |url, server|
          _, err, status = FakeLLM.tlruby(url, "-p", "set it", home: home, chdir: project, env: env)
          assert status.success?, err
          assert_equal 4, server.requests.size
          assert_armed(server, 1)
          assert_equal ["PRINT-MARK"], delivered(server.requests.fetch(2))
          blocks = server.requests.last.json.fetch("messages").last.fetch("content")
          assert blocks.any? { |b| b["tool_use_id"] == "b1" && b["is_error"] }, blocks.inspect
          assert_match reason, JSON.generate(blocks) if reason
          refute_path_exists File.join(project, "marker")
        end
      end
    end
  end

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

  # Sets the offset of the program's wall clock, in one step.
  def move(clock, seconds)
    File.write("#{clock}.next", seconds.to_s)
    File.rename("#{clock}.next", clock)
  end

  def grant_chain(timers)
    grant_calls(*timers.map { |task, seconds| ["t", "timer", { seconds: seconds, task: task }] })
  end

  def arm(*timers)
    grant_calls(*timers.map { |task, seconds| ["t", "timer", { seconds: seconds, task: task }] })
    calls(*timers.map { |task, seconds| ["t-#{task}", "timer", { seconds: seconds, task: task }] })
  end

  # The tenth and twentieth woken turns set a timer for later. The tenth also
  # starts a command, whose end wakes too; the nineteenth leaves a spare timer.
  def chain(wakes)
    timers = [["LOOP-MARK", [10, 20].include?(wakes) ? 600 : 0.05]]
    timers << ["SPARE-MARK", 1300] if wakes == 19
    wanted = timers.map { |task, seconds| ["t-#{task}", "timer", { seconds: seconds, task: task }] }
    wanted << ["j1", "bash", { command: RELEASE, background: true }] if wakes == 10
    calls(*wanted)
  end

  # Whether the request ends with the note of a timer.
  def woken_by_timer?(request)
    content = request.json.fetch("messages").last.fetch("content")
    texts = content.is_a?(String) ? [content] : content.filter_map { |block| block["text"] }
    texts.any? { |text| FakeLLM.note?(text) && text.match?(/\b[A-Z]+-MARK\b/) }
  end

  def tool_result?(request)
    Array(request.json.fetch("messages").last["content"]).grep(Hash).any? { |block| block["type"] == "tool_result" }
  end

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
