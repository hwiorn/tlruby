# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "json"
require "tlruby/config"
require "tlruby/llm/message"
require "tlruby/session/store"
require "support/clocked_app"
require "support/tui_session"
require "timeout"

# The expected text of a record and of what the model gets is what Pi 1.11.0
# wrote and said for the same results, taken with pi-check/pi_session.mjs; the
# cases of long output and of escape sequences are those of Pi's
# bash-executor-truncation.test.ts and agent-session-bash-persistence.test.ts,
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.
class ShellLineTest < Minitest::Test
  include TLRuby

  Entry = TLRuby::Session::Entry

  # A session as Pi's own SessionManager wrote it.
  WRITTEN_BY_PI = <<~'JSONL'
    {"type":"session","version":3,"id":"01a2ab74-8b89-7162-86fe-7f3a762d0d7b","timestamp":"2026-12-25T04:27:51.562Z","cwd":"/work"}
    {"type":"message","id":"676dbfab","parentId":null,"timestamp":"2026-12-25T04:27:51.567Z","message":{"role":"user","content":[{"type":"text","text":"hello"}],"timestamp":1766640000000}}
    {"type":"message","id":"0e409e5c","parentId":"676dbfab","timestamp":"2026-12-25T04:27:51.567Z","message":{"role":"bashExecution","command":"ls","output":"a\nb\n","exitCode":0,"cancelled":false,"truncated":false,"timestamp":1766640000000,"excludeFromContext":false}}
    {"type":"message","id":"2f8598d1","parentId":"0e409e5c","timestamp":"2026-12-25T04:27:51.567Z","message":{"role":"bashExecution","command":"false","output":"","exitCode":1,"cancelled":false,"truncated":false,"timestamp":1766640000000,"excludeFromContext":false}}
    {"type":"message","id":"ed4294ea","parentId":"2f8598d1","timestamp":"2026-12-25T04:27:51.567Z","message":{"role":"bashExecution","command":"sleep 9","output":"","cancelled":true,"truncated":false,"timestamp":1766640000000,"excludeFromContext":false}}
    {"type":"message","id":"b672c66f","parentId":"ed4294ea","timestamp":"2026-12-25T04:27:51.567Z","message":{"role":"bashExecution","command":"yes","output":"y\ny","exitCode":0,"cancelled":false,"truncated":true,"fullOutputPath":"/tmp/pi-bash-1.log","timestamp":1766640000000,"excludeFromContext":false}}
    {"type":"message","id":"dcea882e","parentId":"b672c66f","timestamp":"2026-12-25T04:27:51.567Z","message":{"role":"bashExecution","command":"big","output":"z","exitCode":2,"cancelled":false,"truncated":true,"fullOutputError":"ENOSPC","timestamp":1766640000000,"excludeFromContext":false}}
    {"type":"message","id":"37fed515","parentId":"dcea882e","timestamp":"2026-12-25T04:27:51.567Z","message":{"role":"bashExecution","command":"secret","output":"s\n","exitCode":0,"cancelled":false,"truncated":false,"timestamp":1766640000000,"excludeFromContext":true}}
  JSONL

  SAID_BY_PI = [
    "hello",
    "Ran `ls`\n```\na\nb\n\n```",
    "Ran `false`\n(no output)\n\nCommand exited with code 1",
    "Ran `sleep 9`\n(no output)\n\n(command cancelled)",
    "Ran `yes`\n```\ny\ny\n```\n\n[Output truncated. Full output: /tmp/pi-bash-1.log]",
    "Ran `big`\n```\nz\n```\n\nCommand exited with code 2\n\n" \
    "[Output truncated. Could not save the full output: ENOSPC]"
  ].freeze

  def setup
    @dir = ScreenFolder.make
    @tmp = File.join(@dir, "tmp")
    Dir.mkdir(@tmp)
    @runner = ShellLine::Runner.new(cwd: @dir, tmp_dir: @tmp)
  end

  def teardown
    @runner.close
    FileUtils.rm_rf(@dir)
  end

  def run_line(text, signal: nil, runner: @runner, &shown)
    Timeout.timeout(30) { runner.run(ShellLine.parse(text), signal: signal, &shown) }
  end

  def said(messages) = messages.map { |message| message.content.map(&:text).join }

  def alive?(pid)
    File.read("/proc/#{pid}/stat").split(") ").last[0] != "Z"
  rescue SystemCallError
    false
  end

  # ledger: REQ-SH-1 "!만 있는 입력"
  def test_a_bang_alone_is_a_message_and_not_a_command
    ["!", "!!", "!   ", "!! \n ", "  !  "].each { |text| assert_nil ShellLine.parse(text), text.inspect }
    ["ls !", "see the !important rule", "", "a\n!ls"].each { |text| assert_nil ShellLine.parse(text), text.inspect }
  end

  def test_leading_and_trailing_space_is_not_part_of_the_command
    line = ShellLine.parse("  \n !  ls -la  \n")

    assert_equal ["ls -la", false], [line.command, line.excluded]
    assert_equal ["!x", true], ShellLine.parse("!!!x").to_h.values_at(:command, :excluded)
  end

  # ledger: REQ-SH-1 "!!로 시작하는 명령"
  def test_two_bangs_run_the_command_and_keep_it_from_the_model
    line = ShellLine.parse("!!echo private")
    execution = run_line("!!echo private")

    assert_equal ["echo private", true], [line.command, line.excluded]
    assert_equal ["private\n", true], [execution.output, execution.to_h["excludeFromContext"]]
    assert_empty execution.messages
    assert_equal false, run_line("!echo public").to_h["excludeFromContext"]
  end

  # ledger: REQ-SH-1 "여러 줄 명령"
  def test_runs_every_line_of_a_command
    execution = run_line("!echo one\necho two\nfor n in 3 4\ndo echo $n\ndone")

    assert_equal "echo one\necho two\nfor n in 3 4\ndo echo $n\ndone", execution.command
    assert_equal ["one\ntwo\n3\n4\n", 0], [execution.output, execution.exit_code]
  end

  # ledger: REQ-SH-1 "종료 코드가 0이 아닌 명령"
  def test_keeps_the_exit_code_of_a_command_that_failed
    execution = run_line("!echo bad; exit 3")

    assert_equal 3, execution.exit_code
    assert_equal ["Ran `echo bad; exit 3`\n```\nbad\n\n```\n\nCommand exited with code 3"], said(execution.messages)
    assert_equal ["(exit 3)"], execution.notes
  end

  # ledger: REQ-SH-1 "출력이 없는 명령"
  def test_says_that_a_command_printed_nothing
    execution = run_line("!true")

    assert_equal ["", 0, false], [execution.output, execution.exit_code, execution.truncated]
    assert_equal ["Ran `true`\n(no output)"], said(execution.messages)
    assert_equal ["(no output)"], execution.notes
  end

  def test_runs_in_the_folder_of_the_conversation_and_streams_what_it_prints
    File.write(File.join(@dir, "marker.txt"), "")
    seen = []
    execution = run_line("!ls; sleep 0.5; echo later") { |text| seen << text }

    assert_includes execution.output, "marker.txt"
    assert_operator seen.size, :>=, 2
    refute_includes seen.first, "later"
    assert_includes seen.last, "later"
  end

  def test_runs_without_a_terminal_and_with_an_empty_input
    execution = run_line("!cat; echo end; [ -t 0 ] || echo no-input; : < /dev/tty || echo no-terminal")

    assert_includes execution.output, "end\nno-input\n"
    assert_includes execution.output, "no-terminal\n"
  end

  # ledger: REQ-SH-1 "모델이 작업 중일 때 실행"
  def test_what_ran_while_the_model_worked_joins_the_conversation_after_the_run
    store = TLRuby::Session::Store.new(cwd: @dir)
    pending = ShellLine::Pending.new { |execution| store.append(execution.entry) }
    store.record(TLRuby::LLM::UserMessage.new(content: "work"))
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: {})
    store.record(TLRuby::LLM::AssistantMessage.new(model: "m", content: [call], stop_reason: "toolUse"))

    pending.add(run_line("!echo meanwhile"))
    refute_includes store.entries.to_s, "meanwhile"
    refute_predicate pending, :empty?

    result = TLRuby::LLM::Text.new("done")
    store.record(TLRuby::LLM::ToolResultMessage.new(tool_call_id: "c1", tool_name: "bash", content: [result]))
    pending.flush

    assert_predicate pending, :empty?
    assert_equal [TLRuby::LLM::UserMessage, TLRuby::LLM::AssistantMessage, TLRuby::LLM::ToolResultMessage,
                  TLRuby::LLM::UserMessage], store.messages.map(&:class)
    assert_equal ["Ran `echo meanwhile`\n```\nmeanwhile\n\n```"], said(store.messages.last(1))
  end

  def test_what_cannot_be_saved_is_kept_for_the_next_time
    saved = []
    failing = true
    pending = ShellLine::Pending.new do |execution|
      raise TLRuby::Session::Error, "disk full" if failing

      saved << execution.command
    end

    pending.add(run_line("!echo first"))
    assert_raises(TLRuby::Session::Error) { pending.flush }
    failing = false
    pending.add(run_line("!echo second"))
    pending.flush

    assert_equal ["echo first", "echo second"], saved
  end

  # ledger: REQ-SH-1 "실행 중에 Esc로 중단"
  def test_a_cancelled_command_ends_with_all_it_started
    signal = TLRuby::Agent::Cancel.new
    execution = run_line("!echo $$; sleep 30 & echo $!; echo ready; sleep 30", signal: signal) do |text|
      signal.abort! if text.include?("ready")
    end
    @runner.close
    pids = execution.output.lines.first(2).map(&:to_i)

    assert_equal [true, nil], [execution.cancelled, execution.exit_code]
    refute execution.to_h.key?("exitCode")
    assert_equal ["(cancelled)"], execution.notes
    assert said(execution.messages).first.end_with?("\n\n(command cancelled)")
    assert_equal [false, false], pids.map { |pid| alive?(pid) }
    refute_predicate @runner, :running?
  end

  def test_a_silent_command_can_be_cancelled
    signal = TLRuby::Agent::Cancel.new
    stopper = Thread.new do
      sleep patient(0.3)
      signal.abort!
    end
    execution = run_line("!sleep 30", signal: signal)
    stopper.join

    assert_equal [true, ""], [execution.cancelled, execution.output]
  end

  def test_one_command_runs_at_a_time
    signal = TLRuby::Agent::Cancel.new
    refused = nil
    run_line("!echo up; sleep 30", signal: signal) do |text|
      next unless text.include?("up") && !refused

      assert_predicate @runner, :running?
      refused = assert_raises(ShellLine::Error) { run_line("!true") }
      signal.abort!
    end

    assert_equal "A command is already running. Press Esc to stop it first.", refused.message
  end

  # ledger: REQ-SH-1 "명령 두 개를 잇달아 실행한 뒤 메시지를 보냄"
  def test_two_commands_reach_the_model_in_their_order_with_the_next_message
    path = File.join(@dir, "session.jsonl")
    store = TLRuby::Session::Store.new(cwd: @dir, path: path)
    pending = ShellLine::Pending.new { |execution| store.append(execution.entry) }
    %w[first second].each { |word| pending.add(run_line("!echo #{word}")) }
    pending.add(run_line("!!echo hidden"))
    pending.flush

    refute_path_exists path, "as in Pi, nothing is written before something is said"
    store.record(TLRuby::LLM::UserMessage.new(content: "what happened?"))

    assert_equal ["Ran `echo first`\n```\nfirst\n\n```", "Ran `echo second`\n```\nsecond\n\n```", "what happened?"],
                 said(store.messages.first(2)) + [store.messages.last.content]
    assert_equal ["echo first", "echo second", "echo hidden"],
                 File.readlines(path).filter_map { |line| JSON.parse(line).dig("message", "command") }
  end

  # ledger: REQ-SH-1 "bash가 없으면 이유를 알림"
  def test_says_why_when_bash_is_not_there
    with_shell(File.join(@dir, "no-bash")) do
      error = assert_raises(ShellLine::Error) { run_line("!ls") }

      assert_match(/\ACould not run the command: .*no-bash/, error.message)
    end
    refute_predicate @runner, :running?
    with_shell("sh") do
      execution = run_line("!echo fallback")

      assert_equal "fallback\n", execution.output
      assert_equal ["bash was not found, so the command ran with sh."], execution.notes
    end
  end

  def test_says_why_when_the_folder_is_gone
    runner = ShellLine::Runner.new(cwd: File.join(@dir, "gone"), tmp_dir: @tmp)
    error = assert_raises(ShellLine::Error) { run_line("!ls", runner: runner) }

    assert_equal "Working directory does not exist: #{File.join(@dir, "gone")}", error.message
  end

  def test_refuses_a_command_that_cannot_be_passed_to_a_program
    error = assert_raises(ShellLine::Error) { run_line("!echo a\0b") }

    assert_equal "The command holds a NUL byte, so it cannot be run.", error.message
  end

  # ledger: REQ-SH-1 "출력에 든 제어 문자"
  def test_takes_the_control_characters_out_of_what_is_kept_and_shown
    seen = []
    execution = run_line("!printf '\\033[31mred\\033[0m\\r\\nbell\\a nul\\000 del\\177 tab\\there\\n'") do |text|
      seen << text
    end

    assert_equal "red\nbell nul del\u007F tab\there\n", execution.output
    refute_match(/[[:cntrl:]&&[^\n\t]]/, seen.join + execution.shown)
    assert_includes execution.shown, "red\nbell nul del tab"
  end

  def test_takes_out_escape_sequences_that_arrive_in_pieces
    [[["\e[31mERROR: file.py:1\e[0", "m\n"], "ERROR: file.py:1\n"],
     [["before\e", "[32mafter\n"], "beforeafter\n"],
     [["a\e]0;window ", "title\e", "\\b\n"], "ab\n"],
     [["ok", "é".b[0]], "ok\uFFFD"],
     [["\e]#{"x" * 300}"], "]#{"x" * 300}"],
     [["한글".b[0, 4], "한글".b[4..]], "한글"]].each do |chunks, expected|
      output = ShellLine::Output.new(dir: @tmp, prefix: "clean")
      chunks.each { |chunk| output.append(chunk.b) }
      output.finish

      assert_equal expected, output.snapshot.content, chunks.inspect
    end
  end

  def test_escape_sequences_without_an_end_do_not_stop_the_screen
    output = ShellLine::Output.new(dir: @tmp, prefix: "clean")
    began = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    output.append(("\e]" * 32_768).b)
    output.append("done\n".b)
    output.finish

    assert_time(Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - began, :<, 1)
    assert output.snapshot.content.end_with?("done\n")
  end

  def test_shows_the_command_without_control_characters
    execution = run_line("!echo '\e[2Jx'")

    assert_equal "$ echo 'x'", execution.title
  end

  # ledger: REQ-SH-1 "API 키가 든 환경 변수는 화면에 드러내지 않음"
  def test_keys_read_from_files_are_not_in_the_environment_of_a_command
    home = File.join(@dir, "home")
    agent = File.join(home, ".tlruby", "agent")
    FileUtils.mkdir_p(agent)
    File.write(File.join(agent, "auth.json"), JSON.generate(anthropic: { type: "api_key", key: "sk-from-auth" }))
    File.write(File.join(agent, "models.json"), JSON.generate(providers: { openai: { apiKey: "sk-from-models" } }))
    own = ENV.to_h.slice("ANTHROPIC_API_KEY", "OPENAI_API_KEY")
    ENV.delete("ANTHROPIC_API_KEY")
    ENV.delete("OPENAI_API_KEY")
    config = TLRuby::Config.load(home: home, cwd: @dir, env: ENV)

    assert_equal %w[sk-from-auth sk-from-models],
                 [config.connection("anthropic").key, config.connection("openai").key]
    seen = []
    execution = run_line("!env") { |text| seen << text }
    everything = execution.output + seen.join + JSON.generate(execution.to_h)

    refute_includes everything, "sk-from-auth"
    refute_includes everything, "sk-from-models"
    # The environment the user started with does reach the command.
    assert_equal Bundler.original_env.fetch("HOME"), run_line("!printf %s \"$HOME\"").output
  ensure
    ENV.update(own) if own
  end

  # ledger: REQ-SH-1 "Pi가 남긴 bashExecution 기록을 엶"
  def test_opens_the_records_pi_wrote
    path = File.join(@dir, "pi.jsonl")
    File.write(path, WRITTEN_BY_PI)
    store = TLRuby::Session::Store.open(path, cwd: "/work", warnings: StringIO.new)

    assert_equal SAID_BY_PI, store.messages.map { |message| message.content.map(&:text).join }
    records = store.branch.filter_map { |entry| ShellLine::Execution.read(entry["message"]) }
    assert_equal %w[ls false sleep\ 9 yes big secret], records.map(&:command)
    assert_equal [[], ["(exit 1)", "(no output)"].sort, ["(cancelled)", "(no output)"].sort,
                  ["Output cut. Full output: /tmp/pi-bash-1.log"],
                  ["(exit 2)", "Output cut. Could not save the full output: ENOSPC"].sort, []],
                 records.map { |record| record.notes.sort }
    assert_equal [false, false, false, false, false, true], records.map(&:excluded)
    store.close
  end

  def test_writes_a_record_with_the_fields_pi_writes
    written = WRITTEN_BY_PI.lines.filter_map { |line| JSON.parse(line)["message"] }
    ran = run_line("!printf 'a\\nb\\n'").to_h
    pi = written.find { |message| message["command"] == "ls" }

    assert_equal pi.keys, ran.keys
    assert_equal pi.except("command", "timestamp"), ran.except("command", "timestamp")
    assert_in_delta Time.now.to_f * 1000, ran["timestamp"], 60_000
    assert_nil ShellLine::Execution.read({ "role" => "user", "content" => "hi" })
    assert_nil ShellLine::Execution.read(nil)
  end

  # ledger: REQ-SH-1 "긴 출력은 화면과 문맥에서 자르고 전체를 파일로 남김"
  def test_cuts_long_output_and_keeps_all_of_it_in_a_file
    first = "error: missing build dependency\n".ljust(64 * 1024, "x")
    last = "remaining build output\n".ljust(44 * 1024, "y")
    File.write(File.join(@dir, "first"), first)
    File.write(File.join(@dir, "last"), last)
    seen = []
    execution = run_line("!cat first; sleep 0.3; cat last") { |text| seen << text }

    # Whole lines of the end, as the bash tool keeps them: the last line is all
    # that fits. (Pi's test expects all of +last+ because its reader drops
    # whole chunks, which depends on how the output arrives.)
    assert_equal [true, last.lines.last], [execution.truncated, execution.output]
    assert_equal first + last, File.read(execution.full_output_path)
    assert_equal 0o600, File.stat(execution.full_output_path).mode & 0o777
    assert_includes said(execution.messages).first,
                    "[Output truncated. Full output: #{execution.full_output_path}]"
    assert_equal ["Output cut. Full output: #{execution.full_output_path}"], execution.notes
    assert_operator seen.map(&:bytesize).max, :<=, 50 * 1024
  end

  def test_cuts_output_by_lines_too
    execution = run_line("!seq 3000")

    assert_equal true, execution.truncated
    assert execution.output.end_with?("2999\n3000"), "as Pi cuts it, without the last break"
    assert_operator execution.output.count("\n"), :<=, 2000
    assert_equal (1..3000).map { |number| "#{number}\n" }.join, File.read(execution.full_output_path)
  end

  def test_keeps_the_whole_output_without_its_colours
    execution = run_line("!for n in $(seq 3000); do printf '\\033[32mok %s\\033[0m\\r\\n' $n; done")

    assert_equal (1..3000).map { |number| "ok #{number}\n" }.join, File.read(execution.full_output_path)
  end

  def test_colours_alone_do_not_count_as_long_output
    execution = run_line("!for n in $(seq 7000); do printf '\\033[31m\\033[0m'; done; echo done")

    assert_equal ["done\n", false, nil], [execution.output, execution.truncated, execution.full_output_path]
    assert_empty Dir.children(@tmp)
  end

  def test_says_when_the_whole_output_cannot_be_saved
    runner = ShellLine::Runner.new(cwd: @dir, tmp_dir: File.join(@dir, "no-such-folder"))
    execution = run_line("!seq 3000", runner: runner)

    assert_equal [true, nil], [execution.truncated, execution.full_output_path]
    assert_includes execution.full_output_error, "ENOENT"
    assert said(execution.messages).first.end_with?(
      "[Output truncated. Could not save the full output: #{execution.full_output_error}]"
    )
    assert_equal execution.full_output_error, execution.to_h["fullOutputError"]
    runner.close
  end

  # ledger: REQ-SH-1 "입력창이 셸 상태임을 표시"
  def test_tells_the_state_of_an_input_text
    { "!" => :shell, "!ls" => :shell, "  \n !ls" => :shell, "! " => :shell,
      "!!" => :private_shell, "!!ls" => :private_shell, "\n!!ls" => :private_shell,
      "" => nil, "ls" => nil, "ls !x" => nil, "a\n!ls" => nil, "\u{100000}!" => nil }.each do |text, state|
      found = ShellLine.state(text)
      state ? assert_equal(state, found, text.inspect) : assert_nil(found, text.inspect)
    end
    assert_equal :shell, ShellLine.state("!#{"x" * 1_000_000}")
    assert_equal "Shell", ShellLine.label(:shell)
    assert_equal "Shell, not sent to the model", ShellLine.label(:private_shell)
    assert_nil ShellLine.label(nil)
  end

  def test_stops_a_program_that_takes_over_the_screen_and_waits
    runner = ShellLine::Runner.new(cwd: @dir, tmp_dir: @tmp, stall: 0.3)
    execution = run_line("!echo before; printf '\\033[?10'; sleep 0.1; printf '49h'; sleep 30", runner: runner)

    assert_equal true, execution.cancelled
    assert_equal ["Stopped: this program takes over the whole screen, and ! runs without a terminal. " \
                  "Run it in another terminal.", "(cancelled)"], execution.notes
    runner.close
  end

  def test_leaves_a_program_that_gave_the_screen_back_or_is_still_writing
    runner = ShellLine::Runner.new(cwd: @dir, tmp_dir: @tmp, stall: 0.3)
    given_back = run_line("!printf '\\033[?1049h\\033[?1049l'; sleep 0.8; echo end", runner: runner)
    writing = run_line("!printf '\\033[?1049h'; for n in 1 2 3 4 5 6 7 8; do sleep 0.1; echo $n; done", runner: runner)

    assert_equal [false, "end\n"], [given_back.cancelled, given_back.output]
    assert_equal false, writing.cancelled
    runner.close
  end

  def test_says_that_no_password_can_be_typed
    hint = "If it asked for a password: ! runs without a terminal, so none can be typed. Run it in another terminal."
    failed = run_line("!sudo() { echo 'a terminal is required' >&2; return 1; }; sudo ls")
    fine = run_line("!sudo() { echo ok; }; sudo ls")
    other = run_line("!echo sudo; false")

    assert_equal [hint, "(exit 1)"], failed.notes
    refute_includes fine.notes, hint
    refute_includes other.notes, hint
  end

  private

  def with_shell(path)
    bash = TLRuby::Tools::Bash
    real = bash::SHELL
    bash.send(:remove_const, :SHELL)
    bash.const_set(:SHELL, path)
    yield
  ensure
    bash.send(:remove_const, :SHELL)
    bash.const_set(:SHELL, real)
  end
end

# A shell line typed into the running program.
class ShellLineScreenTest < Minitest::Test
  include TUISession

  # ledger: REQ-SH-1 "!!로 시작하는 명령"
  def test_a_line_that_starts_with_two_bangs_runs_in_the_shell_and_is_not_sent
    with_screen do |screen, server|
      ready(screen)
      screen.type("!!printf 'sh''ell-ran'")
      screen.key(:enter)
      screen.wait_until("the line neither ran nor was sent") do
        screen.text.include?("shell-ran") || !server.requests.empty?
      end

      assert_empty server.requests, "the shell line was sent to the model"
      screen.wait_for("shell-ran")
      shell(screen, "/usage")
      screen.wait_for("No tokens used yet.", "a shell line was counted")
      shell(screen, "/usage")
      screen.wait_for("No tokens used yet.", "a shell line was counted as use of the model")
    end
  end

  def shell(screen, text)
    screen.type(text)
    screen.key(:enter)
  end

  def test_esc_stops_a_running_command
    with_screen do |screen, server|
      ready(screen)
      shell(screen, "!sleep 30; echo wo''ke")
      screen.wait_for("esc to stop", "the running command was not said")
      screen.key(:esc)
      screen.wait_for("(cancelled)")

      refute_includes screen.text, "woke"
      assert_empty server.requests
    end
  end

  def test_a_second_command_is_refused_while_one_runs_and_stays_in_the_box
    with_screen do |screen, _server|
      ready(screen)
      shell(screen, "!sleep 30")
      screen.wait_for("esc to stop")
      shell(screen, "!echo second")
      screen.wait_for("A command is already running", "the second command was not refused")

      assert_equal ["!echo second"], screen.input_lines
      screen.key(:esc)
      screen.wait_for("(cancelled)")
    end
  end

  def test_a_command_during_a_run_runs_at_once_and_joins_the_conversation_after_the_turn
    with_screen(long_answer(80, pause: 0.05), says("ok")) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("word1", "the answer never began")
      shell(screen, "!printf 'mid''-run'")
      screen.wait_for("mid-run", "the command did not run at once")

      assert_equal 1, server.requests.size
      answered(screen, "the-end", within: 30)
      # A message typed while the run goes on would steer it, not follow it.
      screen.wait_gone("esc to interrupt")
      commands_done(screen)
      ask(screen, "next")
      answered(screen, "ok")
      told = server.requests.last.spoken.fetch("messages").map { _1.to_json }
      assert_equal %w[go word1 mid-run next], told.map { |message| message[/go|word1|mid-run|next/] }, told.inspect
    end
  end

  def test_a_command_that_outlasts_the_run_beside_it_still_shows_what_it_gave
    with_screen(long_answer(40, pause: 0.05)) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("word1", "the answer never began")
      shell(screen, "!sleep 4; printf 'late''-out'")
      answered(screen, "the-end", within: 30)

      screen.wait_for("late-out", "the result of the command was never shown")
    end
  end

  def test_shell_lines_are_shown_again_when_the_session_is_continued_and_not_after_new
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      with_screen(says("seen it"), says("ok"), home: home, project: project) do |screen, _server|
        ready(screen)
        shell(screen, "!printf 'pub''lic-out'")
        screen.wait_for("public-out")
        commands_done(screen)
        # What the command gave is answered at once.
        answered(screen, "seen it")
        shell(screen, "!!printf 'pri''vate-out'")
        screen.wait_for("private-out")
        commands_done(screen, 2)
        ask(screen, "what")
        answered(screen, "ok")
      end

      with_screen(args: ["-c"], home: home, project: project) do |screen, _server|
        ready(screen)
        screen.wait_for("private-out", "a line that was not sent is not shown again")

        assert_includes screen.text, "public-out"
        assert_includes screen.text, "$ printf"
        refute_includes screen.text, "Ran `printf"
        shell(screen, "/tree")
        screen.wait_for("[bash]: printf", "the tree does not list the shell lines")
        screen.key(:esc)
        # Typed before the tree has closed, a command would go into its search.
        screen.wait_gone("Session tree")
        shell(screen, "/rewind")
        screen.wait_for("Rewind turn")
        screen.key(:enter)
        screen.wait_until("the message did not come back") { screen.input_lines == ["what"] }
        assert_includes screen.text, "private-out", "a shell line before the rewound message is gone"
        screen.key(:ctrl_c)
        shell(screen, "/new")
        screen.wait_gone("private-out")
      end
    end
  end

  def test_the_settings_can_turn_the_joining_of_pasted_lines_off
    ScreenFolder.make do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
      File.write(File.join(home, ".tlruby", "agent", "settings.json"), JSON.generate({ joinPastedLines: false }))
      load = -> { TLRuby::Config.load(home: home, cwd: home, env: {}) }

      assert_equal false, load.call.join_pasted_lines
      File.write(File.join(home, ".tlruby", "agent", "settings.json"), JSON.generate({ joinPastedLines: "no" }))
      assert_equal true, load.call.join_pasted_lines
      assert_match(/joinPastedLines must be true or false/, load.call.notices.join)
    end
  end
end

# What the input box says of a shell line, on a screen.
class ShellBoxTest < Minitest::Test
  def typed(clocked, *keys)
    keys.each { |key| clocked.app.handle({ type: :key, key: key, modifiers: [], kind: :press }) }
    clocked.draw
  end

  # The colour of each rule of the input box.
  def rules(clocked)
    ruled = clocked.lines.each_index.select { |row| clocked.lines[row].start_with?("──") }
    ruled.last(2).map { |row| clocked.cell(0, row)[1] }
  end

  # ledger: REQ-SH-1 "입력창이 셸 상태임을 표시"
  def test_the_box_says_and_colours_that_it_holds_a_shell_line
    clocked = ClockedApp.new(ClockedApp::TRUECOLOR.merge("COLORFGBG" => "15;0"))
    typed(clocked, "!")

    assert_equal ["#EC7E98", "#EC7E98"], rules(clocked)
    assert_includes clocked.lines.last, "Shell"
    assert_equal "#FCE6EC", clocked.cells_of("!").first[1]
    typed(clocked, "!")
    assert_equal ["#CE8498", "#CE8498"], rules(clocked)
    assert_includes clocked.lines.last, "Shell, not sent to the model"
    typed(clocked, :backspace, :backspace)
    refute_includes clocked.lines.last, "Shell"
    refute_includes rules(clocked), "#EC7E98"
  end

  def test_esc_clears_a_shell_line_that_is_not_running
    clocked = ClockedApp.new
    typed(clocked, "!", "l", "s")
    typed(clocked, :esc)

    refute_includes clocked.lines.last, "Shell"
    assert_nil clocked.row_of("!ls")
  end
end
