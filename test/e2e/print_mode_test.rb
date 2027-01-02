# frozen_string_literal: true

require "test_helper"
require "support/approved_operations"
require "support/fake_llm"
require "support/session_files"
require "support/images"

class PrintModeTest < Minitest::Test
  include SessionFiles
  include ApprovedOperations

  SHORT_RETRIES = File.expand_path("../support/tlruby_with_short_retries", __dir__)

  # What stderr says of the three retries of a request that failed with +text+.
  def retry_lines(text)
    ["0.01", "0.02", "0.04"].map.with_index(1) { |seconds, attempt| "retry #{attempt} of 3 in #{seconds}s: #{text}\n" }
                            .join
  end

  def prints(url, *args, **options)
    out, err, status = FakeLLM.tlruby(url, *args, **options)
    assert_equal ["", 0], [FakeLLM.but_unlisted(err), status.exitstatus]
    out
  end

  def prompt_of(request) = request.json.fetch("messages").last.fetch("content")[0].fetch("text")

  def test_every_text_block_of_the_last_answer_is_printed_and_thinking_is_not
    events = [FakeLLM.message_start,
              *FakeLLM.block(0, { type: "thinking", thinking: "", signature: "" },
                             { type: "thinking_delta", thinking: "속생각" }),
              *FakeLLM.text_block(1, "첫째 ", "줄"), *FakeLLM.text_block(2, "둘째"), *FakeLLM.message_end]
    FakeLLM.run(FakeLLM.reply(events)) do |url, server|
      assert_equal "첫째 줄\n둘째\n", prints(url, "-p", "말해")
      assert_equal "claude-opus-5-5", server.requests.first.json["model"]
    end
  end

  def test_the_model_option_is_sent
    FakeLLM.run(text: "ok") do |url, server|
      prints(url, "--model", "claude-haiku-4-5", "--print", "hi")

      assert_equal "claude-haiku-4-5", server.requests.first.json["model"]
    end
  end

  def test_piped_text_is_trimmed_and_put_before_the_message
    FakeLLM.run(text: "ok") do |url, server|
      prints(url, "-p", "요약해", stdin: "  문서 내용:\n\n")
      prints(url, "-p", stdin: "질문만 있습니다\n", env: { "LANG" => "C", "LC_ALL" => "C" })

      assert_equal ["문서 내용:요약해", "질문만 있습니다"], server.requests.map { |request| prompt_of(request) }
    end
  end

  def test_an_empty_prompt_sends_nothing_and_succeeds
    FakeLLM.run(text: "unused") do |url, server|
      assert_equal "", prints(url, "-p", "")
      assert_equal "", prints(url, "-p", stdin: " \n ")
      assert_equal "", prints(url, "-p")
      assert_empty server.requests
    end
  end

  def test_several_messages_are_asked_in_turn_and_only_the_last_answer_is_printed
    first = FakeLLM.reply(FakeLLM.text_events("하나"))
    second = FakeLLM.reply(FakeLLM.text_events("둘"))
    FakeLLM.run(first, second) do |url, server|
      assert_equal "둘\n", prints(url, "-p", "첫 질문", "다음 질문")
      roles = server.requests.last.spoken["messages"].map { |message| message["role"] }

      assert_equal %w[user assistant user], roles
      assert_equal 1, server.connections
    end
  end

  def assert_failure(url, *args, stderr:, stdout: "", **options)
    out, err, status = FakeLLM.tlruby(url, *args, **options)

    assert_equal stdout, out
    assert_equal stderr, err
    assert_equal 1, status.exitstatus
  end

  def test_a_server_error_goes_to_stderr_with_a_failing_status
    body = '{"type":"error","error":{"type":"api_error","message":"Internal server error"}}'
    FakeLLM.run(FakeLLM.raw(body, status: 500)) do |url, server|
      assert_failure url, "-p", "hi", command: SHORT_RETRIES, stderr: "#{retry_lines("500 #{body}")}500 #{body}\n"
      assert_equal 4, server.requests.size
    end
  end

  def test_without_retry_settings_a_busy_server_is_asked_ten_more_times
    requests, err = asked_of_a_busy_server(user: { baseDelayMs: 1 })
    delays = %w[0.001 0.002 0.004 0.008 0.016 0.032 0.064 0.128 0.256 0.512]
    told = delays.map.with_index(1) { |seconds, attempt| "retry #{attempt} of 10 in #{seconds}s: 500 busy\n" }

    assert_equal [11, "#{told.join}500 busy\n"], [requests, err]
  end

  def test_the_cause_of_an_error_is_on_stderr
    overloaded = { type: "error", error: { type: "overloaded_error", message: "Overloaded" } }
    FakeLLM.run(FakeLLM.reply([FakeLLM.message_start, *FakeLLM.text_block(0, "half"), overloaded])) do |url|
      said = JSON.generate(overloaded)
      assert_failure url, "-p", "hi", command: SHORT_RETRIES, stderr: "#{retry_lines(said)}#{said}\n"
    end
    refused = "Failed to open TCP connection to 127.0.0.1:1 " \
              "(Connection refused - connect(2) for \"127.0.0.1\" port 1)"
    assert_failure "http://127.0.0.1:1", "-p", "hi", command: SHORT_RETRIES,
                                                     stderr: "#{retry_lines(refused)}#{refused}\n"
  end

  def test_a_busy_server_is_waited_out_and_only_the_whole_answer_is_printed_and_kept_for_the_model
    busy = FakeLLM.raw("slow down", status: 429)
    half = FakeLLM.reply([FakeLLM.message_start, *FakeLLM.text_block(0, "half").take(2)], finish: :truncate)
    whole = FakeLLM.reply(FakeLLM.text_events("whole"))
    in_a_project do |home, project|
      FakeLLM.run(busy, half, whole, whole) do |url, server|
        out, err, status = FakeLLM.tlruby(url, "-p", "hi", command: SHORT_RETRIES, home: home, chdir: project)
        assert_equal ["whole\n", 0], [out, status.exitstatus]
        assert_equal "retry 1 of 3 in 0.01s: 429 slow down\nretry 2 of 3 in 0.02s: end of file reached\n", err

        saved, = session_files(home)
        assert_the_failed_replies_are_kept_and_omitted(records(saved))
        prints(url, "-p", "again", "--session", saved, home: home, chdir: project)
        sent = server.requests.last.spoken.fetch("messages")
        assert_equal %w[user assistant user], sent.map { |message| message["role"] }
        refute_includes server.requests.last.body, "half"
      end
    end
  end

  # As in Pi, the session keeps what failed and a context edit takes it out of
  # what the model is sent.
  def assert_the_failed_replies_are_kept_and_omitted(written)
    replies = written.select { |record| record.dig("message", "role") == "assistant" }
    edits = written.select { |record| record["type"] == "context_edit" }

    assert_equal %w[error error stop], replies.map { |record| record.dig("message", "stopReason") }
    assert_equal "half", replies[1].dig("message", "content", 0, "text")
    assert_equal replies.take(2).map { |record| [record["id"], nil] },
                 edits.map { |record| record.values_at("targetId", "replacement") }
  end

  def test_a_bad_request_is_reported_at_once
    FakeLLM.run(FakeLLM.raw("malformed", status: 400)) do |url, server|
      assert_failure url, "-p", "hi", command: SHORT_RETRIES, stderr: "400 malformed\n"
      assert_equal 1, server.requests.size
    end
  end

  def test_the_retry_line_is_short_however_long_the_error_is
    FakeLLM.run(FakeLLM.raw("x" * 3000, status: 503), FakeLLM.reply(FakeLLM.text_events("ok"))) do |url|
      _, err, = FakeLLM.tlruby(url, "-p", "hi", command: SHORT_RETRIES)
      assert_equal "retry 1 of 3 in 0.01s: 503 #{"x" * 196}\n", err
    end
  end

  def test_a_missing_api_key_is_reported_without_a_request
    FakeLLM.run(text: "unused") do |url, server|
      assert_failure url, "-p", "hi", env: { "ANTHROPIC_API_KEY" => nil },
                                      stderr: "No API key for provider: anthropic. Set ANTHROPIC_API_KEY, add it " \
                                              "to ~/.tlruby/agent/auth.json, or pass --api-key with --model.\n"
      assert_empty server.requests
    end
  end

  def test_a_cut_off_answer_is_printed_and_reported
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("half", stop_reason: "max_tokens"))) do |url|
      assert_failure url, "-p", "hi", stdout: "half\n",
                                      stderr: "Response was truncated: the model reached its output token limit.\n"
    end
  end

  def results_of(request) = request.json["messages"].last.fetch("content")

  def test_a_read_call_is_run_and_its_result_is_sent_back
    Dir.mktmpdir do |dir|
      path = File.join(dir, "메모.txt")
      File.write(path, "첫 줄\n둘째 줄\n")
      call = FakeLLM.reply(FakeLLM.tool_events(["t1", "read", { path: path }]))
      FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("두 줄입니다"))) do |url, server|
        assert_equal "두 줄입니다\n", prints(url, "-p", "몇 줄이야?")
        answer = results_of(server.requests.last).first

        assert_equal ["tool_result", "t1", "첫 줄\n둘째 줄\n", false],
                     answer.values_at("type", "tool_use_id", "content", "is_error")
        assert_equal 1, server.connections
      end
    end
  end

  def test_the_model_is_offered_pis_default_tools_with_the_same_list_on_every_turn
    call = FakeLLM.reply(FakeLLM.tool_events(["t1", "read", { path: "/nonexistent/file" }]))
    FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("없네요"))) do |url, server|
      prints(url, "-p", "hi")
      lists = server.requests.map { |request| JSON.generate(request.json.fetch("tools")) }

      # Pi's four and tlruby's own, by name.
      assert_equal %w[ask bash edit goal ptc read subagent timer todo write], server.requests.first.json["tools"].map { |tool| tool["name"] }
      assert_equal 1, lists.uniq.size
      server.requests.each { |request| assert_includes request.body.b, lists.first.b }
      assert_equal ["ENOENT: No such file or directory, access '/nonexistent/file'", true],
                   results_of(server.requests.last).first.values_at("content", "is_error")
    end
  end

  def test_a_call_of_an_unknown_tool_is_answered_with_an_error_and_the_run_goes_on
    call = FakeLLM.reply(FakeLLM.tool_events(["t", "nope", {}]))
    FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
      assert_equal "done\n", prints(url, "-p", "hi")
      assert_equal 2, server.requests.size
      assert_equal ["Tool nope not found", true], results_of(server.requests.last).first.values_at("content", "is_error")
    end
  end

  SEARCH_TOOLS_EXE = File.expand_path("../support/tlruby_with_search_tools", __dir__)

  # Runs one prompt in which the model makes +calls+, and returns what the model
  # was sent back for each.
  def results_of_calls(*calls, **options)
    FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(*calls)), FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
      assert_equal "done\n", prints(url, "-p", "go", **options)
      results_of(server.requests.fetch(1)).map { |result| result.values_at("content", "is_error") }
    end
  end

  def test_a_bash_call_runs_and_its_output_and_exit_code_go_back
    in_a_project do |home, project|
      calls = [["t1", "bash", { command: "cd #{project} && echo hi > out.txt && cat out.txt" }],
               ["t2", "bash", { command: "echo oops >&2; exit 3", timeout: 5 }]]
      calls.each { |_id, name, arguments| approve_operation(home, project, name, arguments) }
      results = results_of_calls(*calls, home: home, chdir: project)

      assert_equal [["hi\n", false], ["oops\n\n\nCommand exited with code 3", true]], results
      assert_equal "hi\n", File.read(File.join(project, "out.txt"))
    end
  end

  def test_an_edit_call_changes_the_file_even_when_its_edits_are_a_string
    in_a_project do |home, project|
      first = File.join(project, "a.rb")
      second = File.join(project, "b.rb")
      File.write(first, "one\ntwo\n")
      File.write(second, "one\ntwo\n")
      edits = JSON.generate([{ oldText: "two", newText: "2" }])
      calls = [["t1", "edit", { path: first, edits: edits }],
               ["t2", "edit", { path: second, oldText: "one", newText: "1" }]]
      calls.each { |_id, name, arguments| approve_operation(home, project, name, arguments) }
      results = results_of_calls(*calls, home: home, chdir: project)

      assert_equal [["Successfully replaced 1 block(s) in #{first}.", false],
                    ["Successfully replaced 1 block(s) in #{second}.", false]], results
      assert_equal "one\n2\n", File.read(first)
      assert_equal "1\ntwo\n", File.read(second)
    end
  end

  def test_a_write_call_creates_the_file_and_its_folders
    in_a_project do |home, project|
      path = File.join(project, "new/deep/a.txt")
      results = results_of_calls(["t1", "write", { path: path, content: "made\n" }], home: home, chdir: project)

      assert_equal [["Successfully wrote to #{path}", false]], results
      assert_equal "made\n", File.read(path)
    end
  end

  def test_grep_find_and_ls_run_when_they_are_chosen
    Dir.mktmpdir("tlruby-e2e") do |dir|
      File.write(File.join(dir, "a.txt"), "needle\n")
      results = results_of_calls(["t1", "grep", { pattern: "needle", path: dir }],
                                 ["t2", "find", { pattern: "*.txt", path: dir }],
                                 ["t3", "ls", { path: dir }], command: SEARCH_TOOLS_EXE)

      assert_equal [["a.txt:1: needle", false], ["a.txt", false], ["a.txt", false]], results
    end
  end

  def test_a_tool_that_was_not_offered_is_not_run
    assert_equal [["Tool ls not found", true]], results_of_calls(["t1", "ls", {}])
  end

  SLOW_START = File.expand_path("../support/slow_start", __dir__)

  # A command runs as soon as it is started, which is before tlruby has its
  # handle on it: a Ctrl+C just then must end it too.
  def test_ctrl_c_while_a_command_is_being_started_ends_it_too
    in_a_project do |home, project|
      pids = File.join(project, "pids")
      command = "echo $$ >> #{pids}; sleep 30 & echo $! >> #{pids}; wait"
      approve_operation(home, project, "bash", { command: command })
      FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: command }]))) do |url, _server|
        env = { "RUBYOPT" => "#{ENV.fetch("RUBYOPT", "")} -r#{SLOW_START}" }
        status, output = interrupt_once(url, home, project, env: env) do
          File.exist?(pids) && File.read(pids).count("\n") == 2
        end

        assert_equal [130, ""], [status.exitstatus, output]
      end
      started = File.readlines(pids).map(&:to_i)
      wait_until(2) { started.none? { |pid| there?(pid) } }
    ensure
      File.readlines(pids).map(&:to_i).each { |pid| Process.kill(:KILL, pid) if there?(pid) } if File.exist?(pids)
    end
  end

  # Without /proc: a process that was ended is gone once its new parent reaps it.
  def there?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # A cancelled command is ended in the background, with a moment for it to end
  # by itself: leaving must not leave one that ignores that.
  def test_ctrl_c_ends_a_command_that_ignores_term
    in_a_project do |home, project|
      pids = File.join(project, "pids")
      command = "trap '' TERM; echo $$ >> #{pids}; sleep 30 & echo $! >> #{pids}; wait"
      approve_operation(home, project, "bash", { command: command })
      FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: command }]))) do |url, _server|
        status, = interrupt_once(url, home, project) { File.exist?(pids) && File.read(pids).count("\n") == 2 }

        assert_equal 130, status.exitstatus
      end
      started = File.readlines(pids).map(&:to_i)
      wait_until(2) { started.none? { |pid| there?(pid) } }
    ensure
      File.readlines(pids).map(&:to_i).each { |pid| Process.kill(:KILL, pid) if there?(pid) } if File.exist?(pids)
    end
  end

  def test_ctrl_c_during_a_command_ends_its_whole_process_group
    in_a_project do |home, project|
      pids = File.join(project, "pids")
      command = "echo $$ >> #{pids}; sleep 30 & echo $! >> #{pids}; wait"
      approve_operation(home, project, "bash", { command: command })
      FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: command }]))) do |url, _server|
        status, output = interrupt_once(url, home, project) do
          File.exist?(pids) && File.read(pids).count("\n") == 2
        end

        assert_equal [130, ""], [status.exitstatus, output]
      end
      started = File.readlines(pids).map(&:to_i)
      wait_until(2) { started.none? { |pid| running?(pid) } }
    ensure
      File.readlines(pids).map(&:to_i).each { |pid| Process.kill(:KILL, pid) if running?(pid) } if File.exist?(pids)
    end
  end

  def running?(pid)
    stat = File.read("/proc/#{pid}/stat")
    stat[stat.rindex(")") + 2] != "Z"
  rescue Errno::ENOENT, Errno::ESRCH
    false
  end

  # Starts a prompt, sends SIGINT once the block is true, and returns the status
  # with everything printed.
  def interrupt_once(url, home, project, env: {}, &ready)
    reader, writer = IO.pipe
    pid = Process.spawn(FakeLLM.environment(url, home, env), FakeLLM::EXE, "-p", "go", chdir: project,
                                                                                       out: writer, err: writer,
                                                                                       pgroup: true)
    writer.close
    wait_until(10, &ready)
    Process.kill(:INT, -pid)
    status = nil
    wait_until(5) { (status = Process.wait2(pid, Process::WNOHANG)&.last) }
    [status, reader.read]
  ensure
    unless status
      Process.kill(:KILL, pid)
      Process.wait(pid)
    end
  end

  def test_options_print_mode_does_not_have_are_refused
    FakeLLM.run(text: "unused") do |url, server|
      assert_failure url, "--nope", "-p", "hi", stderr: "Error: Unknown option: --nope\n"
      assert_failure url, "-p", "hi", "--model", stderr: "Error: --model requires a value\n"
      assert_empty server.requests
    end
  end

  def test_output_to_a_pipe_has_no_control_characters
    text = "\e[31m빨강\e[0m\a\r\b끝\t탭\n\e]0;title\a둘째\u0000\u009B\u007F"
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events(text))) do |url|
      assert_equal "빨강끝\t탭\n둘째\n", prints(url, "-p", "hi")
    end
    FakeLLM.run(FakeLLM.raw("\e[2Jboom", status: 400)) do |url|
      assert_failure url, "-p", "hi", stderr: "400 boom\n"
    end
  end

  def test_a_reader_that_closes_the_pipe_gets_no_backtrace
    FakeLLM.run(text: "answer") do |url|
      Dir.mktmpdir do |home|
        reader, writer = IO.pipe
        reader.close
        err_reader, err_writer = IO.pipe
        pid = Process.spawn(FakeLLM.environment(url, home), FakeLLM::EXE, "-p", "hi", out: writer, err: err_writer)
        [writer, err_writer].each(&:close)
        err = err_reader.read
        _, status = Process.wait2(pid)

        assert_equal 1, status.exitstatus
        assert_match(/\ABroken pipe[^\n]*\n\z/, err)
      end
    end
  end

  def test_ctrl_c_ends_the_command_promptly_with_a_failing_status
    hang = FakeLLM.reply([FakeLLM.message_start], finish: :hang)
    FakeLLM.run(hang) do |url, server|
      Dir.mktmpdir do |home|
        out_reader, out_writer = IO.pipe
        err_reader, err_writer = IO.pipe
        pid = Process.spawn(FakeLLM.environment(url, home), FakeLLM::EXE, "-p", "hi",
                            out: out_writer, err: err_writer, pgroup: true)
        [out_writer, err_writer].each(&:close)
        status = interrupt(pid, server)

        assert_equal 130, status.exitstatus
        assert_equal ["", ""], [out_reader.read, err_reader.read]
      end
    end
  end

  # Sends SIGINT once the request is in flight and waits at most two seconds.
  def interrupt(pid, server)
    wait_until(10) { server.requests.any? }
    sleep patient(0.1)
    Process.kill(:INT, -pid)
    status = nil
    wait_until(2) { (status = Process.wait2(pid, Process::WNOHANG)&.last) }
    status
  ensure
    unless status
      Process.kill(:KILL, pid)
      Process.wait(pid)
    end
  end

  def wait_until(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + patient(seconds)
    until yield
      flunk "nothing happened within #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  # A HOME holding what the original Pi would keep.
  def with_pi_home
    Dir.mktmpdir("tlruby-pi-home") do |home|
      agent = File.join(home, ".pi/agent")
      FileUtils.mkdir_p(File.join(agent, "sessions"))
      File.write(File.join(agent, "auth.json"), '{"anthropic":{"type":"api_key","key":"pi-secret"}}')
      File.write(File.join(agent, "settings.json"), "{\n  \"defaultModel\": \"claude-haiku-4-5\"\n}\n")
      File.binwrite(File.join(agent, "sessions/old.jsonl"), "{\"type\":\"session\",\"version\":3}\n")
      yield home, agent
    end
  end

  def snapshot(directory)
    Dir.glob(File.join("**", "*"), File::FNM_DOTMATCH, base: directory).sort.to_h do |path|
      full = File.join(directory, path)
      [path, [File.lstat(full).mtime, File.file?(full) ? File.binread(full) : nil]]
    end
  end

  def assert_pi_untouched(home, url, server, **options)
    before = snapshot(File.join(home, ".pi"))

    assert_equal "ok\n", prints(url, "-p", "hi", home: home, **options)
    assert_equal before, snapshot(File.join(home, ".pi"))
    assert_equal [".pi"], Dir.children(home) - [".tlruby"]
    assert_equal "test-key", server.requests.last.headers["x-api-key"]
    assert_equal "claude-opus-5-5", server.requests.last.json["model"]
  end

  def test_run_through_a_link_named_pi_it_leaves_pi_s_data_alone
    with_pi_home do |home, _|
      Dir.mktmpdir do |bin|
        link = File.join(bin, "pi")
        File.symlink(FakeLLM::EXE, link)
        FakeLLM.run(text: "ok") { |url, server| assert_pi_untouched(home, url, server, command: link) }
      end
    end
  end

  def test_with_pi_coding_agent_dir_set_pi_s_data_is_left_alone
    with_pi_home do |home, agent|
      FakeLLM.run(text: "ok") do |url, server|
        assert_pi_untouched(home, url, server, env: { "PI_CODING_AGENT_DIR" => agent })
      end
    end
  end

  def in_a_project
    Dir.mktmpdir("tlruby-sessions") do |root|
      home = File.join(root, "home")
      project = File.join(root, "my:project")
      Dir.mkdir(home)
      Dir.mkdir(project)
      yield home, project, root
    end
  end

  def sent_texts(request)
    request.spoken.fetch("messages").map { |message| message.fetch("content")[0]["text"] }
  end

  def test_print_mode_saves_a_session_where_pi_s_layout_puts_it
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, _server|
        prints(url, "-p", "hi", home: home, chdir: project)
      end

      folder = session_folder(home, project)
      assert_equal [folder], Dir.glob(File.join(home, ".tlruby", "agent", "sessions", "*"))
      name, = Dir.children(folder)
      head, *rest = records(File.join(folder, name))
      assert_equal "#{head["timestamp"].tr(":.", "-")}_#{head["id"]}.jsonl", name
      assert_equal File.realpath(project), head["cwd"]
      assert_equal %w[model_change thinking_level_change custom_message message session_info message custom],
                   rest.map { |record| record["type"] }
      assert_equal "tlruby.verdict", rest.last["customType"]
      refute_path_exists File.join(home, ".pi")
    end
  end

  def test_session_files_can_only_be_read_by_their_owner_under_a_wide_umask
    [0o022, 0o000].each do |mask|
      in_a_project do |home, project|
        look = "find #{home}/.tlruby -printf '%y %m\\n' > modes"
      approve_operation(home, project, "bash", { command: look })
        call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "bash", { command: look }]))
        FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, _server|
          out, err, = tlruby(url, home, "-p", "hi", chdir: project, umask: mask)
          assert_equal ["ok\n", ""], [out, err]
        end

        while_running = File.readlines(File.join(project, "modes"), chomp: true).uniq.sort
        assert_equal ["d 700", "f 600"], while_running
        after = Dir.glob(File.join("**", "*"), File::FNM_DOTMATCH, base: File.join(home, ".tlruby")).map do |entry|
          File.stat(File.join(home, ".tlruby", entry))
        end
        assert_equal [0o600, 0o700], after.map { |stat| stat.mode & 0o777 }.uniq.sort
      end
    end
  end

  def test_session_takes_a_path_and_goes_on_with_that_conversation
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "one", "--session", "talk.jsonl", home: home, chdir: project)
        prints(url, "-p", "two", "--session", File.join(project, "talk.jsonl"), home: home, chdir: project)

        assert_equal %w[one ok two], sent_texts(server.requests.last)
      end
      assert_equal 1, records(File.join(project, "talk.jsonl")).count { |record| record["type"] == "session" }
      assert_empty session_files(home)
      assert_equal ["talk.jsonl"], Dir.children(project)
    end
  end

  def test_session_takes_an_id_or_the_start_of_one
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "one", home: home, chdir: project)
        path, = session_files(home)
        id = records(path).first["id"]
        prints(url, "-p", "two", "--session", id, home: home, chdir: project)
        prints(url, "-p", "three", "--session", id[0, 30], home: home, chdir: project)

        assert_equal %w[one ok two ok three], sent_texts(server.requests.last)
        assert_equal [path], session_files(home)
      end
    end
  end

  def test_an_empty_session_argument_starts_a_new_session_as_in_pi
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "one", home: home, chdir: project)
        prints(url, "-p", "two", "--session", "", home: home, chdir: project)

        assert_equal %w[two], sent_texts(server.requests.last)
        assert_equal 2, session_files(home).size
      end
    end
  end

  def test_an_unknown_session_id_is_an_error_and_nothing_is_sent
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        assert_failure(url, "-p", "hi", "--session", "nope", home: home, chdir: project,
                                                             stderr: "No session found matching 'nope'\n")
        assert_empty server.requests
      end
    end
  end

  def test_a_session_of_another_project_is_not_opened_by_its_id
    in_a_project do |home, project, root|
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "one", home: home, chdir: project)
        path, = session_files(home)
        id = records(path).first["id"]

        assert_failure(url, "-p", "two", "--session", id, home: home, chdir: root,
                                                          stderr: "Session found in different project: " \
                                                                  "#{File.realpath(project)}\n" \
                                                                  "Open it with --session #{path}\n")
        assert_equal 1, server.requests.size
      end
    end
  end

  def test_a_session_opened_from_elsewhere_runs_in_its_own_directory
    in_a_project do |home, project, root|
      call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "write", { path: "here.txt", content: "x" }]))
      FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("ok")), call, FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, _|
        prints(url, "-p", "one", "--session", "talk.jsonl", home: home, chdir: project)
        prints(url, "-p", "two", "--session", File.join(project, "talk.jsonl"), home: home, chdir: root)

        assert_path_exists File.join(project, "here.txt")
      end
    end
  end

  def test_a_session_whose_directory_is_gone_is_an_error
    in_a_project do |home, project, root|
      path = File.join(root, "talk.jsonl")
      write_session(path, header("/no/such/dir"), said("a1", nil, "user", "one"))
      FakeLLM.run(text: "ok") do |url, server|
        assert_failure(url, "-p", "two", "--session", path, home: home, chdir: project,
                                                            stderr: "Stored session working directory does not " \
                                                                    "exist: /no/such/dir\nSession file: #{path}\n" \
                                                                    "Current working directory: " \
                                                                    "#{File.realpath(project)}\n")
        assert_empty server.requests
      end
    end
  end

  def test_no_session_writes_nothing
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, _server|
        prints(url, "-p", "hi", "--no-session", home: home, chdir: project)
        prints(url, "-p", "hi", "--session", "talk.jsonl", "--no-session", home: home, chdir: project)
      end

      # The record that the first-run notice was shown is not a session.
      made = Dir.glob(File.join("**", "*"), File::FNM_DOTMATCH, base: home).reject { |path| File.basename(path) == "." }
      assert_empty(made.reject { |path| FakeLLM::NOTICE_MARKER.start_with?(path) })
      assert_empty Dir.children(project)
    end
  end

  def test_a_resumed_session_keeps_its_model_unless_another_is_named
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "--model", "claude-haiku-4-5", "-p", "one", "--session", "s.jsonl", home: home, chdir: project)
        prints(url, "-p", "two", "--session", "s.jsonl", home: home, chdir: project)
        out, err, status = tlruby(url, home, "--model", "claude-sonnet-5-6", "-p", "3", "--session", "s.jsonl",
                                  chdir: project)
        assert_equal ["ok\n", "Prompt cache: the model changed from claude-haiku-4-5 to claude-sonnet-5-6, so this " \
                              "request cannot reuse the cache.\n", 0], [out, err, status.exitstatus]

        assert_equal %w[claude-haiku-4-5 claude-haiku-4-5 claude-sonnet-5-6],
                     server.requests.map { |request| request.json["model"] }
      end
    end
  end

  def test_a_second_process_on_a_session_in_use_says_so_and_changes_no_file
    in_a_project do |home, project|
      hang = FakeLLM.raw(FakeLLM.sse(FakeLLM.message_start), finish: :hang)
      FakeLLM.run(hang) do |url, server|
        pid = Process.spawn(environment(url, home), FakeLLM::EXE, "-p", "one", "--session", "talk.jsonl",
                            chdir: project, out: File::NULL, err: File::NULL)
        wait_until(20) { server.requests.size == 1 }
        before = [snapshot(home), snapshot(project)]

        out, err, status = tlruby(url, home, "-p", "two", "--session", "talk.jsonl", chdir: project)

        path = File.join(File.realpath(project), "talk.jsonl")
        assert_equal ["", "the session is in use by another tlruby process (PID #{pid}): #{path}\n", 1],
                     [out, err, status.exitstatus]
        assert_equal before, [snapshot(home), snapshot(project)]
        assert_equal 1, server.requests.size
      ensure
        finish(pid) if pid
      end
    end
  end

  def test_processes_started_by_bash_do_not_hold_the_session
    in_a_project do |home, project|
      command = "sleep 30 > /dev/null 2>&1 & echo $! > sleeper; ls -l /proc/$!/fd"
      approve_operation(home, project, "bash", { command: command })
      call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "bash", { command: command }]))
      FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, server|
        prints(url, "-p", "one", "--session", "talk.jsonl", home: home, chdir: project)
        listed = tool_results(server.requests.last).first["content"]
        assert_includes listed, "/dev/null"
        refute_includes listed, "talk.jsonl"

        prints(url, "-p", "two", "--session", "talk.jsonl", home: home, chdir: project)
      end
    ensure
      sleeper = File.join(project, "sleeper")
      Process.kill(:KILL, Integer(File.read(sleeper))) if File.exist?(sleeper)
    end
  end

  def verdicts_in(home)
    records(session_files(home).fetch(0)).select { |record| record["customType"] == "tlruby.verdict" }
                                         .map { |record| record.fetch("data") }
  end

  def test_every_turn_of_print_mode_leaves_a_verdict_and_its_reason
    in_a_project do |home, project|
      call = FakeLLM.reply(FakeLLM.tool_events(["t1", "ls", {}]))
      FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("끝"))) do |url, _server|
        assert_equal "끝\n", prints(url, "-p", "hi", home: home, chdir: project)
      end

      verdicts = verdicts_in(home)
      assert_equal [["continue", "the model asked for tools"], ["done", "the model answered without asking for a tool"]],
                   verdicts.map { |data| data.values_at("verdict", "reason") }
    end
  end

  def test_ctrl_c_records_the_turn_as_cancelled
    Dir.mktmpdir("tlruby-e2e") do |home|
      FakeLLM.run(FakeLLM.reply([FakeLLM.message_start], finish: :hang)) do |url, server|
        pid = Process.spawn(FakeLLM.environment(url, home), FakeLLM::EXE, "-p", "hi", out: File::NULL, err: File::NULL,
                                                                                      pgroup: true)
        assert_equal 130, interrupt(pid, server).exitstatus
      end

      assert_equal [["cancelled", "the run was interrupted"]],
                   verdicts_in(home).map { |data| data.values_at("verdict", "reason") }
    end
  end

  def test_the_same_call_again_and_again_ends_print_mode_with_the_reason
    in_a_project do |home, project|
      events = [FakeLLM.message_start, *FakeLLM.text_block(0, "목록을 봅니다"),
                *FakeLLM.block(1, { type: "tool_use", id: "t1", name: "ls", input: {} }),
                *FakeLLM.message_end("tool_use")]
      FakeLLM.run(FakeLLM.reply(events)) do |url, server|
        out, err, status = tlruby(url, home, "-p", "go", chdir: project)

        assert_equal ["목록을 봅니다\n", 1], [out, status.exitstatus]
        assert_match(/\Athe same tool call gave the same result 5 times in a row \(ls\): \d+ tokens used /, err)
        assert_equal 5, server.requests.size
      end
      assert_equal "limit", verdicts_in(home).last.fetch("verdict")
    end
  end

  def test_a_token_limit_ends_print_mode_with_the_reason
    in_a_project do |home, project|
      FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["t1", "ls", {}]))) do |url, server|
        limited = File.expand_path("../support/tlruby_with_limits", __dir__)
        out, err, status = tlruby_as(limited, url, home, "-p", "go", chdir: project)

        assert_equal ["", "token limit of 10 reached: 17 tokens used (input 12, output 5, cache read 0, " \
                          "cache write 0)\n", 1], [out, err, status.exitstatus]
        assert_equal 1, server.requests.size
      end
    end
  end

  def test_a_reply_without_usage_is_saved_as_an_estimate
    in_a_project do |home, project|
      silent = [FakeLLM.message_start({}), *FakeLLM.text_block(0, "안녕하세요"), *FakeLLM.message_end("end_turn", {})]
      FakeLLM.run(FakeLLM.reply(silent)) do |url, _server|
        assert_equal "안녕하세요\n", prints(url, "-p", "hi", home: home, chdir: project)
      end

      said = records(session_files(home).fetch(0)).filter_map { |record| record["message"] }.last
      assert_equal [true, 5], said.fetch("usage").values_at("estimated", "output")
      assert_equal true, verdicts_in(home).last.dig("usage", "estimated")
    end
  end

  def test_a_broken_cache_is_told_on_stderr_once
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, _server|
        prints(url, "-p", "hi", home: home, chdir: project)
        path = session_files(home).fetch(0)
        out, err, status = tlruby(url, home, "-p", "two", "--model", "claude-haiku-4-5", "--session", path,
                                  chdir: project)

        assert_equal ["ok\n", "Prompt cache: the model changed from claude-opus-5-5 to claude-haiku-4-5, so this " \
                              "request cannot reuse the cache.\n", 0], [out, err, status.exitstatus]
      end
    end
  end

  def tlruby_as(command, url, home, *args, **options)
    out, err, status = FakeLLM.tlruby(url, *args, command: command, home: home, **options)
    [out.force_encoding(Encoding::UTF_8), err.force_encoding(Encoding::UTF_8), status]
  end

  def openai(url, **extra)
    { "OPENAI_API_KEY" => "sk-e2e-openai-key", "OPENAI_BASE_URL" => url }.merge(extra.transform_keys(&:to_s))
  end

  def test_an_openai_model_talks_to_the_responses_api
    FakeLLM.run(FakeLLM.response(FakeLLM.message_item(0, "안녕하세요"))) do |url, server|
      assert_equal "안녕하세요\n", prints(url, "-p", "인사", "--model", "openai/gpt-6.2-sol", env: openai(url))

      request = server.requests.fetch(0)
      assert_equal ["POST /responses HTTP/1.1", "Bearer sk-e2e-openai-key", "gpt-6.2-sol"],
                   [request.request_line, request.headers["authorization"], request.json["model"]]
    end
  end

  def test_an_anthropic_model_reference_may_name_its_provider
    FakeLLM.run(text: "ok") do |url, server|
      prints(url, "-p", "hi", "--model", "anthropic/claude-haiku-4-5")

      assert_equal "claude-haiku-4-5", server.requests.first.json["model"]
    end
  end

  def test_a_chat_completions_server_runs_a_tool_and_the_session_records_it
    in_a_project do |home, project|
      File.write(File.join(project, "memo.txt"), "secret word: 노을\n")
      asked = FakeLLM.completion(FakeLLM.completion_calls(["call_1", "read", { path: "memo.txt" }]))
      answered = FakeLLM.completion(FakeLLM.completion_text("노을입니다"))
      FakeLLM.run(asked, answered) do |url, server|
        env = openai(url, OPENAI_API: "openai-completions")
        out = prints(url, "-p", "읽어 줘", "--model", "openai/qwen/qwen3", env: env, home: home, chdir: project)

        assert_equal "노을입니다\n", out
        assert_equal ["POST /chat/completions HTTP/1.1"] * 2, server.requests.map(&:request_line)
        assert_equal "qwen/qwen3", server.requests.first.json["model"]
        last = server.requests.last.json["messages"].last
        assert_equal ["tool", "call_1", "secret word: 노을\n"], last.values_at("role", "tool_call_id", "content")
        saved = records(session_files(home).fetch(0)).filter_map { |record| record["message"] }
        assert_equal ["openai-completions", "openai", "qwen/qwen3"],
                     saved.last.values_at("api", "provider", "model")
        # This server sends no counts, so each turn is judged on an estimate.
        assert_equal [true, true], verdicts_in(home).map { |verdict| verdict.dig("usage", "estimated") }.last(2)
      end
    end
  end

  def test_a_resumed_session_keeps_its_openai_provider_model_and_signatures
    in_a_project do |home, project|
      first = FakeLLM.response(FakeLLM.message_item(0, "첫 답", id: "msg_first", phase: "final_answer"))
      second = FakeLLM.response(FakeLLM.message_item(0, "둘째 답"))
      FakeLLM.run(first, second) do |url, server|
        prints(url, "-p", "하나", "--model", "openai/gpt-6.2-sol", env: openai(url), home: home, chdir: project)
        path = session_files(home).fetch(0)
        out = prints(url, "-p", "둘", "--session", path, env: openai(url), home: home, chdir: project)

        assert_equal "둘째 답\n", out
        again = server.requests.last
        assert_equal ["POST /responses HTTP/1.1", "gpt-6.2-sol"], [again.request_line, again.json["model"]]
        assert_equal ["msg_first", "final_answer"], again.spoken["input"][2].values_at("id", "phase")
        change = records(path).find { |record| record["type"] == "model_change" }
        assert_equal ["openai", "gpt-6.2-sol"], change.values_at("provider", "modelId")
      end
    end
  end

  def test_a_session_without_text_signatures_still_loads
    in_a_project do |home, project|
      path = write_session(File.join(project, "talk.jsonl"), header(File.realpath(project)),
                           said("a1", nil, "user", "hi"),
                           said("a2", "a1", "assistant", "yo", provider: "openai", api: "openai-responses",
                                                               model: "gpt-6.2-sol"))
      FakeLLM.run(FakeLLM.response(FakeLLM.message_item(0, "ok"))) do |url, server|
        assert_equal "ok\n", prints(url, "-p", "two", "--session", path, env: openai(url), home: home, chdir: project)
        assert_equal ["msg_pi_1", "yo"],
                     server.requests.first.json["input"][2].then { |item| [item["id"], item["content"][0]["text"]] }
      end
    end
  end

  def test_a_session_of_a_provider_tlruby_cannot_use_goes_on_with_the_default_model
    in_a_project do |home, project|
      path = write_session(File.join(project, "talk.jsonl"), header(File.realpath(project)),
                           said("a1", nil, "user", "hi"),
                           said("a2", "a1", "assistant", "yo", provider: "google", model: "gemini"))
      FakeLLM.run(text: "ok") do |url, server|
        out, err, status = FakeLLM.tlruby(url, "-p", "two", "--session", path, home: home, chdir: project)

        assert_equal ["ok\n", 0], [out, status.exitstatus]
        assert_equal "warning: the session used google/gemini, which tlruby cannot use yet, " \
                     "so claude-opus-5-5 is used\n", err
        assert_equal "claude-opus-5-5", server.requests.first.json["model"]
      end
    end
  end

  def test_what_is_wrong_with_the_openai_settings_is_said
    FakeLLM.run(text: "unused") do |url, server|
      assert_failure(url, "-p", "hi", "--model", "openai/gpt-4o", env: { "OPENAI_BASE_URL" => url },
                                                                  stderr: "No API key for provider: openai. Set " \
                                                                          "OPENAI_API_KEY, add it to " \
                                                                          "~/.tlruby/agent/auth.json, or pass " \
                                                                          "--api-key with --model.\n")
      assert_failure(url, "-p", "hi", "--model", "openai/gpt-4o", env: openai(url, OPENAI_API: "grpc"),
                     stderr: "plugin openai failed to load: OPENAI_API must be openai-responses or " \
                             "openai-completions, not grpc\n")
      assert_empty server.requests
    end
  end

  def test_a_key_the_server_echoes_never_reaches_the_terminal_or_the_session
    in_a_project do |home, project|
      FakeLLM.run(FakeLLM.raw("bad key sk-e2e-openai-key", status: 401)) do |url, _server|
        assert_failure(url, "-p", "hi", "--model", "openai/gpt-4o", env: openai(url), home: home, chdir: project,
                                                                    stderr: "OpenAI API error (401): bad key [redacted]\n")
        refute_includes File.read(session_files(home).fetch(0)), "sk-e2e-openai-key"
      end
    end
  end

  def sent(server) = server.requests.map(&:spoken)

  # Each run in the same project against one server; returns what was sent.
  def runs(*argument_lists, replies: [FakeLLM.reply(FakeLLM.text_events("ok"))], env: nil, &check)
    in_a_project do |home, project|
      FakeLLM.run(*replies) do |url, server|
        argument_lists.each do |args|
          prints(url, *args, home: home, chdir: project, env: env ? env.call(url) : {})
        end
        check.call(sent(server), home, project)
      end
    end
  end

  def write_file(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def user_file(home, name, content) = write_file(File.join(home, ".tlruby", "agent", name), JSON.generate(content))

  def offered(request) = request.fetch("tools", []).map { |tool| tool["name"] }.sort

  def system_of(request) = request["system"].map { |block| block["text"] }.join

  OFFICIAL = File.expand_path("../support/official_address.rb", __dir__)

  # No base URL is configured, and what would go to a provider's own address
  # goes to the fake server instead.
  def official(url, **extra)
    { "ANTHROPIC_BASE_URL" => nil, "OPENAI_API_KEY" => "sk-e2e-openai-key", "FAKE_PORT" => url[/\d+\z/],
      "RUBYOPT" => "#{ENV.fetch("RUBYOPT", "")} -r#{OFFICIAL}" }.merge(extra.transform_keys(&:to_s))
  end

  def thinking_of(request) = request.values_at("thinking", "output_config", "reasoning", "reasoning_effort")

  NOTHING = [nil, nil, nil, nil].freeze
  ADAPTIVE = { "type" => "adaptive", "display" => "summarized" }.freeze

  def test_thinking_is_asked_of_adaptive_claude_models_as_an_effort
    runs(["-p", "a", "--model", "claude-sonnet-5-6", "--thinking", "high"],
         ["-p", "b", "--model", "claude-opus-5-5:off"],
         ["-p", "c", "--model", "claude-opus-5-5", "--thinking", "minimal"],
         ["-p", "d", "--model", "claude-sonnet-4-6", "--thinking", "xhigh"]) do |requests, _home, _project|
      assert_equal [ADAPTIVE] * 4, requests.map { |r| r["thinking"] }
      assert_equal %w[high low low max], requests.map { |r| r.dig("output_config", "effort") }
    end
  end

  def test_a_known_model_on_the_official_anthropic_address_gets_pi_s_medium
    models = %w[claude-opus-5-5 claude-haiku-4-5 claude-3-5-sonnet-20241022 claude-3-haiku-20240307]
    runs(*models.map { |model| ["-p", "a", "--model", model] },
         env: ->(url) { official(url) }) do |requests, _home, _project|
      budget = { "type" => "enabled", "budget_tokens" => 8192, "display" => "summarized" }
      assert_equal [ADAPTIVE, budget, nil, nil], requests.map { |r| r["thinking"] }
      assert_equal ["medium", nil, nil, nil], requests.map { |r| r.dig("output_config", "effort") }
    end
  end

  def test_a_known_model_on_the_official_openai_address_gets_pi_s_medium
    reply = FakeLLM.response(FakeLLM.message_item(0, "ok"))
    runs(["-p", "a", "--model", "openai/gpt-6.2-sol"], ["-p", "b", "--model", "openai/gpt-4o"],
         replies: [reply], env: ->(url) { official(url) }) do |requests, _home, _project|
      assert_equal [{ "effort" => "medium", "summary" => "auto" }, nil], requests.map { |r| r["reasoning"] }
    end
    completion = FakeLLM.completion(FakeLLM.completion_text("ok"))
    runs(["-p", "a", "--model", "openai/o3"], ["-p", "b", "--model", "openai/gpt-4o"], replies: [completion],
         env: ->(url) { official(url, OPENAI_API: "openai-completions") }) do |requests, _home, _project|
      assert_equal ["medium", nil], requests.map { |r| r["reasoning_effort"] }
    end
  end

  def test_a_server_of_one_s_own_gets_a_thinking_field_only_for_a_model_known_to_reason
    runs(["-p", "a"], ["-p", "b", "--model", "claude-haiku-4-5"]) do |requests, _home, _project|
      requests.each { |request| refute_equal NOTHING, thinking_of(request) }
    end
    reply = FakeLLM.response(FakeLLM.message_item(0, "ok"))
    runs(["-p", "a", "--model", "openai/gpt-6.2-sol"], replies: [reply],
                                                       env: ->(url) { openai(url) }) do |requests, _home, _project|
      refute_equal NOTHING, thinking_of(requests.first)
    end
    completion = FakeLLM.completion(FakeLLM.completion_text("ok"))
    runs(["-p", "a", "--model", "openai/o3"], ["-p", "b", "--model", "openai/llama3"], replies: [completion],
         env: ->(url) { openai(url, OPENAI_API: "openai-completions") }) do |requests, _home, _project|
      # o3 is known by its name alone, and only at OpenAI's own address.
      assert_equal [NOTHING] * 2, requests.map { |request| thinking_of(request) }
    end
  end

  def test_a_level_the_user_asks_for_is_sent_to_any_model_and_server
    completion = FakeLLM.completion(FakeLLM.completion_text("ok"))
    runs(["-p", "a", "--model", "openai/llama3", "--thinking", "high"], ["-p", "b", "--model", "openai/llama3:low"],
         replies: [completion],
         env: ->(url) { openai(url, OPENAI_API: "openai-completions") }) do |requests, _home, _project|
      assert_equal(%w[high low], requests.map { |r| r["reasoning_effort"] })
    end
    runs(["-p", "a", "--model", "claude-3-5-sonnet-20241022", "--thinking", "low"]) do |requests, _home, _project|
      assert_equal 2048, requests.first.dig("thinking", "budget_tokens")
    end
  end

  def test_a_project_s_default_level_goes_to_known_models_only
    in_a_project do |home, project|
      write_file(File.join(project, ".tlruby", "settings.json"), JSON.generate(defaultThinkingLevel: "high"))
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "a", home: home, chdir: project)
        prints(url, "-p", "b", home: home, chdir: project, env: official(url))
        prints(url, "-p", "x", "--model", "claude-unheard-of", home: home, chdir: project)
        FileUtils.rm_r(File.join(project, ".tlruby"))
        user_file(home, "settings.json", { defaultThinkingLevel: "low" })
        prints(url, "-p", "c", home: home, chdir: project)

        assert_equal(["high", "high", nil, "low"], sent(server).map { |r| r.dig("output_config", "effort") })
      end
    end
  end

  def test_the_level_of_a_known_model_follows_the_session_to_another_server
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "a", home: home, chdir: project, env: official(url))
        prints(url, "-p", "b", "-c", home: home, chdir: project)

        assert_equal([ADAPTIVE, ADAPTIVE], sent(server).map { |r| r["thinking"] })
      end
    end
  end

  def test_thinking_is_a_token_budget_for_older_claude_models_and_off_turns_it_off
    model = "claude-haiku-4-5"
    runs(["-p", "a", "--model", "#{model}:low"], ["-p", "b", "--model", model, "--thinking", "xhigh"],
         ["-p", "c", "--model", "#{model}:low", "--thinking", "off"]) do |requests, _home, _project|
      assert_equal [{ "type" => "enabled", "budget_tokens" => 2048, "display" => "summarized" },
                    { "type" => "enabled", "budget_tokens" => 16_384, "display" => "summarized" },
                    { "type" => "disabled" }], requests.map { |r| r["thinking"] }
      assert_equal [nil] * 3, requests.map { |r| r["output_config"] }
      assert_equal [model] * 3, requests.map { |r| r["model"] }
    end
  end

  def test_thinking_reaches_the_responses_protocol
    reply = FakeLLM.response(FakeLLM.message_item(0, "ok"))
    runs(["-p", "a", "--model", "openai/gpt-6.2-sol", "--thinking", "high"],
         ["-p", "b", "--model", "openai/gpt-4o"],
         replies: [reply], env: ->(url) { openai(url) }) do |requests, _home, _project|
      assert_equal [{ "effort" => "high", "summary" => "auto" }, nil], requests.map { |r| r["reasoning"] }
    end
  end

  def test_thinking_reaches_the_chat_completions_protocol
    reply = FakeLLM.completion(FakeLLM.completion_text("ok"))
    runs(["-p", "a", "--model", "openai/o3", "--thinking", "high"], ["-p", "b", "--model", "openai/gpt-4o"],
         replies: [reply],
         env: ->(url) { openai(url, OPENAI_API: "openai-completions") }) do |requests, _home, _project|
      assert_equal ["high", nil], requests.map { |r| r["reasoning_effort"] }
    end
  end

  def test_the_thinking_level_is_saved_and_restored_with_the_session
    runs(["-p", "a", "--thinking", "high"], ["-p", "b", "-c"],
         ["-p", "c", "-c", "--thinking", "low"]) do |requests, home, _project|
      assert_equal %w[high high low], requests.map { |r| r.dig("output_config", "effort") }
      levels = records(session_files(home).fetch(0)).filter_map { |record| record["thinkingLevel"] }
      assert_equal %w[high low], levels
    end
  end

  def test_the_system_prompt_stays_the_same_byte_for_byte_also_after_a_resume
    in_a_project do |home, project|
      write_file(File.join(project, "AGENTS.md"), "규칙: 짧게\n")
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "a", home: home, chdir: project)
        prints(url, "-p", "b", "-c", home: home, chdir: project)

        first, second = sent(server)
        assert_equal JSON.generate(first["system"]), JSON.generate(second["system"])
        assert_includes system_of(first), "<project_instructions path=\"#{File.realpath(project)}/AGENTS.md\">\n" \
                                          "규칙: 짧게\n\n</project_instructions>"
        assert system_of(first).start_with?("You are a coding assistant running inside tlruby,")
      end
    end
  end

  def test_changed_instructions_are_used_on_resume_and_the_cache_notice_says_so
    in_a_project do |home, project|
      file = write_file(File.join(project, "AGENTS.md"), "old rule")
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "a", home: home, chdir: project)
        File.write(file, "new rule")
        _, err, status = tlruby(url, home, "-p", "b", "-c", chdir: project)

        assert_equal ["Prompt cache: the system prompt changed (project instructions), so this request cannot " \
                      "reuse the cache.\n", 0], [err, status.exitstatus]
        assert_includes system_of(sent(server).last), "new rule"
        refute_includes system_of(sent(server).last), "old rule"
      end
    end
  end

  def test_a_change_of_protocol_is_named_in_the_cache_notice
    in_a_project do |home, project|
      completion = FakeLLM.completion(FakeLLM.completion_text("ok"))
      FakeLLM.run(completion, FakeLLM.response(FakeLLM.message_item(0, "ok"))) do |url, _server|
        prints(url, "-p", "a", "--model", "openai/gpt-4o", env: openai(url, OPENAI_API: "openai-completions"),
                                                           home: home, chdir: project)
        _, err, = tlruby_as(FakeLLM::EXE, url, home, "-p", "b", "-c", env: openai(url), chdir: project)

        assert_equal "Prompt cache: the protocol changed from openai-completions to openai-responses, so this " \
                     "request cannot reuse the cache.\n", err
      end
    end
  end

  def test_the_instruction_files_can_be_left_out
    in_a_project do |home, project|
      write_file(File.join(project, "CLAUDE.md"), "left out")
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "a", "-nc", home: home, chdir: project)

        refute_includes system_of(sent(server).first), "left out"
      end
    end
  end

  # ledger: REQ-PROMPT-1 reach
  def test_the_model_is_told_how_to_work_and_the_facts_of_the_session_come_apart_from_it
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "hi", home: home, chdir: project)
        request = server.requests.first.json
        rules = system_of(request)

        ["Carry the task through", "Read the code before you change it", "Ask before what cannot be undone",
         "a change of direction", "set \"paused\" there"].each { |part| assert_includes rules, part }
        refute_includes rules, "Session facts"
        assert FakeLLM.facts?(request["messages"].first), "no session facts before the first message"
        assert_equal 2, request["messages"].size
      end
    end
  end

  def test_the_prompt_options_take_a_text_or_a_file
    in_a_project do |home, project|
      write_file(File.join(project, "system.txt"), "From a file")
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "a", "--system-prompt", "system.txt", "--append-system-prompt", "first",
               "--append-system-prompt", "second", home: home, chdir: project)

        prompt = system_of(sent(server).first)
        assert prompt.start_with?("From a file\n\n<addendum>\nfirst\n\nsecond\n</addendum>"), prompt
      end
    end
  end

  def test_the_tool_options_choose_what_is_offered
    runs(["-p", "a"], ["-p", "b", "--tools", "read,gr*"], ["-p", "c", "--tools", "+grep,-write"],
         ["-p", "d", "--exclude-tools", "bash,edit"], ["-p", "e", "--no-tools"],
         ["-p", "f", "--no-builtin-tools"], ["-p", "g", "-nt", "--tools", "+ls"]) do |requests, _home, _project|
      assert_equal [%w[ask bash edit goal ptc read subagent timer todo write], %w[grep read],
                    %w[ask bash edit goal grep ptc read subagent timer todo],
                    %w[ask goal read subagent timer todo write], [], [], %w[ls]],
                   requests.map { |request| offered(request) }
      assert_includes system_of(requests[4]), "<tools>\n(none)"
      assert_includes system_of(requests[2]), "- grep: "
    end
  end

  def test_files_named_with_an_at_sign_go_into_the_first_message
    in_a_project do |home, project|
      real = File.realpath(project)
      write_file(File.join(project, "a.md"), "\uFEFF내용\n")
      write_file(File.join(project, "empty.md"), "")
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "@a.md", "@empty.md", "read", "then this", stdin: " piped \n", home: home, chdir: project)

        first, second = sent(server)
        assert_equal "piped<file name=\"#{real}/a.md\">\n내용\n\n</file>\nread",
                     first.dig("messages", 0, "content", 0, "text")
        assert_equal "then this", second["messages"].last.dig("content", 0, "text")
      end
    end
  end

  def test_an_image_named_with_an_at_sign_is_attached
    in_a_project do |home, project|
      png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
      File.binwrite(File.join(project, "dot.png"), png.unpack1("m"))
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "@dot.png", "what", home: home, chdir: project)

        content = sent(server).first.dig("messages", 0, "content")
        assert_equal ["<file name=\"#{File.realpath(project)}/dot.png\"></file>\nwhat"],
                     content.filter_map { |block| block["text"] }
        assert_equal ["image/png"], content.filter_map { |block| block.dig("source", "media_type") }
      end
    end
  end

  def test_an_oversized_image_is_sent_smaller_however_it_comes_and_saved_as_it_was_sent
    in_a_project do |home, project|
      File.binwrite(File.join(project, "attached.png"), TestImages.png(2500, 100))
      File.binwrite(File.join(project, "read.png"), TestImages.png(100, 2500))
      call = FakeLLM.reply(FakeLLM.tool_events(["t1", "read", { path: "read.png" }]))
      FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
        assert_equal "done\n", prints(url, "-p", "@attached.png", "look", home: home, chdir: project)

        attached = sent(server).first.dig("messages", 0, "content")
        assert_equal ["<file name=\"#{File.realpath(project)}/attached.png\">" \
                      "[Image: original 2500x100, displayed at 2000x80. " \
                      "Multiply coordinates by 1.25 to map to original image.]</file>\nlook"],
                     attached.filter_map { |block| block["text"] }
        answered = results_of(server.requests.last).first.fetch("content")
        assert_equal "Read image file read.png [image/png]\n[Image: original 100x2500, displayed at 80x2000. " \
                     "Multiply coordinates by 1.25 to map to original image.]", answered.first.fetch("text")

        shown = [*attached, *answered].filter_map { |block| block.dig("source", "data") }
        assert_equal [[2000, 80], [80, 2000]], shown.map { |data| TestImages.size_of(data.unpack1("m0")) }
        saved = records(session_files(home).fetch(0)).filter_map { |record| record["message"] }
                                                     .flat_map { |message| Array(message["content"]) }
                                                     .filter_map { |block| block["data"] if block["type"] == "image" }
        assert_equal shown, saved
      end
    end
  end

  def test_an_image_that_cannot_be_read_is_left_out_and_the_run_goes_on
    in_a_project do |home, project|
      File.binwrite(File.join(project, "lies.png"), TestImages.png_claiming(100_000, 100_000))
      reason = "[Image omitted: the image of 100000x100000 is more than the limit of 150 megapixels.]"
      call = FakeLLM.reply(FakeLLM.tool_events(["t1", "read", { path: "lies.png" }]))
      FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
        assert_equal "done\n", prints(url, "-p", "@lies.png", "look", home: home, chdir: project)

        assert_equal "<file name=\"#{File.realpath(project)}/lies.png\">#{reason}</file>\nlook",
                     sent(server).first.dig("messages", 0, "content", 0, "text")
        assert_equal "Read image file lies.png [image/png]\n#{reason}",
                     results_of(server.requests.last).first.fetch("content")
        refute_includes server.requests.last.body, "base64"
      end
    end
  end

  def test_continue_takes_the_session_that_was_written_to_last
    runs(["-p", "first talk"], ["-p", "second talk"]) do |_requests, home, project|
      older, newer = session_files(home)
      File.utime(Time.now + 60, Time.now + 60, older)
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-c", "-p", "more", home: home, chdir: project)

        assert_includes server.requests.first.body, "first talk"
        refute_includes server.requests.first.body, "second talk"
      end
      assert_equal 2, session_files(home).size
      assert_operator File.size(older), :>, File.size(newer)
    end
  end

  def test_continue_without_a_session_starts_one
    runs(["-c", "-p", "a"]) do |requests, home, _project|
      assert_equal [1, 1], [requests.first["messages"].size, session_files(home).size]
    end
  end

  def test_a_session_id_is_created_once_and_opened_after
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        out, err, = tlruby(url, home, "-p", "a", "--session-id", "my-task.1", chdir: project)
        assert_equal ["ok\n", "Warning: No project session found with id 'my-task.1'; creating a new session " \
                              "with that id.\n"], [out, err]
        prints(url, "-p", "b", "--session-id", "my-task.1", home: home, chdir: project)

        assert_equal 3, sent(server).last["messages"].size
        assert_equal(["my-task.1"], session_files(home).map { |path| records(path).first["id"] })
        assert_failure url, "-p", "c", "--session-id", "bad id", home: home, chdir: project,
                                                                 stderr: "Error: Session id must be non-empty, " \
                                                                         "contain only alphanumeric characters, " \
                                                                         "'-', '_', and '.', and start and end " \
                                                                         "with an alphanumeric character\n"
      end
    end
  end

  def test_fork_copies_a_session_into_the_current_project
    in_a_project do |home, project|
      source = write_session(File.join(project, "talk.jsonl"), header("/elsewhere", id: "source-1"),
                             said("a1", nil, "user", "예전 질문"), said("a2", "a1", "assistant", "예전 답"))
      before = File.read(source)
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "next", "--fork", source, "--session-id", "copy-1", home: home, chdir: project)

        assert_equal 3, sent(server).first["messages"].size
        head, first, = records(session_files(home).fetch(0))
        assert_equal ["copy-1", File.realpath(project), source], head.values_at("id", "cwd", "parentSession")
        assert_equal "a1", first["id"]
        assert_equal before, File.read(source)
        assert_failure url, "-p", "x", "--fork", source, "--session-id", "copy-1", home: home, chdir: project,
                                                                                  stderr: "Error: Session already " \
                                                                                          "exists with id 'copy-1'\n"
        assert_failure url, "-p", "x", "--fork", "nothing", home: home, chdir: project,
                                                            stderr: "No session found matching 'nothing'\n"
      end
    end
  end

  def test_a_session_folder_can_be_chosen
    in_a_project do |home, project|
      folder = File.join(File.dirname(home), "mine")
      settings = File.join(File.dirname(home), "settings")
      user_file(home, "settings.json", { sessionDir: settings })
      FakeLLM.run(text: "ok") do |url, server|
        prints(url, "-p", "a", "--session-dir", folder, home: home, chdir: project)
        prints(url, "-p", "b", "-c", "--session-dir", folder, home: home, chdir: project)
        prints(url, "-p", "c", home: home, chdir: project)

        assert_equal([1, 3, 1], sent(server).map { |request| request["messages"].size })
        assert_equal([1, 1], [folder, settings].map { |dir| Dir.glob(File.join(dir, "*.jsonl")).size })
        assert_empty session_files(home)
      end
    end
  end

  def test_a_name_is_saved_with_the_session
    runs(["-p", "a", "--name", " two\nlines "]) do |_requests, home, _project|
      named = records(session_files(home).fetch(0)).find { |record| record["type"] == "session_info" }

      assert_equal "two lines", named["name"]
    end
  end

  def test_a_bare_model_name_goes_to_the_provider_it_names
    in_a_project do |home, project|
      FakeLLM.run(FakeLLM.response(FakeLLM.message_item(0, "ok"))) do |url, server|
        %w[gpt-6.2-sol o3].each do |model|
          prints(url, "-p", "a", "--model", model, env: openai(url), home: home, chdir: project)
        end
        prints(url, "-p", "b", "--provider", "openai", "--model", "llama3", env: openai(url),
                                                                            home: home, chdir: project)

        assert_equal(%w[gpt-6.2-sol o3 llama3], sent(server).map { |request| request["model"] })
        assert_equal ["POST /responses HTTP/1.1"], server.requests.map(&:request_line).uniq
      end
    end
  end

  def test_a_bare_name_of_no_known_provider_is_refused_with_what_to_type
    FakeLLM.run(text: "unused") do |url, server|
      assert_failure url, "-p", "a", "--model", "llama3",
                     stderr: "Error: Cannot tell which provider serves \"llama3\". Write it as " \
                             "anthropic/llama3 or openai/llama3, or add --provider.\n"
      assert_failure url, "-p", "a", "--provider", "google", "--model", "gemini",
                     stderr: "Error: Unknown provider \"google\". tlruby supports anthropic and openai.\n"
      assert_empty server.requests
    end
  end

  def test_the_settings_choose_the_model_and_the_option_overrides_them
    in_a_project do |home, project|
      user_file(home, "settings.json",
                { defaultProvider: "openai", defaultModel: "local-model", defaultThinkingLevel: "low" })
      answers = [FakeLLM.response(FakeLLM.message_item(0, "ok")), FakeLLM.reply(FakeLLM.text_events("ok"))]
      FakeLLM.run(*answers) do |url, server|
        prints(url, "-p", "a", env: openai(url), home: home, chdir: project)
        prints(url, "-p", "b", "--model", "claude-haiku-4-5", home: home, chdir: project)

        assert_equal(%w[local-model claude-haiku-4-5], sent(server).map { |request| request["model"] })
        assert_equal 2048, sent(server).last.dig("thinking", "budget_tokens")
      end
    end
  end

  def test_the_user_s_key_and_address_files_are_used_by_the_command
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        key = user_file(home, "auth.json", { anthropic: { type: "api_key", key: "sk-from-auth" } })
        File.chmod(0o600, key)
        user_file(home, "models.json", { providers: { anthropic: { baseUrl: url } } })
        prints("http://127.0.0.1:1", "-p", "a", "--offline", home: home, chdir: project)

        assert_equal "sk-from-auth", server.requests.first.headers["x-api-key"]
      end
    end
  end

  # Asks a server that is always busy, and returns how often it was asked with
  # what was said on stderr.
  def asked_of_a_busy_server(user:, project: nil, command: FakeLLM::EXE)
    in_a_project do |home, folder|
      user_file(home, "settings.json", { retry: user })
      write_file(File.join(folder, ".tlruby", "settings.json"), JSON.generate(retry: project)) if project
      FakeLLM.run(FakeLLM.raw("busy", status: 500)) do |url, server|
        _, err, status = tlruby_as(command, url, home, "-p", "hi", chdir: folder)

        assert_equal 1, status.exitstatus
        return [server.requests.size, err]
      end
    end
  end

  def test_the_settings_file_sets_how_often_and_how_soon_a_request_is_tried_again
    requests, err = asked_of_a_busy_server(user: { maxRetries: 2, baseDelayMs: 10 })

    assert_equal 3, requests
    assert_equal "retry 1 of 2 in 0.01s: 500 busy\nretry 2 of 2 in 0.02s: 500 busy\n500 busy\n", err
  end

  def test_the_settings_file_turns_retries_off
    assert_equal [1, "500 busy\n"], asked_of_a_busy_server(user: { enabled: false })
  end

  def test_a_project_can_only_lower_the_retries
    user = { maxRetries: 2, baseDelayMs: 10 }

    assert_equal 3, asked_of_a_busy_server(user: user, project: { maxRetries: 9, baseDelayMs: 9000 }).first
    assert_equal 2, asked_of_a_busy_server(user: user, project: { maxRetries: 1 }).first
    assert_equal 1, asked_of_a_busy_server(user: user, project: { enabled: false }).first
    assert_equal 1, asked_of_a_busy_server(user: { enabled: false }, project: { enabled: true }).first
  end

  def test_the_retries_a_caller_passes_come_before_the_settings
    requests, = asked_of_a_busy_server(user: { enabled: false }, command: SHORT_RETRIES)

    assert_equal 4, requests
  end

  # ledger: REQ-PROFILE-1 reach
  def test_a_profile_gives_the_run_its_own_settings_keys_and_sessions
    in_a_project do |home, project|
      FakeLLM.run(text: "ok") do |url, server|
        user_file(home, "settings.json", { defaultModel: "claude-haiku-4-5" })
        work = File.join(home, ".tlruby", "profiles", "work")
        write_file(File.join(work, "settings.json"), JSON.generate(defaultModel: "claude-sonnet-5-6"))
        key = write_file(File.join(work, "auth.json"),
                         JSON.generate(anthropic: { type: "api_key", key: "sk-of-work" }))
        File.chmod(0o600, key)
        write_file(File.join(work, "tools-notice-shown"), "")

        prints(url, "-p", "one", "--profile", "work", home: home, chdir: project)
        prints(url, "-p", "two", "-c", home: home, chdir: project, env: { "TLRUBY_PROFILE" => "work" })
        prints(url, "-p", "three", "-c", home: home, chdir: project)

        assert_equal %w[claude-sonnet-5-6 claude-sonnet-5-6 claude-haiku-4-5],
                     sent(server).map { _1["model"] }
        assert_equal(%w[sk-of-work sk-of-work test-key], server.requests.map { _1.headers["x-api-key"] })
        assert_equal [3, 1], sent(server).drop(1).map { _1["messages"].size }
        assert_equal 1, Dir.glob(File.join(work, "sessions", "*", "*.jsonl")).size
      end
    end
  end

  # ledger: REQ-PROFILE-1 reach
  def test_a_missing_profile_fails_a_run_without_a_screen_and_is_not_made
    in_a_project do |home, project|
      FakeLLM.run(text: "unused") do |url, server|
        said = "Error: There is no profile \"work\". Profiles: default. " \
               "tlruby makes a profile only when it can ask: start it in a terminal with --profile work.\n"
        assert_failure url, "-p", "a", "--profile", "work", stderr: said, home: home, chdir: project
        assert_empty server.requests
        refute_path_exists File.join(home, ".tlruby", "profiles")
      end
    end
  end

  def test_the_import_from_pi_needs_a_terminal
    in_a_project do |home, project|
      FakeLLM.run(text: "unused") do |url, server|
        assert_failure url, "--import-pi", stderr: "Error: --import-pi asks what to take, so it needs a terminal.\n",
                                           home: home, chdir: project
        assert_empty server.requests
      end
    end
  end

  WITH_MODS = File.expand_path("../support/tlruby_with_mods", __dir__)

  # ledger: REQ-HOOK-1 reach
  def test_plugin_hooks_hear_a_run_in_pis_order_and_can_block_a_tool_call
    Dir.mktmpdir("tlruby-hooks") do |dir|
      heard = File.join(dir, "events")
      env = { "TLRUBY_TEST_MODS" => "recorder,guard", "TLRUBY_TEST_EVENTS" => heard }
      FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["c1", "bash", { command: "rm -r x" }],
                                                    ["c2", "bash", { command: "echo ran" }])),
                  FakeLLM.reply(FakeLLM.text_events("stopped"))) do |url, server|
        out, err, status = FakeLLM.tlruby(url, "-p", "clean", command: WITH_MODS, env: env)
        assert_equal ["stopped\n", "", 0], [out, FakeLLM.but_unlisted(err), status.exitstatus]
        blocked, ran = server.requests.last.json.fetch("messages").last.fetch("content")

        assert_equal ["removing is not allowed", true], [blocked.fetch("content"), blocked["is_error"]]
        assert_includes ran.fetch("content").to_s, "ran"
      end
      names = File.readlines(heard, chomp: true)

      assert_equal ["session_start startup", "input interactive", "before_agent_start", "agent_start"], names.take(4)
      assert_equal ["agent_end", "agent_settled", "session_shutdown quit"], names.last(3)
      order = %w[turn_start context before_provider_request after_provider_response message_start
                 tool_execution_start tool_call tool_result tool_execution_end turn_end]
      firsts = order.map { |name| names.index { |line| line.split.first == name } }
      assert_equal firsts.compact, firsts, "not every event of a turn was heard: #{names.join(", ")}"
    end
  end
end
