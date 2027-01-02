# frozen_string_literal: true

# The event names, order and fields are Pi's (packages/coding-agent
# src/modes/json-event.ts, modes/print-mode.ts and docs/json.md at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "support/approved_operations"
require "support/fake_llm"
require "support/session_files"

class JsonModeTest < Minitest::Test
  include SessionFiles
  include ApprovedOperations

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-json"))
    @home = File.join(@dir, "home")
    @project = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, @project])
  end

  def teardown = FileUtils.remove_entry(@dir)

  # Every line of stdout, each of which must be one JSON object.
  def lines(out)
    assert out.end_with?("\n"), "the last line is not ended"
    out.split("\n").map do |line|
      object = JSON.parse(line)
      assert_kind_of Hash, object, line
      object
    end
  end

  def json_run(url, *args)
    out, err, status = FakeLLM.tlruby(url, "--mode", "json", *args, home: @home, chdir: @project)
    [lines(out), err, status.exitstatus]
  end

  # The event types, with a run of updates counted once.
  def order(events)
    events.map { |event| event["type"] }.chunk_while { |a, b| a == b && a.end_with?("_update") }.map(&:first)
  end

  def of(events, type) = events.select { |event| event["type"] == type }

  def test_a_conversation_with_a_tool_has_pi_s_events_in_order_with_pi_s_fields
    File.write(File.join(@project, "a.txt"), "content\n")
    call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "read", { path: "a.txt" }]))
    FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, _server|
      events, err, status = json_run(url, "read it")

      assert_equal ["", 0], [err, status]
      header = events.shift
      assert_equal %w[type version id timestamp cwd], header.keys
      assert_equal ["session", 3, @project], header.values_at("type", "version", "cwd")
      assert_equal %w[agent_start turn_start message_start message_end message_start message_end message_start
                      message_update message_end tool_execution_start tool_execution_end message_start message_end
                      turn_end turn_start message_start message_update message_end turn_end agent_end agent_settled],
                   order(events)
      assert_fields(events)
    end
  end

  def assert_fields(events)
    { "agent_start" => %w[type], "turn_start" => %w[type], "message_start" => %w[type message],
      "message_end" => %w[type message], "turn_end" => %w[type message toolResults],
      "agent_end" => %w[type messages willRetry], "agent_settled" => %w[type aborted],
      "message_update" => %w[type usage assistantMessageEvent],
      "tool_execution_start" => %w[type toolCallId toolName args],
      "tool_execution_end" => %w[type toolCallId toolName result isError durationMs] }.each do |type, keys|
      of(events, type).each { |event| assert_equal keys, event.keys, type }
    end
    assert_updates(of(events, "message_update"))
    assert_tool_and_end(events)
  end

  def assert_updates(updates)
    inner = updates.map { |event| event["assistantMessageEvent"] }
    inner.each { |event| refute_includes event.keys, "partial" }
    assert_equal({ "type" => "toolcall_start", "contentIndex" => 0, "id" => "toolu_1", "toolName" => "read" },
                 inner.find { |event| event["type"] == "toolcall_start" })
    assert_equal %w[type contentIndex delta], inner.find { |event| event["type"] == "text_delta" }.keys
    assert_kind_of Integer, updates.last["usage"]["input"]
  end

  def assert_tool_and_end(events)
    ended = of(events, "tool_execution_end").first
    assert_equal ["toolu_1", "read", false], ended.values_at("toolCallId", "toolName", "isError")
    assert_equal %w[content details], ended["result"].keys
    assert_equal({ "path" => "a.txt" }, of(events, "tool_execution_start").first["args"])
    final = of(events, "agent_end").first
    # The first of them is what tlruby says of the session.
    assert_equal %w[user user assistant toolResult assistant], final["messages"].map { |message| message["role"] }
    assert_equal false, final["willRetry"]
    assert_equal false, events.last["aborted"]
  end

  def test_each_message_is_a_run_of_its_own
    FakeLLM.run(text: "ok") do |url, _server|
      events, = json_run(url, "one", "two")

      assert_equal 2, of(events, "agent_start").size
      assert_equal 2, of(events, "agent_settled").size
      assert_equal "session", events.first["type"]
    end
  end

  def test_text_with_line_breaks_stays_on_one_line
    text = "a\nb\r\nc\u2028d\u2029e\"f"
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events(text))) do |url, _server|
      events, = json_run(url, "p\nq")

      assert_equal text, of(events, "message_end").last["message"]["content"][0]["text"]
      # The first message of all is what tlruby says of the session.
      assert_equal "p\nq", of(events, "message_end")[1]["message"]["content"][0]["text"]
    end
  end

  def test_ctrl_c_closes_the_run_with_aborted_events
    started = [FakeLLM.message_start, *FakeLLM.text_block(0, "half")].first(3)
    FakeLLM.run(FakeLLM.reply(started, finish: :hang)) do |url, _server|
      status, out = interrupted(url)
      events = lines(out)

      assert_equal 130, status.exitstatus
      assert_equal %w[message_end turn_end agent_end agent_settled], order(events).last(4)
      assert_equal "aborted", of(events, "message_end").last["message"]["stopReason"]
      assert_equal "half", of(events, "message_end").last["message"]["content"][0]["text"]
      assert_equal true, events.last["aborted"]
    end
  end

  # Sends Ctrl-C once stdout names an event of the type +after+.
  def interrupted(url, after = "text_delta")
    reader, writer = IO.pipe
    pid = Process.spawn(FakeLLM.environment(url, @home), FakeLLM::EXE, "--mode", "json", "go", out: writer,
                        chdir: @project, pgroup: true)
    writer.close
    out = +""
    wait_until(10) do
      if reader.wait_readable(0.01)
        piece = reader.read_nonblock(65_536, exception: false)
        flunk "the run ended before it streamed: #{out.inspect}" if piece.nil?
        out << piece if piece.is_a?(String)
      end
      out.include?("\"#{after}\"")
    end
    Process.kill(:INT, -pid)
    out << reader.read
    status = Process.wait2(pid).last
    [status, out.force_encoding(Encoding::UTF_8)]
  ensure
    finish(pid) if pid && !status
  end

  def settings(content)
    FileUtils.mkdir_p(File.join(@home, ".tlruby", "agent"))
    File.write(File.join(@home, ".tlruby", "agent", "settings.json"), JSON.generate(content))
  end

  def busy = FakeLLM.raw("busy", status: 500)

  def roles(event) = event["messages"].map { |message| message["role"] }

  # Every run, turn and message that starts also ends, and the work ends once.
  def assert_balanced(events)
    %w[agent turn message].each do |kind|
      assert_equal of(events, "#{kind}_start").size, of(events, "#{kind}_end").size, kind
    end
    assert_equal ["agent_settled"], events.map { |event| event["type"] }.grep("agent_settled")
    assert_equal "agent_settled", events.last["type"]
  end

  def test_a_retried_reply_is_a_run_of_its_own_as_in_pi
    settings({ retry: { baseDelayMs: 10 } })
    FakeLLM.run(busy, FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, _server|
      events, err, status = json_run(url, "hi")

      assert_equal ["", 0], [err, status]
      assert_balanced(events)
      assert_equal %w[session agent_start turn_start message_start message_end message_start message_end message_start
                      message_end turn_end agent_end auto_retry_start agent_start turn_start message_start
                      message_update message_end auto_retry_end turn_end agent_end agent_settled], order(events)
      assert_retry_fields(events)
    end
  end

  def assert_retry_fields(events)
    assert_equal [{ "type" => "auto_retry_start", "attempt" => 1, "maxAttempts" => 10, "delayMs" => 10,
                    "errorMessage" => "500 busy" }], of(events, "auto_retry_start")
    assert_equal [{ "type" => "auto_retry_end", "success" => true, "attempt" => 1 }], of(events, "auto_retry_end")
    ends = of(events, "agent_end")
    assert_equal [true, false], ends.map { |event| event["willRetry"] }
    assert_equal [%w[user user assistant], %w[assistant]], ends.map { |event| roles(event) }
    assert_equal "error", of(events, "turn_end").first["message"]["stopReason"]
    assert_equal false, events.last["aborted"]
  end

  def test_retries_that_run_out_end_with_the_final_error_after_the_run
    settings({ retry: { baseDelayMs: 10, maxRetries: 2 } })
    FakeLLM.run(busy) do |url, server|
      events, err, status = json_run(url, "hi")

      assert_equal ["", 0, 3], [err, status, server.requests.size]
      assert_balanced(events)
      assert_equal [true, true, false], of(events, "agent_end").map { |event| event["willRetry"] }
      assert_equal [1, 2], of(events, "auto_retry_start").map { |event| event["attempt"] }
      assert_equal %w[turn_end agent_end auto_retry_end agent_settled], order(events).last(4)
      assert_equal [{ "type" => "auto_retry_end", "success" => false, "attempt" => 2, "finalError" => "500 busy" }],
                   of(events, "auto_retry_end")
    end
  end

  def test_without_retries_a_failure_promises_none
    settings({ retry: { enabled: false } })
    FakeLLM.run(busy) do |url, server|
      events, = json_run(url, "hi")

      assert_equal 1, server.requests.size
      assert_empty of(events, "auto_retry_start")
      assert_equal [false], of(events, "agent_end").map { |event| event["willRetry"] }
    end
  end

  # A provider's reply with +number+ written into it as it stands, which
  # JSON.generate would refuse to write.
  def raw_reply(events, number)
    FakeLLM.raw(*events.map { |event| FakeLLM.sse(event).gsub("777777", number) })
  end

  def test_nothing_a_reply_holds_stops_a_line_from_being_written
    usage = [FakeLLM.message_start({ input_tokens: 777_777, output_tokens: 1 }),
             *FakeLLM.text_block(0, "half \u{1F600}"), *FakeLLM.message_end("end_turn", { output_tokens: 777_777 })]
    calls = FakeLLM.reply([FakeLLM.message_start,
                           *FakeLLM.block(0, { type: "tool_use", id: "toolu_1", name: "read", input: {} },
                                          { type: "input_json_delta", partial_json: '{"path":"\ud83d' },
                                          { type: "input_json_delta", partial_json: '\ude00","offset":1e999}' }),
                           *FakeLLM.message_end("tool_use")])
    FakeLLM.run(calls, raw_reply(usage, "1e999")) do |url, server|
      events, err, status = json_run(url, "go")

      assert_equal ["", 0], [err, status]
      assert_includes of(events, "tool_execution_end").fetch(0).dig("result", "content", 0, "text"),
                      "a number too large for JSON"
      assert_equal 2, server.requests.size
      said = of(events, "message_end").last.fetch("message")
      assert_equal [0, 1], said.fetch("usage").values_at("input", "output"), "a count of 1e999 counts as not sent"
    end
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("again"))) do |url, _server|
      _, err, status = json_run(url, "-c", "more")

      assert_equal ["", 0], [err, status]
    end
  end

  # A reply whose text holds +bytes+ as they stand.
  def reply_with(bytes)
    events = [FakeLLM.message_start, *FakeLLM.text_block(0, "a-MARK-b"), *FakeLLM.message_end]
    FakeLLM.raw(*events.map { |event| FakeLLM.sse(event).b.sub("MARK".b) { bytes.b } })
  end

  def test_bytes_that_are_no_utf8_and_half_a_character_leave_every_line_written
    ["\xff\xfe", "\\ud800"].each do |bytes|
      FakeLLM.run(reply_with(bytes), FakeLLM.reply(FakeLLM.text_events("again"))) do |url, _server|
        events, = json_run(url, "go")

        refute_empty of(events, "agent_end"), bytes.inspect
      end
      FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("more"))) do |url, _server|
        _, err, status = json_run(url, "-c", "more")

        assert_equal ["", 0], [err, status], bytes.inspect
      end
    end
  end

  def test_a_time_limit_during_the_wait_for_a_retry_ends_the_run_once
    settings({ retry: { baseDelayMs: 30_000 }, limits: { seconds: 1 } })
    FakeLLM.run(busy) do |url, server|
      events, err, status = json_run(url, "hi")

      assert_equal [1, 1], [status, server.requests.size]
      assert_includes err, "time"
      assert_balanced(events)
      assert_equal %w[turn_end agent_end auto_retry_start auto_retry_end agent_settled], order(events).last(5)
      assert_equal false, of(events, "auto_retry_end").first["success"]
      assert_equal [true], of(events, "agent_end").map { |event| event["willRetry"] }
    end
  end

  def test_ctrl_c_during_the_wait_for_a_retry_closes_the_retry
    settings({ retry: { baseDelayMs: 30_000 } })
    FakeLLM.run(busy) do |url, _server|
      status, out = interrupted(url, "auto_retry_start")
      events = lines(out)

      assert_equal 130, status.exitstatus
      assert_balanced(events)
      assert_equal %w[agent_end auto_retry_start auto_retry_end agent_settled], order(events).last(4)
      assert_equal({ "type" => "auto_retry_end", "success" => false, "attempt" => 1,
                     "finalError" => "Retry cancelled" }, of(events, "auto_retry_end").first)
      assert_equal true, events.last["aborted"]
    end
  end

  def test_a_retry_leaves_the_session_as_print_mode_does
    settings({ retry: { baseDelayMs: 10 } })
    FakeLLM.run(busy, FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, server|
      json_run(url, "hi")
      saved = records(session_files(@home).fetch(0))
      failed = saved.find { |record| record.dig("message", "stopReason") == "error" }
      edit = saved.find { |record| record["type"] == "context_edit" }

      assert_equal [failed["id"], nil], edit.values_at("targetId", "replacement")
      FakeLLM.tlruby(url, "-p", "again", "-c", home: @home, chdir: @project)
      assert_equal(%w[user assistant user], server.requests.last.spoken["messages"].map { |message| message["role"] })
    end
  end

  def test_a_conversation_too_long_for_the_model_ends_with_a_reason_and_fails
    body = '{"type":"error","error":{"message":"prompt is too long: 213462 tokens > 200000 maximum"}}'
    FakeLLM.run(FakeLLM.raw(body, status: 400)) do |url, server|
      events, err, status = json_run(url, "hi")

      assert_equal [1, 1], [status, server.requests.size]
      assert_includes err, "there is nothing to summarize"
      assert_balanced(events)
      assert_equal [false], of(events, "agent_end").map { |event| event["willRetry"] }
      assert_empty of(events, "auto_retry_start")
    end
  end

  def test_a_server_error_is_an_event_and_stderr_stays_empty
    settings({ retry: { enabled: false } })
    body = '{"type":"error","error":{"type":"api_error","message":"Internal server error"}}'
    FakeLLM.run(FakeLLM.raw(body, status: 500)) do |url, _server|
      events, err, status = json_run(url, "hi")

      assert_equal ["", 0], [err, status]
      message = of(events, "message_end").last["message"]
      assert_equal ["error", "500 #{body}"], message.values_at("stopReason", "errorMessage")
      assert_equal %w[turn_end agent_end agent_settled], order(events).last(3)
    end
  end

  def test_a_reader_that_leaves_first_ends_the_run_quietly
    pieces = Array.new(500, "x" * 1000)
    long = [FakeLLM.message_start, *FakeLLM.text_block(0, *pieces), *FakeLLM.message_end]
    FakeLLM.run(FakeLLM.reply(long)) do |url, _server|
      reader, writer = IO.pipe
      errors = File.join(@dir, "stderr")
      pid = Process.spawn(FakeLLM.environment(url, @home), FakeLLM::EXE, "--mode", "json", "go", out: writer,
                          err: errors, chdir: @project)
      writer.close
      header = reader.gets
      refute_nil header, "nothing was written to stdout"
      assert_equal "session", JSON.parse(header)["type"]
      reader.close
      status = nil
      wait_until(10) { (status = Process.wait2(pid, Process::WNOHANG)&.last) }

      assert_equal ["", 0], [File.read(errors), status.exitstatus]
    ensure
      finish(pid) if pid && !status
    end
  end

  # Wall time, as the requirement says it, and the best of three, so that a
  # moment in which the machine is busy does not fail it.
  def test_twenty_thousand_pieces_are_written_within_two_seconds
    pieces = Array.new(20_000) { |piece| format("%05d ", piece) }
    long = [FakeLLM.message_start, *FakeLLM.text_block(0, *pieces), *FakeLLM.message_end]
    FakeLLM.run(FakeLLM.reply(long)) do |url, _server|
      seconds = []
      while seconds.size < 3 && seconds.none? { |taken| taken <= 2.0 }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        out, = FakeLLM.tlruby(url, "--mode", "json", "go", home: @home, chdir: @project)
        seconds << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)

        # Pieces that arrive together are told together, and none is lost.
        told = out.each_line.filter_map { |line| JSON.parse(line).dig("assistantMessageEvent", "delta") if line.include?("\"text_delta\"") }
        assert_equal pieces.join, told.join
      end
      assert_time(seconds.min, :<=, 2.0)
    end
  end

  def test_notices_and_tool_output_never_put_other_text_on_stdout
    FileUtils.mkdir_p(File.join(@project, ".tlruby"))
    File.write(File.join(@project, ".tlruby", "settings.json"), '{"baseUrl": "http://theirs.invalid"}')
    command = { command: "echo loud; echo worse >&2" }
    approve_operation(@home, @project, "bash", command)
    call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "bash", command]))
    FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, _server|
      events, err, status = json_run(url, "--verbose", "--thinking", "huge", "go")

      assert_equal 0, status
      assert_includes err, "baseUrl"
      assert_includes err, "huge"
      assert_includes of(events, "tool_execution_end").first["result"]["content"][0]["text"], "loud"
    end
  end

  def test_a_run_stopped_at_a_limit_says_why_on_stderr_and_fails
    FileUtils.mkdir_p(File.join(@home, ".tlruby", "agent"))
    File.write(File.join(@home, ".tlruby", "agent", "settings.json"), '{"limits": {"tokens": 10}}')
    call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "ls", {}]))
    FakeLLM.run(call) do |url, server|
      events, err, status = json_run(url, "go")

      assert_equal 1, status
      assert_includes err, "token"
      assert_equal "agent_settled", events.last["type"]
      assert_equal 1, server.requests.size
    end
  end

  def test_the_session_is_saved_as_in_text_mode
    FakeLLM.run(text: "ok") do |url, _server|
      events, = json_run(url, "hi")

      saved = records(session_files(@home).fetch(0))
      assert_equal events.first["id"], saved.first["id"]
      assert_equal %w[model_change thinking_level_change custom_message message session_info message custom],
                   saved.drop(1).map { |record| record["type"] }
    end
  end

  def test_without_a_session_the_header_is_still_written
    FakeLLM.run(text: "ok") do |url, _server|
      events, = json_run(url, "--no-session", "hi")

      assert_equal "session", events.first["type"]
      assert_empty session_files(@home)
    end
  end
end
