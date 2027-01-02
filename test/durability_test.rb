# frozen_string_literal: true

require "test_helper"
require "support/approved_operations"
require "support/images"
require "support/session_files"
require "tlruby/session/store"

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
      assert_match(/\Awarning: skipped 1 unreadable line in #{File.realpath(path)} \(line \d+\)\n\z/, err)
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
      assert_equal %w[session model_change thinking_level_change custom_message message session_info message custom],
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

  # REQ-FOLLOW-32. Count the payload itself, not just the number of logical results.
  def read_image(path, paired: true)
    image = TestImages.png(512, 512, noise: true)
    File.binwrite(File.join(@project, "noise.png"), image)
    File.write(@written, "tiny")
    calls = [["photo", "read", { path: "noise.png" }]]
    calls << ["words", "read", { path: "a.txt" }] if paired
    FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(*calls)), FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
      out, err, status = run_in_project(url, "-p", "read", "--session", path)
      assert_equal ["done\n", "", 0], [out, err, status.exitstatus]
      sent = sent_results(server)
      assert_equal calls.map(&:first), sent.map { |result| result["tool_use_id"] }
      picture = sent.first.fetch("content").find { |block| block["type"] == "image" }
      assert picture.dig("source", "data").unpack1("m0") == image
    end
    File.unlink(File.join(@project, "noise.png"), @written)
    [image].pack("m0")
  end

  def with_store(path, warnings = StringIO.new)
    store = TLRuby::Session::Store.open(path, cwd: @project, warnings: warnings)
    yield store
  ensure
    store&.close
  end

  def assert_read_back(path, payload)
    warnings = StringIO.new
    with_store(path, warnings) do |store|
      results = store.resume.grep(TLRuby::LLM::ToolResultMessage)
      assert_equal %w[photo words], results.map(&:tool_call_id)
      assert_equal [false, false], results.map(&:is_error)
      assert results.first.content.grep(TLRuby::LLM::Image).fetch(0).data == payload
      assert_includes texts(results).last, "tiny"
      # Both replay and compaction consume individual entries.
      result = store.branch.find { |entry| entry.dig("message", "toolCallId") == "photo" }
      one = TLRuby::Session::Entry.context([result]).first.fetch(0)
      assert one.content.grep(TLRuby::LLM::Image).fetch(0).data == payload
      assert_equal result.dig("message", "timestamp"), one.timestamp
      yield store if block_given?
    end
    assert_empty warnings.string
  end

  def test_a_paired_read_stores_the_image_once_and_reopens_in_call_order
    single, pair, legacy, copy, page = %w[single.jsonl pair.jsonl legacy.jsonl copy.jsonl page.html].map do |name|
      File.join(@root, name)
    end
    payload = read_image(single, paired: false)
    assert_equal 1, File.binread(single).split(payload, -1).size - 1
    assert_empty records(single).select { |entry| entry["customType"] == "tlruby.tool_result" }
    assert read_image(pair) == payload
    early = records(pair).select { |entry| entry["customType"] == "tlruby.tool_result" }
    assert_equal %w[photo words], early.map { |entry| entry.dig("data", "message", "toolCallId") }.sort
    assert early.any? { |entry| entry.dig("data", "message", "content").any? { |block| block["data"] == payload } }
    puts "journal: #{payload.bytesize} payload bytes, #{File.size(single)} single, #{File.size(pair)} paired"
    assert_equal 1, File.binread(pair).split(payload, -1).size - 1
    assert_operator File.size(pair) - File.size(single), :<, payload.bytesize

    before = File.binread(pair)
    assert_read_back(pair, payload) do |store|
      write_session(legacy, store.header, *store.entries)
      TLRuby::Session::Export.write(TLRuby::Session::Export.snapshot(store), copy)
    end
    assert File.binread(pair) == before
    assert_equal 2, File.binread(legacy).split(payload, -1).size - 1
    old = File.binread(legacy)
    assert_read_back(legacy, payload)
    assert File.binread(legacy) == old
    source = TLRuby::Session::Export.read(pair, warnings: StringIO.new)
    TLRuby::Session::Export.write(source, page)
    assert_equal 1, File.binread(page).split(payload, -1).size - 1
    forked = TLRuby::Session::Store.fork(pair, cwd: @project, warnings: StringIO.new, folder: @root)
    begin
      forked.rename("independent")
    ensure
      forked.close
    end
    File.unlink(single, pair, legacy)
    [forked.path, copy].each do |path|
      assert_equal 1, File.binread(path).split(payload, -1).size - 1
      assert_read_back(path, payload)
    end
  end

  def test_recovering_journaled_results_does_not_copy_the_image_again
    path = File.join(@root, "stopped.jsonl")
    payload = read_image(path)
    entries = records(path)
    last = entries.rindex { |entry| entry["customType"] == "tlruby.tool_result" }
    [0, 1].each do |ordered|
      write_session(path, *entries.take(last + 1 + ordered))
      before = File.size(path)
      assert_equal ordered, records(path).count { |entry| entry.dig("message", "role") == "toolResult" }
      with_store(path) { |store| store.resume }
      recovered = File.binread(path)
      assert_operator recovered.bytesize - before, :<, payload.bytesize
      assert_equal 1, recovered.split(payload, -1).size - 1
      assert_read_back(path, payload)
      assert File.binread(path) == recovered
    end
  end

  def journal_turn(store, *blocks)
    calls = %w[same small].map { |id| TLRuby::LLM::ToolCall.new(id: id, name: "read") }
    store.record(TLRuby::LLM::AssistantMessage.new(model: "m", content: calls, stop_reason: "toolUse"))
    calls.each { |call| store.tool_started(call) }
    result = TLRuby::LLM::ToolResultMessage.new(tool_call_id: "same", tool_name: "read", content: blocks, timestamp: 8)
    small = TLRuby::LLM::ToolResultMessage.new(tool_call_id: "small", tool_name: "read",
                                               content: [TLRuby::LLM::Text.new("ok")])
    store.keep_result(small)
    store.keep_result(result)
    store.record(block_given? ? yield(result) : result)
    store.record(small)
  end

  def test_journal_reuses_only_unchanged_blocks_and_retains_final_metadata_and_masking
    path, copy = %w[mixed.jsonl masked.jsonl].map { |name| File.join(@root, name) }
    secret = "fake-value-for-export"
    text = TLRuby::LLM::Text.new("long text " * 130 + secret)
    picture = TLRuby::LLM::Image.new(data: "A" * 1500, mime_type: "image/png")
    old = TLRuby::LLM::Text.new("old " * 330)
    changed = TLRuby::LLM::Text.new("new " * 330)
    final = TLRuby::LLM::ToolResultMessage.new(tool_call_id: "same", tool_name: "read", content: [text, picture, changed],
                                              timestamp: 19, details: { status: "final" }, is_error: true)
    with_store(path) do |store|
      journal_turn(store, text, picture, old) { final }
      assert_equal final.content.map(&:to_h), store.messages[-2].content.map(&:to_h)
    end
    raw = File.read(path)
    [text.text, picture.data, old.text, changed.text].each { |bytes| assert_equal 1, raw.split(bytes, -1).size - 1 }
    assert_equal "ok", records(path).last.dig("message", "content", 0, "text")
    with_store(path) do |store|
      assert_equal final.to_h, store.resume[-2].to_h
    end
    details = TLRuby::Session::Details.new(path)
    details.step until details.done?
    page, = details.records(details.chain.size - 2, 1)
    blocks = page.first.dig("message", "content")
    assert_equal [text.text, "image", changed.text], [blocks[0]["text"], blocks[1]["type"], blocks[2]["text"]]
    TLRuby::KeyMask::SHARED.add(secret)
    source = TLRuby::Session::Export.read(path, warnings: StringIO.new)
    TLRuby::Session::Export.write(source, copy)
    refute_includes File.read(copy), secret
    masked = text.text.sub(secret, "[redacted]")
    assert_equal 1, File.read(copy).split(masked, -1).size - 1
    with_store(copy) { |store| assert_equal masked, store.resume[-2].content.first.text }
  end

  def same_id_turns
    path = File.join(@root, "reused.jsonl")
    with_store(path) do |store|
      %w[A B].each do |char|
        journal_turn(store, TLRuby::LLM::Image.new(data: char * 1500, mime_type: "image/png"))
      end
    end
    path
  end

  def test_journal_export_keeps_images_with_their_turn_when_call_ids_repeat
    page = File.join(@root, "reused.html")
    source = TLRuby::Session::Export.read(same_id_turns, warnings: StringIO.new)
    TLRuby::Session::Export.write(source, page)
    assert_equal ["A" * 1500, "B" * 1500], File.read(page).scan(/base64,([AB]+)/).flatten
  end

  def test_damaged_result_references_cannot_reuse_another_turns_image
    path = same_id_turns
    clean = File.binread(path)
    changes = {
      missing: ->(ref, *) { ref["entryId"] = "missing" },
      former_turn: lambda do |ref, _, rows|
        first = rows.find { |row| row.dig("message", "toolCallId") == "same" }
        ref.replace(first.dig("message", "content", 0, "tlrubyResult"))
      end,
      wrong_call: ->(_, early, *) { early["data"]["message"]["toolCallId"] = "small" },
      wrong_type: ->(_, early, *) { early["data"]["message"]["content"][0]["type"] = "text" },
      wrong_index: ->(ref, *) { ref["block"] = -1 },
      wrong_turn: ->(ref, *) { ref["turnId"] = "other" },
      non_integer: ->(ref, *) { ref["block"] = 0.0 },
      wrong_version: ->(ref, *) { ref["version"] = 2 },
      changed_bytes: ->(_, early, *) { early["data"]["message"]["content"][0]["data"] = "C" * 1500 },
      chained: ->(_, early, rows) { early["data"]["message"]["content"] = rows[-2]["message"]["content"] },
      duplicate: ->(_, early, rows) { rows.insert(-2, early.dup) },
      foreign_branch: ->(_, early, rows) { rows[-2]["parentId"] = early["parentId"] },
      forward: ->(_, _, rows) { rows[-3], rows[-2] = rows[-2], rows[-3] }
    }
    changes.each do |damage, corrupt|
      rows = clean.lines.map { |line| JSON.parse(line) }
      ref = rows[-2].dig("message", "content", 0, "tlrubyResult")
      refute_nil ref, "missing native link"
      corrupt.call(ref, rows[-3], rows)
      write_session(path, *rows)
      before = File.binread(path)
      warnings = StringIO.new
      with_store(path, warnings) do |store|
        results = store.resume.grep(TLRuby::LLM::ToolResultMessage)
        assert_equal %w[same small same small], results.map(&:tool_call_id), damage.to_s
        assert_equal "A" * 1500, results.first.content.first.data
        assert results[-2].is_error, damage.to_s
        assert_empty results[-2].content.grep(TLRuby::LLM::Image)
        assert_match(/unavailable/i, texts(results)[-2])
      end
      assert_match(/unavailable/i, warnings.string, damage.to_s)
      assert File.binread(path) == before, damage.to_s
    end
  end

  def test_journal_rejects_ambiguous_or_chained_early_results_on_recovery
    path = same_id_turns
    clean = File.binread(path)
    %i[duplicate chained].each do |damage|
      rows = clean.lines.map { |line| JSON.parse(line) }
      answer, = rows.pop(2)
      early = rows.last
      if damage == :duplicate
        rows << early.merge("id" => "extra", "parentId" => early["id"])
      else
        early["data"]["message"]["content"] = answer["message"]["content"]
      end
      write_session(path, *rows)
      warnings = StringIO.new
      with_store(path, warnings) do |store|
        result = store.resume[-2]
        assert result.is_error, damage.to_s
        assert_empty result.content.grep(TLRuby::LLM::Image)
      end
      assert_match(/not run again/, warnings.string)
    end
  end

  def test_journal_keeps_a_result_inline_after_rewind_or_an_early_save_failure
    path = same_id_turns
    # The same payload is already on a sibling branch of the same turn.
    with_store(path) do |store|
      same = store.messages[-2]
      store.move_to(store.branch[-3]["parentId"])
      store.record(same)
    end
    assert_equal "B" * 1500, records(path).last.dig("message", "content", 0, "data")

    path = File.join(@root, "full.jsonl")
    outcome = apart do
      Signal.trap("XFSZ", "IGNORE")
      warnings = StringIO.new
      with_store(path, warnings) do |store|
        call = TLRuby::LLM::ToolCall.new(id: "a", name: "read")
        store.record(TLRuby::LLM::AssistantMessage.new(model: "m", content: [call], stop_reason: "toolUse"))
        result = TLRuby::LLM::ToolResultMessage.new(tool_call_id: "a", tool_name: "read",
                                                   content: [TLRuby::LLM::Text.new("x" * 1500)])
        room = Process.getrlimit(:FSIZE).last
        Process.setrlimit(:FSIZE, RUBY_PLATFORM.include?("darwin") ? 40 : File.size(path) + 40, room)
        store.keep_result(result)
        Process.setrlimit(:FSIZE, room, room)
        store.record(result)
      end
      warnings.string
    end
    assert_match(/not saved early/, outcome)
    assert_equal "x" * 1500, records(path).last.dig("message", "content", 0, "text")
  end

  def test_journal_checks_the_saved_block_not_the_order_of_the_final_json_keys
    path = same_id_turns
    entries = records(path)
    ordered, small = entries.pop(2)
    original = entries.last.dig("data", "message", "content", 0)
    ordered["message"]["content"] = [original.to_a.reverse.to_h]
    write_session(path, *entries)
    with_store(path) do |store|
      [ordered, small].each { |entry| store.append(entry.slice("type", "message")) }
    end
    assert_equal 1, File.read(path).split(original["data"], -1).size - 1
    with_store(path) do |store|
      result = store.resume[-2]
      refute result.is_error
      assert_equal original["data"], result.content.first.data
      result.content.first.data.replace("changed in memory")
      assert_equal original["data"], store.branch[-3].dig("data", "message", "content", 0, "data")
    end
  end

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
