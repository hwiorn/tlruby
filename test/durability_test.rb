# frozen_string_literal: true

require "test_helper"
require "support/approved_operations"
require "support/session_files"

# The real exe/tlruby is ended at chosen and at random moments, or its disk is
# made to run out, and then asked to go on.
class DurabilityTest < Minitest::Test
  include ApprovedOperations
  include SessionFiles

  ROOT = File.expand_path("..", __dir__)

  def setup
    @root = Dir.mktmpdir("tlruby-durability")
    @home = File.join(@root, "home")
    @project = File.join(@root, "project")
    Dir.mkdir(@home)
    Dir.mkdir(@project)
    @written = File.join(@project, "a.txt")
  end

  def teardown = FileUtils.rm_rf(@root)

  def run_in_project(url, *args, **options) = tlruby(url, @home, *args, chdir: @project, **options)

  # Each command a fake model is to make, granted for that one call alone.
  def approve_commands(commands, home: @home)
    commands.each { |command| approve_operation(home, @project, "bash", { command: command }) }
  end

  # A model that asks for the write until its history holds an answer to it, as
  # one that cannot see what it already asked for would.
  def writer(id = "toolu_1", content: "x")
    lambda do |request|
      answered = request.json["messages"].any? do |message|
        Array(message["content"]).grep(Hash).any? { |block| block["tool_use_id"] == id }
      end
      next FakeLLM.reply(FakeLLM.text_events("done")) if answered

      FakeLLM.reply(FakeLLM.tool_events([id, "write", { path: "a.txt", content: content }]))
    end
  end

  # Ends a run at +moment+, removes what it wrote and goes on in its session.
  def interrupt_and_resume(moment)
    FakeLLM.run(writer) do |url, server|
      _, _, status = run_in_project(url, "-p", "써 줘", at: moment)
      assert_equal Signal.list.fetch("KILL"), status.termsig
      wrote = File.exist?(@written)
      FileUtils.rm_f(@written)

      saved = session_files(@home)
      session = saved.empty? ? [] : ["--session", saved.first]
      out, err, status = run_in_project(url, "-p", "계속", *session)

      refute_path_exists @written, "interrupted write ran again"
      assert_equal 1, saved.size
      assert_equal ["done\n", 0], [out, status.exitstatus]
      assert_equal "warning: 1 tool call was interrupted and was not run again\n", err
      yield wrote, tool_results(server.requests.last), records(saved.first)
    end
  end

  def test_a_write_whose_result_was_lost_is_not_run_again
    interrupt_and_resume("after-execute") do |wrote, results, written|
      assert wrote, "the write should have happened before the kill"
      assert_equal [["toolu_1", true]], results.map { |result| result.values_at("tool_use_id", "is_error") }
      assert_includes results.first["content"], "It had started, so it may have finished"
      assert_includes results.first["content"], "It was not run again."
      marks = written.select { |record| record["customType"] == "tlruby.tool_start" }
      assert_equal [{ "toolCallId" => "toolu_1", "toolName" => "write" }], marks.map { |mark| mark["data"] }
      assert_equal 1, written.count { |record| record.dig("message", "role") == "toolResult" }
    end
  end

  def test_a_write_killed_before_it_touched_the_file_is_reported_as_started
    interrupt_and_resume("before-execute") do |wrote, results, _|
      refute wrote
      assert_includes results.first["content"], "It had started"
    end
  end

  def test_a_write_killed_before_it_started_is_reported_as_not_run
    interrupt_and_resume("before-start") do |wrote, results, written|
      refute wrote
      assert_equal "The run was interrupted before this tool call started. It was not run.",
                   results.first["content"]
      assert_empty written.select { |record| record["customType"] == "tlruby.tool_start" }
    end
  end

  def test_the_call_and_its_start_mark_are_on_disk_while_the_tool_runs
    command = "cp \"$(find #{@home}/.tlruby -name '*.jsonl')\" seen.jsonl"
    approve_commands([command])
    call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "bash", { command: command }]))
    FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, _server|
      run_in_project(url, "-p", "go")

      seen = records(File.join(@project, "seen.jsonl"))
      assert_equal "toolu_1", seen[-3].dig("message", "content", 0, "id")
      assert_equal %w[tlruby.tool_calls tlruby.tool_start], seen.last(2).map { |record| record["customType"] }
    end
  end

  def test_repeated_kills_and_resumes_keep_every_call_answered_once
    replies = %w[one two three].flat_map do |id|
      [FakeLLM.reply(FakeLLM.tool_events([id, "write", { path: "#{id}.txt", content: id }]))]
    end
    FakeLLM.run(*replies, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, _server|
      %w[before-start before-execute after-execute].each do |moment|
        saved = session_files(@home)
        session = saved.empty? ? [] : ["--session", saved.first]
        _, _, status = run_in_project(url, "-p", moment, *session, at: moment)
        assert_equal Signal.list.fetch("KILL"), status.termsig
      end
      out, = run_in_project(url, "-p", "end", "--session", session_files(@home).first)

      assert_equal "done\n", out
      assert_equal ["three.txt"], Dir.children(@project)
      answered = records(session_files(@home).first).filter_map { |record| record.dig("message", "toolCallId") }
      assert_equal %w[one two three], answered
    end
  end

  def test_a_record_that_cannot_be_written_leaves_the_tool_unrun
    FakeLLM.run(writer(content: "y" * 5000)) do |url, server|
      out, err, status = run_in_project(url, "-p", "go", at: "file-size-limit", rlimit_fsize: 4000)

      assert_equal [1, ""], [status.exitstatus, out]
      # The error log is on the same full disk, which is said once, after.
      assert_match(/\Acannot save the session to .*File too large.*\ncannot write the error log at .*\n\z/, err)
      refute_path_exists @written
      assert_equal 1, server.requests.size
    end
  end

  def test_a_start_mark_that_cannot_be_written_leaves_the_tool_unrun
    require "tlruby"
    require "tlruby/session/store"
    require "tlruby/tools/pipeline"
    require "tlruby/tools/write"

    outcome = apart do
      Signal.trap("XFSZ", "IGNORE")
      warnings = StringIO.new
      path = File.join(@project, "s.jsonl")
      store = TLRuby::Session::Store.open(path, cwd: @project, warnings: warnings)
      store.record(TLRuby::LLM::UserMessage.new(content: "go"))
      kernel = TLRuby::Kernel.new(warnings: warnings)
      [TLRuby::Session::Plugin.new(store, warnings: warnings), TLRuby::Tools::Pipeline::Plugin.new,
       TLRuby::Tools::Write::Plugin.new].each { |plugin| kernel.load(plugin) }
      # One byte: the mark does not fit and the write of "x" would. A limit at
      # the file's size would not stop the mark on macOS, which measures from
      # where the file was opened and not from the end an append goes to.
      Process.setrlimit(:FSIZE, 1)
      call = TLRuby::LLM::ToolCall.new(id: "t1", name: "write", arguments: { "path" => @written, "content" => "x" })
      result = kernel.service("tools").call(call)
      JSON.generate([result.is_error, result.content.first.text, warnings.string])
    end

    failed, told_model, told_user = JSON.parse(outcome)
    assert failed
    assert_match(/\Acannot save the session to .*File too large/, told_model)
    assert_match(/\Awrite did not run: cannot save the session to /, told_user)
    refute_path_exists @written
  end

  def test_a_disk_that_fills_during_a_write_leaves_a_session_that_opens
    long = FakeLLM.reply(FakeLLM.text_events("z" * 5000))
    FakeLLM.run(long, FakeLLM.reply(FakeLLM.text_events("back"))) do |url, server|
      # macOS counts the limit from where the file was opened, not from its end:
      # every append takes that many bytes more of what is still owed. There the
      # limit is so small that the appends of the run never make up the record.
      mac = RUBY_PLATFORM.include?("darwin")
      _, err, status = run_in_project(url, "-p", "one", at: "file-size-limit", rlimit_fsize: mac ? 1000 : 3000)
      assert_equal 1, status.exitstatus
      assert_match(/\Acannot save the session to .*File too large/, err)
      path = session_files(@home).first
      assert_equal 3000, File.size(path) unless mac
      refute File.binread(path).end_with?("\n"), "the write was not cut short"

      out, err, = run_in_project(url, "-p", "two", "--session", path)

      assert_equal "back\n", out
      assert_match(/\Awarning: skipped 1 unreadable line in .*\n\z/, err)
      assert_equal %w[one two], server.requests.last.spoken["messages"].map { |message| message.dig("content", 0, "text") }
      assert_equal 1, File.readlines(path).count { |line| !line.start_with?("{") || !line.end_with?("}\n") }
    end
  end

  def test_a_half_written_last_line_is_dropped_with_a_notice
    FakeLLM.run(text: "ok") do |url, server|
      run_in_project(url, "-p", "one", "two")
      path = session_files(@home).first
      # The last line is the turn's verdict; without it, the reply is cut.
      File.write(path, File.readlines(path)[0...-1].join)
      File.truncate(path, File.size(path) - 20)

      out, err, = run_in_project(url, "-p", "three", "--session", path)

      assert_equal "ok\n", out
      assert_match(/\Awarning: skipped 1 unreadable line in #{path} \(line \d+\)\n\z/, err)
      sent = server.requests.last.spoken["messages"]
      assert_equal %w[one ok two three], sent.map { |message| message.dig("content", 0, "text") }
      broken = File.readlines(path).grep_v(/\}\n\z/)
      assert_equal 1, broken.size
      assert broken.first.end_with?("\n"), "the next record was glued to the half line"
    end
  end

  def test_an_empty_file_is_used_as_a_new_session
    path = File.join(@root, "empty.jsonl")
    File.write(path, "")
    FakeLLM.run(text: "ok") do |url, _server|
      out, err, = run_in_project(url, "-p", "hi", "--session", path)

      assert_equal ["ok\n", ""], [out, err]
      assert_equal %w[session model_change thinking_level_change custom_message message message custom],
                   records(path).map { |record| record["type"] }
    end
  end

  def test_one_record_is_on_disk_within_five_milliseconds
    require "tlruby/llm/message"
    require "tlruby/session/store"

    # Inside the repository, so that the disk measured is the one it lives on
    # and not a /tmp held in memory.
    Dir.mktmpdir("tmp-sync", ROOT) do |folder|
      store = TLRuby::Session::Store.open(File.join(folder, "s.jsonl"), cwd: folder, warnings: StringIO.new)
      store.record(TLRuby::LLM::UserMessage.new(content: "first"))
      times = Array.new(100) do
        message = TLRuby::LLM::UserMessage.new(content: "x" * 2000)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        store.record(message)
        (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
      end.sort
      store.close
      puts format("one record: median %.2f ms, p95 %.2f ms, max %.2f ms", times[50], times[95], times.last)

      assert_operator times[50], :<=, 5.0
    end
  end

  # A model that answers each prompt with one bash call and then a word.
  def crasher
    # More than the turns the run can ask for; one past them fails the request.
    commands = Array.new(500) { |index| "echo toolu_#{index + 1} >> ran.log" }
    approve_commands(commands)
    asked = 0
    lambda do |request|
      last = request.json["messages"].last["content"]
      next FakeLLM.reply(FakeLLM.text_events("ok")) if Array(last).grep(Hash).any? { |block| block["type"] == "tool_result" }

      id = "toolu_#{asked += 1}"
      FakeLLM.reply(FakeLLM.tool_events([id, "bash", { command: commands.fetch(asked - 1) }]))
    end
  end

  # One run of +prompts+ that is killed once the server has been asked +after+
  # more times, unless it ends first. Returns what it wrote to stderr.
  def run_and_kill(url, server, prompts, after:, pause:)
    session = session_files(@home).first
    errors = File.join(@root, "errors")
    target = server.requests.size + after
    pid = Process.spawn(environment(url, @home), FakeLLM::EXE, "-p", *prompts, *(["--session", session] if session),
                        chdir: @project, out: File::NULL, err: errors)
    ended = nil
    wait_until(30) { server.requests.size >= target || (ended = Process.wait(pid, Process::WNOHANG)) }
    unless ended
      sleep pause
      finish(pid)
      pid = nil
    end
    File.read(errors)
  ensure
    finish(pid) if pid && !ended
  end

  def finished_turns
    path = session_files(@home).first
    path ? records(path).count { |record| record.dig("message", "stopReason") == "stop" } : 0
  end

  def test_three_hundred_turns_survive_being_killed_at_random_moments
    seed = Integer(ENV.fetch("CRASH_SEED") { Random.new_seed % 1_000_000 }.to_s)
    puts "crash test seed #{seed} (CRASH_SEED=#{seed} repeats it)"
    random = Random.new(seed)
    model = crasher
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    runs = 0
    notices = []
    FakeLLM.run(model) do |url, server|
      while finished_turns < 300 && Process.clock_gettime(Process::CLOCK_MONOTONIC) - started < patient(120)
        prompts = Array.new(20) { |index| "run #{runs} turn #{index}" }
        notices.concat(run_and_kill(url, server, prompts, after: random.rand(1..30),
                                                          pause: random.rand * 0.02).lines)
        runs += 1
      end
      out, err, status = run_in_project(url, "-p", "last", "--session", session_files(@home).first)
      assert_equal ["ok\n", 0], [out, status.exitstatus], "seed #{seed}: #{err}"
      notices.concat(err.lines)
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    puts format("%d turns, %d runs, %.1f s", finished_turns, runs + 1, elapsed)

    expected = /\Awarning: (skipped \d+ unreadable lines? in |\d+ tool calls? w(as|ere) interrupted)/
    assert_empty notices.grep_v(expected), "seed #{seed}"
    assert_operator finished_turns, :>=, 300, "seed #{seed}"
    assert_intact(session_files(@home).first, seed)
    assert_time(elapsed, :<=, 60, "seed #{seed}")
  end

  # Three commands of which the second waits until the file go is there.
  THREE_COMMANDS = [
    "echo one >> ran.log; echo one-done",
    "echo two >> ran.log; while [ ! -e go ]; do sleep 0.05; done; echo two-done",
    "echo three >> ran.log; echo three-done"
  ].freeze

  def three_commands
    FakeLLM.tool_events(*THREE_COMMANDS.map.with_index(1) { |command, n| ["toolu_#{n}", "bash", { command: command }] })
  end

  def saved_early
    path = session_files(@home).first
    return [] unless path

    records(path).filter_map do |record|
      record.dig("data", "message") if record["customType"] == "tlruby.tool_result"
    end
  end

  # What the model was sent of each call, without the mark for the cache.
  def sent_results(server) = tool_results(server.requests.last).map { |block| block.except("cache_control") }

  def unkilled_results
    home = File.join(@root, "unkilled")
    approve_commands(THREE_COMMANDS, home: home)
    File.write(File.join(@project, "go"), "")
    replies = [FakeLLM.reply(three_commands), FakeLLM.reply(FakeLLM.text_events("done"))]
    FakeLLM.run(*replies) do |url, server|
      _, err, status = tlruby(url, home, "-p", "run them", chdir: @project)

      assert_equal ["", 0], [err, status.exitstatus]
      return sent_results(server)
    end
  ensure
    FileUtils.rm_f(File.join(@project, "go"))
    FileUtils.rm_f(File.join(@project, "ran.log"))
  end

  def test_the_results_that_were_there_when_tlruby_was_killed_are_still_there
    unkilled = unkilled_results
    approve_commands(THREE_COMMANDS)
    FakeLLM.run(FakeLLM.reply(three_commands), FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
      pid = Process.spawn(environment(url, @home), FakeLLM::EXE, "-p", "run them",
                          chdir: @project, out: File::NULL, err: File::NULL)
      begin
        wait_until(30) { saved_early.size == 2 && File.exist?(ran) && File.readlines(ran).size == 3 }
      ensure
        finish(pid)
        File.write(File.join(@project, "go"), "")
      end

      out, err, status = run_in_project(url, "--continue", "-p", "go on")

      assert_equal ["done\n", "warning: 1 tool call was interrupted and was not run again\n", 0],
                   [out, err, status.exitstatus]
      resumed = sent_results(server)

      assert_equal(%w[toolu_1 toolu_2 toolu_3], resumed.map { |block| block["tool_use_id"] })
      assert_equal unkilled.values_at(0, 2), resumed.values_at(0, 2)
      assert_includes resumed[1].to_s, "It had started"
      assert_equal %w[one three two], File.readlines(ran, chomp: true).sort, "a command ran again"
    end
  end

  def ran = File.join(@project, "ran.log")

  # A model that runs three commands at every prompt, each writing its own line
  # after its own wait, and gives every turn the same call ids.
  def several(rounds, random)
    # Drawn and granted before the first run, so that no kill lands in a grant.
    commands = (1..60).map do |name|
      Array.new(3) do |index|
        "sleep #{random.rand(0.15).round(3)}; echo #{name}-#{index} >> ran.log; echo out-#{name}-#{index}"
      end
    end
    approve_commands(commands.flatten)
    turn = 0
    lambda do |request|
      last = request.json["messages"].last["content"]
      next FakeLLM.reply(FakeLLM.text_events("done")) if Array(last).grep(Hash).any? { |b| b["type"] == "tool_result" }

      turn += 1
      calls = commands.fetch(turn - 1).map.with_index do |command, index|
        rounds[[turn, index]] = "out-#{turn}-#{index}"
        ["call_#{index}", "bash", { command: command }]
      end
      FakeLLM.reply(FakeLLM.tool_events(*calls))
    end
  end

  # What the file holds for each call of each turn: what was saved early and
  # what was recorded as its result.
  def turns_in(path)
    records(path).each_with_object([]) do |record, turns|
      message = record["message"]
      if message && message["role"] == "assistant" && message["content"].any? { |b| b["type"] == "toolCall" }
        turns << { early: {}, results: [] }
      elsif record["customType"] == "tlruby.tool_result"
        turns.last[:early][record.dig("data", "message", "toolCallId")] = record.dig("data", "message", "content")
      elsif message && message["role"] == "toolResult"
        turns.last[:results] << message
      end
    end
  end

  def test_no_finished_result_is_lost_and_no_call_runs_twice_when_killed_at_random_moments
    seed = Integer(ENV.fetch("CRASH_SEED") { Random.new_seed % 1_000_000 })
    random = Random.new(seed)
    outputs = {}
    model = several(outputs, random)
    saved = 0
    FakeLLM.run(*[model] * 400) do |url, server|
      25.times do |round|
        prompts = round.zero? ? ["-p", "go"] : ["--continue", "-p", "go on"]
        run_and_kill(url, server, prompts, after: 1, pause: random.rand(0.4))
        path = session_files(@home).first
        next unless path

        saved += turns_in(path).sum { |turn| turn[:results].empty? ? turn[:early].size : 0 }
        _, err, status = run_in_project(url, "--continue", "-p", "what happened?")

        assert_equal 0, status.exitstatus, "seed #{seed} round #{round}: #{err}"
      end
    end

    turns_in(session_files(@home).first).each.with_index do |turn, number|
      assert_equal %w[call_0 call_1 call_2], turn[:results].map { |result| result["toolCallId"] }, "seed #{seed}"
      turn[:early].each do |id, content|
        kept = turn[:results].find { |result| result["toolCallId"] == id }

        assert_equal content, kept["content"], "seed #{seed} turn #{number}: the saved result of #{id} was not used"
      end
    end
    lines = File.exist?(ran) ? File.readlines(ran, chomp: true) : []

    assert_equal lines.uniq, lines, "seed #{seed}: a command ran again"
    assert_operator saved, :>, 0, "seed #{seed}: no kill left a turn with saved results only"
  end

  def assert_intact(path, seed)
    written = records(path).drop(1)
    ids = written.map { |record| record["id"] }
    assert_equal ids.uniq, ids, "seed #{seed}: an id was used twice"
    known = ids.to_h { |id| [id, true] }
    lost = written.reject { |record| record["parentId"].nil? || known[record["parentId"]] }
    assert_empty lost, "seed #{seed}: entries lost their parent"

    called = written.flat_map { |record| Array(record.dig("message", "content")) }
                    .select { |block| block["type"] == "toolCall" }.map { |block| block["id"] }
    answered = written.filter_map { |record| record.dig("message", "toolCallId") }
    assert_equal called.sort, answered.sort, "seed #{seed}: every call has one result"

    ran = File.readlines(File.join(@project, "ran.log"), chomp: true)
    assert_equal ran.uniq, ran, "seed #{seed}: interrupted write ran again"
    marked = written.filter_map { |record| record.dig("data", "toolCallId") }
    assert_empty ran - (called & marked), "seed #{seed}: a tool ran before it was on disk"
  end
end
