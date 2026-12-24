# frozen_string_literal: true

require "test_helper"
require "support/fake_llm"

class PrintModeTest < Minitest::Test
  def prints(url, *args, **options)
    out, err, status = FakeLLM.tlruby(url, *args, **options)
    assert_equal ["", 0], [err, status.exitstatus]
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
      roles = server.requests.last.json["messages"].map { |message| message["role"] }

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
    FakeLLM.run(FakeLLM.raw(body, status: 500)) do |url|
      assert_failure url, "-p", "hi", stderr: "500 #{body}\n"
    end
  end

  def test_the_cause_of_an_error_is_on_stderr
    overloaded = { type: "error", error: { type: "overloaded_error", message: "Overloaded" } }
    FakeLLM.run(FakeLLM.reply([FakeLLM.message_start, *FakeLLM.text_block(0, "half"), overloaded])) do |url|
      assert_failure url, "-p", "hi", stderr: "#{JSON.generate(overloaded)}\n"
    end
    assert_failure "http://127.0.0.1:1", "-p", "hi",
                   stderr: "Failed to open TCP connection to 127.0.0.1:1 " \
                           "(Connection refused - connect(2) for \"127.0.0.1\" port 1)\n"
  end

  def test_a_missing_api_key_is_reported_without_a_request
    FakeLLM.run(text: "unused") do |url, server|
      assert_failure url, "-p", "hi", env: { "ANTHROPIC_API_KEY" => nil },
                                      stderr: "No API key for provider: anthropic\n"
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

      assert_equal %w[read bash edit write], server.requests.first.json["tools"].map { |tool| tool["name"] }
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
      results_of(server.requests.last).map { |result| result.values_at("content", "is_error") }
    end
  end

  def test_a_bash_call_runs_and_its_output_and_exit_code_go_back
    Dir.mktmpdir("tlruby-e2e") do |dir|
      results = results_of_calls(["t1", "bash", { command: "cd #{dir} && echo hi > out.txt && cat out.txt" }],
                                 ["t2", "bash", { command: "echo oops >&2; exit 3", timeout: 5 }])

      assert_equal [["hi\n", false], ["oops\n\n\nCommand exited with code 3", true]], results
      assert_equal "hi\n", File.read(File.join(dir, "out.txt"))
    end
  end

  def test_an_edit_call_changes_the_file_even_when_its_edits_are_a_string
    Dir.mktmpdir("tlruby-e2e") do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, "one\ntwo\n")
      edits = JSON.generate([{ oldText: "two", newText: "2" }])
      results = results_of_calls(["t1", "edit", { path: path, edits: edits }],
                                 ["t2", "edit", { path: path, oldText: "one", newText: "1" }])

      assert_equal [["Successfully replaced 1 block(s) in #{path}.", false]] * 2, results
      assert_equal "1\n2\n", File.read(path)
    end
  end

  def test_a_write_call_creates_the_file_and_its_folders
    Dir.mktmpdir("tlruby-e2e") do |dir|
      path = File.join(dir, "new/deep/a.txt")
      results = results_of_calls(["t1", "write", { path: path, content: "made\n" }])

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

  def test_ctrl_c_during_a_command_ends_its_whole_process_group
    Dir.mktmpdir("tlruby-e2e") do |dir|
      pids = File.join(dir, "pids")
      command = "echo $$ >> #{pids}; sleep 30 & echo $! >> #{pids}; wait"
      FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: command }]))) do |url, _server|
        status, output = interrupt_once(url, dir) { File.exist?(pids) && File.read(pids).count("\n") == 2 }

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
  def interrupt_once(url, home, &ready)
    reader, writer = IO.pipe
    pid = Process.spawn(FakeLLM.environment(url, home), FakeLLM::EXE, "-p", "go", out: writer, err: writer,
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
      [["--nope", "-p", "hi"], ["-p", "hi", "--model"], ["hi"]].each do |args|
        assert_failure url, *args, stderr: "usage: tlruby --version\n"
      end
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
    sleep 0.1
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
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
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
    Dir.glob("**/*", File::FNM_DOTMATCH, base: directory).sort.to_h do |path|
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
end
