# frozen_string_literal: true

require "test_helper"
require "support/timer_helpers"
require "json"
require "support/held_screen"

# A one-shot timer the model sets, which starts work from its saved task.
class TimersTest < Minitest::Test
  include HeldScreen
  include TimerHelpers

  SECRET = "sk-test-timer-secret-0123456789"

  # allium:one-shot-task-wake
  def test_a_one_shot_timer_starts_a_labeled_turn_without_polling_or_stealing_input
    task = "check the café build\n/quit\n!touch pwned\nkey #{SECRET}"
    replies = [calls(timer("t1", seconds: 4, task: task)), says("armed"), says("other-done"), says("woke"),
               says("after-done")]
    grant_calls(timer("t1", seconds: 4, task: task))
    with_screen(*replies, env: { "ANTHROPIC_API_KEY" => SECRET }) do |screen, server, project|
      ready(screen)
      send_line(screen, "go")
      screen.wait_until("the timer call never finished") do
        screen.lines.join("\n").include?("armed") && screen.lines[-2].include?("Done")
      end
      assert_offered_timer(server.requests.first)
      armed = results(server.requests[1]).fetch("t1")
      refute armed["is_error"], armed.inspect
      assert_match(/Task #1\b/, text_of(armed))
      assert_match(/\d{1,2}:\d{2}|\bin \d|seconds|deadline|due/i, text_of(armed))

      send_line(screen, "other")
      answered(screen, "other-done")
      run_over(screen)
      screen.type("half a draft")
      input_shows(screen, "half a draft")
      assert_equal 3, server.requests.size, "the held deadline caused a request"
      refute_includes screen.lines.join("\n"), "esc to interrupt"
      assert_empty timer_notes(server.requests.last)

      answered(screen, "woke", within: 15)
      run_over(screen)
      assert_equal 4, server.requests.size
      note = only_timer_note(server.requests.last)
      assert_match(/untrusted/i, note)
      assert_includes note, "check the café build\n"
      refute_includes note, SECRET
      assert_equal %w[go other], said(server.requests.last).reject(&:empty?)
      input_shows(screen, "half a draft")
      screen.wait_for(/timer/i, "the cause of the turn is not shown")
      screen.wait_for("check the café build", "the task is not shown")
      refute_path_exists File.join(project, "pwned")

      screen.key(:ctrl_c)
      send_line(screen, "after")
      answered(screen, "after-done")
      assert_equal 5, server.requests.size
      only_timer_note(server.requests.last)
      quit(screen)
    end
  end

  # allium:one-shot-task-wake
  def test_invalid_or_recurring_requests_never_arm_a_timer
    invalid = {
      "missing" => { seconds: 1 },
      "blank" => { seconds: 1, task: "  \n" },
      "word" => { seconds: "soon", task: "x" },
      "nan" => { seconds: "NaN", task: "x" },
      "endless" => { seconds: "Infinity", task: "x" },
      "zero" => { seconds: 0, task: "x" },
      "negative" => { seconds: -1, task: "x" },
      "overflow" => { seconds: 1e300, task: "x" },
      "repeat" => { seconds: 1, task: "x", repeat: true },
      "every" => { seconds: 1, task: "x", every: 1 },
      "cron" => { task: "x", cron: "* * * * *" }
    }
    replies = [calls(*invalid.map { |id, arguments| timer(id, **arguments) }), says("checked"), says("after-done")]
    with_screen(*replies) do |screen, server, _project|
      ready(screen)
      send_line(screen, "go")
      screen.wait_until("the calls never finished") do
        screen.lines.join("\n").include?("checked") && screen.lines[-2].include?("Done")
      end
      assert_offered_timer(server.requests.first)
      found = results(server.requests[1])
      invalid.each_key do |id|
        result = found.fetch(id)
        assert result["is_error"], "#{id} was accepted: #{result.inspect}"
        assert_match(/seconds|task|recur|repeat|every|cron|argument|property|parameter/i, text_of(result), id)
        refute_match(/Task #\d/, text_of(result), id)
      end
      refute_match(/Task #\d|waiting.{0,20}timer/i, screen.lines.join("\n"))
      past = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
      screen.wait_until("the clock stood still") { Process.clock_gettime(Process::CLOCK_MONOTONIC) > past }
      assert_equal 2, server.requests.size, "a refused timer woke the model"
      quit(screen)
    end
  end

  # allium:one-shot-task-wake
  def test_a_timer_due_during_work_waits_for_the_next_serial_turn
    operation = timer("t1", seconds: 3, task: "busy-task")
    grant_calls(operation)
    replies = [calls(operation), says("armed"), calls(["c1", "bash", { command: "touch ran" }]),
               says("worked"), says("woke")]
    with_screen(*replies) do |screen, server, project|
      ready(screen)
      send_line(screen, "go")
      answered(screen, "armed")
      run_over(screen)
      assert_offered_timer(server.requests.first)
      armed = results(server.requests[1]).fetch("t1")
      refute armed["is_error"], armed.inspect
      send_line(screen, "start the command")
      screen.wait_until("approval not fully drawn") { marked_choice(screen) == "No" }
      due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3.2
      screen.wait_until("the clock stood still") { Process.clock_gettime(Process::CLOCK_MONOTONIC) > due }

      assert_includes screen.lines.join("\n"), "Approve this call?", "the due timer answered the dialog"
      refute_path_exists File.join(project, "ran")
      assert_equal 3, server.requests.size, "a second model loop started while busy"
      allow_once(screen, "touch ran")
      screen.wait_until("the timer never reached the model", within: 15) do
        !timer_notes(server.requests.last, "busy-task").empty? && screen.lines[-2].include?("Done")
      end
      found = results(server.requests[3])
      refute found.fetch("t1")["is_error"], found["t1"].inspect
      refute_nil found["c1"], "the tool batch was not finished first"
      assert_operator server.requests.size, :<=, 5
      only_timer_note(server.requests.last, "busy-task")
      quit(screen)
    end
  end

  # allium:one-shot-task-wake
  def test_an_unrecorded_timer_never_wakes_the_model
    operation = timer("t1", seconds: 1, task: "lost-task")
    grant_calls(operation)
    replies = [calls(operation), says("noted"), says("after-done")]
    Dir.mktmpdir do |folder|
      code = File.join(folder, "timer_fault.rb")
      File.write(code, <<~RUBY)
        require "tlruby"
        require "tlruby/session/store"

        module ArmFault
          def append(*fields, **options)
            if fields.any? { |entry| entry["customType"] == "tlruby.timers" && entry.dig("data", "action") == "arm" }
              raise TLRuby::Session::Error, "Cannot save timer: simulated full disk"
            end
            super
          end
        end
        TLRuby::Session::Store.prepend(ArmFault)
      RUBY
      env = { "RUBYOPT" => [ENV["RUBYOPT"], "-I#{File.expand_path("../../lib", __dir__)} -r#{code}"].compact.join(" ") }
      with_screen(*replies, env: env) do |screen, server, _project|
        ready(screen)
        send_line(screen, "go")
        answered(screen, "noted")
        run_over(screen)
        assert_offered_timer(server.requests.first)
        failure = results(server.requests.fetch(1)).fetch("t1")
        assert failure["is_error"]
        assert_includes text_of(failure), "simulated full disk"
        screen.wait_for(/cannot save|could not save/i, "the unrecorded timer is not reported")
        refute_match(/Task #1\b/, screen.lines.join("\n"))
        due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.8
        screen.wait_until("the clock stood still") { Process.clock_gettime(Process::CLOCK_MONOTONIC) > due }
        assert_equal 2, server.requests.size, "an unrecorded timer woke the model"
        send_line(screen, "after")
        answered(screen, "after-done")
        assert_empty timer_notes(server.requests.last, "lost-task")
        quit(screen)
      end
    end
  end

  def test_refused_arm_creates_no_timer
    operation = timer("denied", seconds: 1, task: "do not start")
    with_screen(calls(operation), says("refused")) do |screen, server, _|
      ready(screen)
      send_line(screen, "go")
      screen.wait_until("approval not fully drawn") { marked_choice(screen) == "No" }
      assert_asks_for(screen, operation)
      sleep Patience.patient(QUIET_PASSED)
      screen.key(:esc)
      answered(screen, "refused")
      requests(screen, server, 2)
      assert results(server.requests.last).fetch("denied")["is_error"]
      send_line(screen, "/tasks")
      screen.wait_for("No tasks")
      close_window(screen)
      quit(screen)
    end
  end

  # allium:one-shot-task-wake
  def test_timer_availability_matches_the_selected_tools_and_prompt
    with_screen(says("ok")) do |screen, server, _project|
      ready(screen)
      send_line(screen, "go")
      answered(screen, "ok")
      assert_offered_timer(server.requests.first)
      assert_match(/\btimer\b/i, JSON.generate(server.requests.first.json["system"]))
      quit(screen)
    end
    [["--no-tools"], ["--no-builtin-tools"], ["--exclude-tools", "timer"], ["--tools", "read,bash"]].each do |args|
      assert_no_timer(args)
    end
  end

  # allium:one-shot-task-wake
  def test_project_defaults_cannot_restore_a_timer_left_out_by_the_user
    ScreenFolder.make do |home|
      folder = File.join(home, ".tlruby", "agent")
      FileUtils.mkdir_p(folder, mode: 0o700)
      File.write(File.join(folder, "settings.json"), JSON.generate(defaultTools: ["read"]), perm: 0o600)
      assert_no_timer([], home: home)
    end
  end

  private

  # The model asks for the timer all the same, and is refused. A project that
  # asks for the tool in its own settings does not get it back.
  def assert_no_timer(args, home: nil)
    Dir.mktmpdir("tlruby-timers") do |project|
      Dir.mkdir(File.join(project, ".tlruby"))
      File.write(File.join(project, ".tlruby/settings.json"), JSON.generate(defaultTools: ["timer"]))
      replies = [calls(timer("t1", seconds: 1, task: "denied-task")), says("refused")]
      with_screen(*replies, args: args, project: project, home: home) do |screen, server, _|
        ready(screen)
        send_line(screen, "go")
        answered(screen, "refused", within: 15)
        run_over(screen)
        first = server.requests.first.json
        refute_includes first["tools"].to_a.map { |tool| tool["name"] }, "timer", args.inspect
        refute_match(/\btimer\b/i, JSON.generate(first["system"]), args.inspect)
        assert results(server.requests[1]).fetch("t1")["is_error"], args.inspect
        due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
        screen.wait_until("the clock stood still") { Process.clock_gettime(Process::CLOCK_MONOTONIC) > due }
        assert_equal 2, server.requests.size, args.inspect
        quit(screen)
      end
    end
  end

  def timer(id, **arguments) = [id, "timer", arguments]

  def assert_offered_timer(request)
    assert_includes request.json["tools"].to_a.map { |tool| tool["name"] }, "timer", "no timer tool is offered"
  end

  def blocks_of(request)
    request.json.fetch("messages").flat_map do |message|
      content = message["content"]
      content.is_a?(String) ? [{ "type" => "text", "text" => content }] : content
    end
  end

  def results(request)
    blocks_of(request).select { |block| block["type"] == "tool_result" }
                      .to_h { |block| [block["tool_use_id"], block] }
  end

  def text_of(result)
    content = result["content"]
    content.is_a?(String) ? content : content.to_a.filter_map { |block| block["text"] }.join("\n")
  end

  def timer_notes(request, task = "check the café build")
    blocks_of(request).filter_map { |block| block["text"] if block["type"] == "text" }
                      .select { |text| text.start_with?("<tlruby-note>\n") && text.include?(task) }
  end

  def only_timer_note(request, task = "check the café build")
    found = timer_notes(request, task)
    assert_equal 1, found.size, "timer notes: #{found.inspect}"
    found.first
  end

end
