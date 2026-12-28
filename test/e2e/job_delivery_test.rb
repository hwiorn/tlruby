# frozen_string_literal: true

require "test_helper"
require "support/job_helpers"
require "json"
require "support/held_screen"

# A background command ends and the conversation that started it hears of it.
class JobDeliveryTest < Minitest::Test
  include HeldScreen
  include JobHelpers

  SECRET = "sk-test-job-secret-0123456789"

  # allium:session-bound-command-completion
  def test_an_idle_session_gets_one_exit_code_and_masked_tail_without_polling
    jobs = {
      "silent" => "exit 0",
      "failing" => "printf 'FAILTAIL \\303\\251\\n'; exit $((3+4))",
      "signal" => "kill -TERM $$",
      "long" => "seq -f 'line-%05g' 20000; printf 'sk-test-job-%s\\n' secret-0123456789; echo LASTLINE"
    }
    calls = jobs.map.with_index { |(name, tail), at| background("c#{at}", name, tail) }
    replies = [calls(*calls), says("started"), *jobs.keys.map { |name| says("noted-#{name}") }]
    with_jobs(*replies) do |screen, server, project|
      start(screen, jobs.keys)
      assert_equal 2, server.requests.size

      jobs.each_key.with_index(1) do |name, number|
        assert_equal number + 1, server.requests.size, "a held command caused a request"
        release(project, name)
        answered(screen, "noted-#{name}", within: 15)
        assert_equal number + 2, server.requests.size
        note = only_note(server.requests.last, number)
        assert_match(/untrusted/i, note)
        assert_equal ["go"], said(server.requests.last)
      end

      silent, failing, signal, long = (1..4).map { |number| only_note(server.requests.last, number) }
      assert_match exit_code(0), silent
      assert_match exit_code(7), failing
      assert_includes failing, "FAILTAIL é"
      assert_match(/signal|SIGTERM|\bTERM\b/i, signal)
      assert_includes long, "LASTLINE"
      refute_includes long, "line-00001"
      refute_includes long, SECRET
      assert_operator long.bytesize, :<, 60_000
      screen.wait_for(/Task #2\b/, "the job identity is not shown")
      screen.wait_for(/\b(?:exit(?:ed)?(?: (?:code|status))?|code|status)\W{0,4}7\b/i, "the end reason is not shown")
      quit(screen)
    end
  end

  # allium:session-bound-command-completion
  def test_busy_completion_waits_for_ordered_tool_results_and_user_messages
    replies = [calls(background("c1", "one", "echo ONE"), background("c2", "two", "echo TWO")), says("started"),
               calls(["c3", "bash", { command: waiting_command("tool", "echo TOOL") }]),
               says("tool-done"), says("followed-one"), says("followed-two")]
    with_jobs(*replies) do |screen, server, project, _folder, home|
      start(screen, %w[one two])
      send_line(screen, "work")
      approve_until(screen, %w[job-tool], "the foreground command never started") do
        File.exist?(File.join(project, "tool.pid"))
      end
      queue(screen, "steer-one")
      queue(screen, "follow-one", ALT_ENTER)
      queue(screen, "follow-two", ALT_ENTER)
      %w[one two].each { |name| release(project, name) }
      %w[one two].each { |name| ended(screen, project, name) }
      release(project, "tool")
      answered(screen, "followed-two", within: 15)
      run_over(screen)

      assert_equal 6, server.requests.size
      blocks = blocks_of(server.requests[3])
      result = blocks.index { |block| block["type"] == "tool_result" && block["tool_use_id"] == "c3" }
      refute_nil result, "the tool result is missing"
      [1, 2].each do |number|
        at = blocks.index { |block| note_of?(block, number) }
        refute_nil at, "Task ##{number} did not join the next request"
        assert_operator result, :<, at
        only_note(server.requests.last, number)
        assert_equal 1, recorded(home, number), "Task ##{number} is not saved once"
      end
      assert_equal %w[go work steer-one], said(server.requests[3])
      assert_equal %w[go work steer-one follow-one follow-two], said(server.requests.last)
      quit(screen)
    end
  end

  # allium:session-bound-command-completion
  def test_completion_at_settlement_or_retry_is_not_lost_or_duplicated
    pending = { project: nil, screen: nil }
    last = lambda do |request|
      next says("woke-c") unless summary_request?(request)

      release(pending[:project], "c")
      ended(pending[:screen], pending[:project], "c")
      says("summary-text")
    end
    error = JSON.generate(type: "error", error: { type: "api_error", message: "try again" })
    replies = [calls(background("c1", "a", "echo A")), says("started-a"), says("woke-a"),
               calls(background("c2", "b", "echo B")), says("started-b"), FakeLLM.raw(error, status: 500),
               says("woke-b"), calls(background("c3", "c", "echo C")), says("started-c"), last]
    settings = { "retry" => { "maxRetries" => 3, "baseDelayMs" => 10 }, "compaction" => { "keepRecentTokens" => 5 } }
    with_jobs(*replies, settings: settings) do |screen, server, project, folder, home|
      pending.replace(project: project, screen: screen)
      hold(folder, "settled")
      send_line(screen, "go")
      approve_until(screen, %w[job-a], "bash background:true did not return while the command was held") do
        File.exist?(File.join(folder, "settled.held"))
      end
      release(project, "a")
      ended(screen, project, "a")
      free(folder, "settled")
      answered(screen, "woke-a", within: 15)
      run_over(screen)
      assert_equal 3, server.requests.size
      only_note(server.requests[2], 1)

      start(screen, %w[b], text: "second", reply: "started-b")
      release(project, "b")
      answered(screen, "woke-b", within: 15)
      run_over(screen)
      assert_equal 7, server.requests.size
      server.requests.last(2).each { |request| only_note(request, 2) }

      start(screen, %w[c], text: "third", reply: "started-c")
      send_line(screen, "/compact")
      answered(screen, "woke-c", within: 20)
      run_over(screen)
      with_tools = server.requests.reject { |request| summary_request?(request) }
      assert_equal 10, with_tools.size
      only_note(with_tools.last, 3)
      [1, 2, 3].each { |number| assert_equal 1, recorded(home, number), "Task ##{number} is not saved once" }
      quit(screen)
    end
  end

  # allium:session-bound-command-completion
  def test_a_failed_event_record_cannot_start_an_untracked_turn
    replies = [calls(background("c1", "a", "echo A")), says("started"), says("after-repair")]
    with_jobs(*replies) do |screen, server, project, _folder, home|
      start(screen, %w[a])
      files = saved(home).keys
      refute_empty files
      begin
        files.each { |file| File.chmod(0o400, file) }
        release(project, "a")
        ended(screen, project, "a")
        screen.wait_for(/(?:can ?not|could not|failed to)\s+(?:be\s+)?(?:save|written|write|record)|blocked/i,
                        "the unrecorded completion is not reported")
        assert_equal 2, server.requests.size
      ensure
        files.each { |file| File.chmod(0o600, file) }
      end
      send_line(screen, "again")
      answered(screen, "after-repair", within: 15)
      run_over(screen)

      only_note(server.requests.last, 1)
      assert_equal 1, recorded(home, 1)
      quit(screen)
    end
  end

  # allium:session-bound-command-completion
  def test_cancellation_pause_and_session_switch_fence_old_wakes
    assert_a_cancelled_run_stays_stopped
    assert_a_paused_limit_is_not_resumed
    assert_a_switched_session_hears_nothing
  end

  private

  def assert_a_cancelled_run_stays_stopped
    partial = FakeLLM.reply(FakeLLM.text_events("partial"), finish: :hang)
    with_jobs(calls(background("c1", "a", "echo A")), partial, says("fresh-done")) do |screen, server, project|
      send_line(screen, "go")
      approve_until(screen, %w[job-a], "bash background:true did not return while the command was held") do
        screen.lines.join("\n").include?("partial")
      end
      screen.key(:esc)
      screen.wait_until("the run was not cancelled") { !screen.lines.join("\n").include?("esc to interrupt") }
      release(project, "a")
      ended(screen, project, "a")
      assert_equal 2, server.requests.size, "a cancelled run was restarted"
      send_line(screen, "fresh")
      answered(screen, "fresh-done", within: 15)
      assert_equal 3, server.requests.size
      quit(screen)
    end
  end

  def assert_a_paused_limit_is_not_resumed
    replies = [calls(background("c1", "a", "echo A")), says("started"), limited(600), says("fresh-done")]
    with_jobs(*replies) do |screen, server, project|
      start(screen, %w[a])
      send_line(screen, "second")
      screen.wait_for("esc to stop waiting", "the limit never paused the run")
      release(project, "a")
      ended(screen, project, "a")
      assert_equal 3, server.requests.size, "a paused limit was restarted"
      screen.key(:esc)
      screen.wait_until("the wait was not stopped") { !screen.lines.join("\n").include?("esc to stop waiting") }
      screen.wait_for("Operation aborted", "the aborted wait never settled")
      send_line(screen, "fresh")
      answered(screen, "fresh-done", within: 15)
      assert_equal 4, server.requests.size
      quit(screen)
    end
  end

  def assert_a_switched_session_hears_nothing
    with_jobs(calls(background("c1", "a", "echo A")), says("started"), says("fresh-done")) do |screen, server, project|
      start(screen, %w[a])
      send_line(screen, "/new")
      screen.wait_for("New session started", "the session was not switched")
      release(project, "a")
      ended(screen, project, "a")
      send_line(screen, "fresh")
      answered(screen, "fresh-done", within: 15)
      run_over(screen)
      assert_equal 3, server.requests.size
      assert_empty notes(server.requests.last).grep(/Task #1\b/)
      assert_equal ["fresh"], said(server.requests.last)
      quit(screen)
    end
  end

  # Yields the screen, server, project, the folder that holds hooks and the home.
  # Every held command is let go at the end, also after a failure.
  def with_jobs(*replies, settings: nil)
    ScreenFolder.make do |base|
      home, folder, project = %w[home folder project].map do |name|
        File.join(base, name).tap { |path| Dir.mkdir(path) }
      end
      write(home, settings) if settings
      env = { "TLRUBY_TEST_MODS" => "held", "TLRUBY_TEST_HELD" => folder, "ANTHROPIC_API_KEY" => SECRET }
      with_screen(*replies, command: HeldScreen::WITH_MODS, env: env, home: home, project: project, cols: 100,
                            rows: 40) do |screen, server, _|
        ready(screen)
        yield screen, server, project, folder, home
      ensure
        %w[silent failing signal long one two tool a b c].each { |name| release(project, name) }
      end
    end
  end

  # A command that stays until its file appears, for thirty seconds at most.
  def waiting_command(name, tail)
    ": job-#{name}; echo $$ > #{name}.pid; i=0; " \
      "while [ ! -e #{name}.go ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done; #{tail}"
  end

  def background(id, name, tail) = [id, "bash", { command: waiting_command(name, tail), background: true }]

  def release(project, name) = File.write(File.join(project, "#{name}.go"), "")

  # Waits until the command has ended and its owner has reaped it.
  def ended(screen, project, name)
    file = File.join(project, "#{name}.pid")
    screen.wait_until("command #{name} never ended", within: 15) do
      next false unless File.size?(file)

      begin
        Process.kill(0, Integer(File.read(file))) && false
      rescue Errno::ESRCH
        true
      end
    end
  end

  def start(screen, names, text: "go", reply: "started")
    send_line(screen, text)
    approve_until(screen, names.map { |name| "job-#{name}" },
                  "bash background:true did not return while the command was held") do
      screen.lines.join("\n").include?(reply) && screen.lines[-2].include?("Done")
    end
  end

  def approve_until(screen, expected, message, within: 15)
    screen.wait_until(message, within: within) do
      flunk "unexpected approval for #{expected.inspect}: #{screen.text}" if window_rows(screen)

      yield
    end
  end

  # A user-role block holding only tool results is not user input.
  def said(request)
    request.json.fetch("messages").select { |message| message["role"] == "user" }.flat_map do |message|
      body = message.fetch("content")
      body.is_a?(String) ? [body] : body.filter_map { |item| item["text"] if item["type"] == "text" }
    end.reject { |text| FakeLLM.note?(text) }
  end

  # In-place compaction deliberately keeps the same prefix and tools.
  def summary_request?(request)
    request.last_said.to_s.start_with?("Stop working on the task. Do not call any tools")
  end

  def blocks_of(request)
    request.json.fetch("messages").flat_map do |message|
      content = message["content"]
      content.is_a?(String) ? [{ "type" => "text", "text" => content }] : content
    end
  end

  def notes(request)
    blocks_of(request).filter_map { |block| block["text"] if block["type"] == "text" }
                      .select { |text| text.start_with?("<tlruby-note>\n") }
  end

  def note_of?(block, number)
    block["type"] == "text" && block["text"].start_with?("<tlruby-note>\n") && block["text"].match?(/Task ##{number}\b/)
  end

  def only_note(request, number)
    found = notes(request).grep(/Task ##{number}\b/)
    assert_equal 1, found.size, "notes of Task ##{number}: #{found.inspect}"
    found.first
  end

  def recorded(home, number)
    saved(home).values.flatten(1).count do |record|
      record["type"] == "custom_message" && record["content"].to_s.match?(/Task ##{number}\b/)
    end
  end

  def exit_code(number) = /\b(?:exit(?:ed)?(?:[ _-]?(?:code|status))?|code|status)(?:\s+with)?\W{0,4}#{number}\b/i
end
