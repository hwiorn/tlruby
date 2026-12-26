# frozen_string_literal: true

# Cases ported from Pi's bash tests (packages/coding-agent/test/tools.test.ts and
# suite/regressions at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc.

require "test_helper"
require "rbconfig"
require "async"
require "support/tool_pipeline"
require "tlruby/tools/bash"

class BashTest < Minitest::Test
  include ToolPipeline

  ROOT = File.dirname(__dir__, 2)

  def setup
    @dir = Dir.mktmpdir("tlruby-bash")
    @started = []
  end

  def teardown
    # A test that failed may have left a process behind; only its own are ended.
    @started.each { |pid| Process.kill(:KILL, pid) if alive?(pid) }
    FileUtils.remove_entry(@dir)
  end

  def bash(cwd: @dir, tmp_dir: @dir) = TLRuby::Tools::Bash.new(cwd: cwd, tmp_dir: tmp_dir)

  def run_command(command, timeout: nil, signal: nil, tool: bash, &on_partial)
    arguments = { "command" => command }
    arguments["timeout"] = timeout if timeout
    pipeline = TLRuby::Tools::Pipeline.new(Registry.new([tool]))
    call_tool(pipeline, "bash", arguments, signal: signal, &on_partial)
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def wait_until(seconds = 10)
    deadline = now + patient(seconds)
    until yield
      flunk "nothing happened within #{seconds} s" if now > deadline
      sleep 0.01
    end
  end

  def alive?(pid)
    stat = File.read("/proc/#{pid}/stat")
    stat[(stat.rindex(")") + 2)] != "Z"
  rescue Errno::ENOENT, Errno::ESRCH
    false
  end

  # The process ids a command wrote, once it has written +count+ of them.
  def started_pids(count, file = "pids")
    path = File.join(@dir, file)
    wait_until { File.exist?(path) && File.read(path).count("\n") >= count }
    pids = File.readlines(path).map(&:to_i)
    @started.concat(pids)
    pids
  end

  def assert_no_child_left
    assert_raises(Errno::ECHILD) { Process.wait2(-1, Process::WNOHANG) }
  end

  def test_runs_a_command_and_returns_its_output
    result = run_command("echo 'test output'")

    assert_equal ["test output\n", false, {}], [text_of(result), result.is_error, result.details]
  end

  def test_runs_in_the_working_directory_with_standard_input_closed
    result = run_command("pwd; cat; echo end")

    assert_equal "#{File.realpath(@dir)}\nend\n", text_of(result)
  end

  def test_merges_standard_error_into_the_output_in_the_order_written
    result = run_command("echo one; echo two >&2; echo three")

    assert_equal "one\ntwo\nthree\n", text_of(result)
  end

  def test_reports_that_a_silent_command_had_no_output
    result = run_command("true")

    assert_equal ["(no output)", false], [text_of(result), result.is_error]
  end

  def test_a_non_zero_exit_is_an_error_naming_the_code
    result = run_command("echo out; exit 3")

    assert_equal ["out\n\n\nCommand exited with code 3", true], [text_of(result), result.is_error]
    assert_equal "(no output)\n\nCommand exited with code 1", text_of(run_command("false"))
  end

  def test_a_command_killed_by_a_signal_reports_128_plus_its_number
    { "KILL" => 137, "TERM" => 143 }.each do |signal, code|
      result = run_command("printf 'before-kill\\n'; kill -#{signal} $$")

      assert_equal ["before-kill\n\n\nCommand exited with code #{code}", true], [text_of(result), result.is_error]
    end
  end

  def test_a_command_over_a_one_second_timeout_is_killed
    before = now
    result = run_command("echo $$ > pids; echo partial; sleep 30", timeout: 1)
    elapsed = now - before

    assert_equal ["partial\n\n\nCommand timed out after 1 seconds", true], [text_of(result), result.is_error]
    assert_operator elapsed, :>=, 1.0
    assert_time(elapsed, :<=, 2.5)
    refute alive?(started_pids(1).first)
    assert_no_child_left
  end

  def test_a_fractional_timeout_is_named_as_written
    assert_equal "Command timed out after 0.2 seconds", text_of(run_command("sleep 30", timeout: 0.2))
  end

  def test_refuses_a_timeout_that_is_not_a_positive_number
    [0, -1].each do |timeout|
      result = run_command("touch ran", timeout: timeout)

      assert_equal ["Invalid timeout: must be a finite number of seconds", true], [text_of(result), result.is_error]
    end
    result = run_command("touch ran", timeout: 2_147_484)

    assert_equal "Invalid timeout: maximum is 2147483.647 seconds", text_of(result)
    refute_path_exists File.join(@dir, "ran")
  end

  def test_says_when_the_working_directory_does_not_exist
    result = run_command("echo test", tool: bash(cwd: "/nonexistent/tlruby-12345"))

    assert_equal ["Working directory does not exist: /nonexistent/tlruby-12345\nCannot execute bash commands.", true],
                 [text_of(result), result.is_error]
  end

  def test_an_already_cancelled_call_starts_nothing
    result = run_command("touch ran", signal: Flag.new(true))

    assert_equal ["Operation aborted", true], [text_of(result), result.is_error]
    assert_equal "Command aborted",
                 assert_raises(RuntimeError) { bash.execute({ "command" => "touch ran" }, signal: Flag.new(true)) }.message
    refute_path_exists File.join(@dir, "ran")
  end

  # A cancel that the thread that reads the command sees once +file+ is
  # written, and not before: nothing has been read by then. The test's own
  # thread, which looks before the command is started, sees none.
  def cancelled_once_written(file)
    test = Thread.current
    signal = Object.new
    signal.define_singleton_method(:aborted?) do
      next false if Thread.current == test

      sleep 0.001 until File.exist?(file) && File.read(file).end_with?("\n")
      true
    end
    signal
  end

  def test_what_a_command_wrote_before_it_was_cancelled_is_in_the_result
    signal = cancelled_once_written(File.join(@dir, "pids"))
    result = run_command("echo started; echo $$ > pids; sleep 30", signal: signal)

    assert_equal ["started\n\n\nCommand aborted", true], [text_of(result), result.is_error]
    wait_until(2) { !alive?(started_pids(1).first) }
  end

  def test_a_command_that_keeps_writing_does_not_hold_its_cancel
    # The empty line waits in the pipe by the time the file is written.
    command = "echo; echo $$ > pids; exec yes"
    group = TLRuby::Tools::ProcessGroup.new([TLRuby::Tools::Bash::SHELL, "-c", command], cwd: @dir)
    started_pids(1)
    taken = 0
    paused = 0.0
    before = now
    ending = group.follow(nil, -> { true }) do |chunk|
      taken += chunk.to_s.bytesize
      flunk "what a command keeps writing is read without end" if taken > 8 * 1024 * 1024
      # Long enough for the command to fill the pipe again.
      from = now
      sleep 0.005
      paused += now - from
    end
    held = now - before - paused

    assert_equal :aborted, ending
    assert_includes 1..(TLRuby::Tools::ProcessGroup::DRAIN_BYTES + TLRuby::Tools::ProcessGroup::READ_BYTES), taken
    assert_time(held, :<, 0.1)
  ensure
    group&.close
  end

  # As `bundle exec tlruby` in this project: what Bundler puts into the
  # environment for tlruby must not reach the commands the model runs, or their
  # own `bundle exec` takes tlruby's Gemfile.
  def test_a_command_of_a_bundled_tlruby_gets_the_environment_as_it_was
    script = <<~RUBY
      require "tlruby/tools/bash"
      tool = TLRuby::Tools::Bash.new(cwd: ARGV.fetch(0), tmp_dir: ARGV.fetch(0))
      command = %q(printf '%s|' "${BUNDLE_GEMFILE-unset}" "${BUNDLE_BIN_PATH-unset}" "${RUBYOPT-unset}" "$MARKER")
      puts tool.execute({ "command" => command }, signal: nil).content.fetch(0).text
    RUBY
    env = ProjectCopy::ENVIRONMENT.merge("MARKER" => "kept")
    out, status = Open3.capture2e(env, "bundle", "exec", RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", script,
                                  @dir, chdir: ROOT, unsetenv_others: true)

    assert_predicate status, :success?, out
    assert_equal "unset|unset|#{env["RUBYOPT"]}|kept|\n", out
  end

  def test_cancelling_kills_the_whole_process_group
    signal = Flag.new(false)
    canceller = Thread.new do
      started_pids(2)
      signal.aborted = true
    end
    result = run_command("echo $$ >> pids; sleep 30 & echo $! >> pids; echo waiting; wait", signal: signal)
    canceller.join

    assert_equal ["waiting\n\n\nCommand aborted", true], [text_of(result), result.is_error]
    pids = started_pids(2)
    wait_until(2) { pids.none? { |pid| alive?(pid) } }
    assert_no_child_left
  end

  def test_stopping_the_task_kills_the_whole_process_group
    Sync do
      task = Async { run_command("echo $$ >> pids; sleep 30 & echo $! >> pids; wait") }
      # Read in a thread: a file read in the reactor makes Ruby warn.
      Thread.new { started_pids(2) }.join
      task.stop
      task.wait
    end

    pids = started_pids(2)
    wait_until(2) { pids.none? { |pid| alive?(pid) } }
    assert_no_child_left
  end

  def test_children_that_ignore_term_are_killed
    signal = Flag.new(false)
    canceller = Thread.new do
      started_pids(2)
      sleep patient(0.1)
      signal.aborted = true
    end
    before = now
    run_command("echo $$ >> pids; bash -c 'trap \"\" TERM; echo $$ >> pids; while :; do sleep 0.05; done' & wait",
                signal: signal)
    canceller.join

    assert_operator now - before, :<, patient(5)
    pids = started_pids(2)
    wait_until(2) { pids.none? { |pid| alive?(pid) } }
    assert_no_child_left
  end

  def test_a_shell_that_ignores_term_is_killed_at_the_timeout
    limit = patient(0.3)
    result = run_command("trap '' TERM; echo $$ > pids; while :; do sleep 0.05; done", timeout: limit)

    assert_equal "Command timed out after #{limit} seconds", text_of(result)
    refute alive?(started_pids(1).first)
    assert_no_child_left
  end

  def test_a_quiet_background_child_does_not_hold_the_tool
    before = now
    result = run_command("sleep 30 & echo $! > pids; echo done")

    assert_equal ["done\n", false], [text_of(result), result.is_error]
    assert_operator now - before, :<, patient(2)
    # As in Pi, a child left running on purpose is not ended.
    assert alive?(started_pids(1).first)
  end

  def test_a_background_child_that_keeps_writing_runs_into_the_timeout
    limit = patient(0.5)
    result = run_command("(echo $BASHPID > pids; while :; do echo tick; sleep 0.02; done) & echo started", timeout: limit)

    assert_match(/Command timed out after #{Regexp.escape(limit.to_s)} seconds\. The shell exited with code 0 after [\d.]+ seconds, but background processes it started kept writing output until the timeout\.\z/,
                 text_of(result))
    pid = started_pids(1).first
    wait_until(2) { !alive?(pid) }
  end

  def full_output_path(result) = result.details.fetch(:fullOutputPath)

  def test_keeps_the_last_2000_lines_and_saves_the_full_output
    result = run_command("for i in $(seq -f '%04g' 1 4000); do echo line-$i; done")
    path = full_output_path(result)
    text = text_of(result)

    assert_equal [4000, 2000], result.details.fetch(:truncation).values_at(:totalLines, :outputLines)
    assert text.start_with?("line-2001\n")
    assert text.end_with?("line-4000\n\n[Showing lines 2001-4000 of 4000. Full output: #{path}]"), text[-200..]
    assert_equal (1..4000).map { |i| format("line-%04d\n", i) }.join, File.read(path)
    assert_equal 0o600, File.stat(path).mode & 0o777
    assert_match(%r{\A#{Regexp.escape(@dir)}/tlruby-bash-\h{16}\.log\z}, path)
  end

  def test_output_files_go_to_the_system_temporary_directory_by_default
    result = run_command("seq 1 2001", tool: TLRuby::Tools::Bash.new(cwd: @dir))
    path = full_output_path(result)

    assert_equal Dir.tmpdir, File.dirname(path)
    File.delete(path)
  end

  def test_keeps_the_last_50_kilobytes_of_whole_lines
    result = run_command("for i in $(seq 1 100); do printf '%01000d\\n' $i; done")
    text = text_of(result)

    assert text.end_with?("[Showing lines 50-100 of 100 (50.0KB limit). Full output: #{full_output_path(result)}]"),
           text[-200..]
    assert text.start_with?(format("%01000d\n", 50))
  end

  def test_shows_the_end_of_an_over_long_last_line
    result = run_command("echo first line; head -c 219000 /dev/zero | tr '\\0' y; echo -n END")
    path = full_output_path(result)

    assert result.details.fetch(:truncation).fetch(:lastLinePartial)
    assert text_of(result).end_with?("yyyyEND\n\n[Showing last 50.0KB of line 2 (line is 213.9KB). Full output: #{path}]")
  end

  def test_shows_the_end_of_an_over_long_line_followed_by_a_blank_line
    result = run_command("echo first line; head -c 60000 /dev/zero | tr '\\0' y; printf 'END\\n\\n'")

    assert_match(/\Ay+END\n/, text_of(result))
    assert_match(/\[Showing last 50\.0KB of line 2 /, text_of(result))
  end

  def test_decodes_characters_split_across_reads
    result = run_command("printf '\\xe2\\x82'; sleep 0.1; printf '\\xac\\n'")

    assert_equal "€\n", text_of(result)
  end

  def test_passes_control_characters_through_and_replaces_invalid_utf8
    result = run_command("printf '\\033[31mred\\033[0m\\a\\r\\n\\0\\xff\\xfe|\\xe2\\x82'")

    assert_equal "\e[31mred\e[0m\a\r\n\u0000\uFFFD\uFFFD|\uFFFD", text_of(result)
    assert_equal text_of(result), JSON.parse(JSON.generate(text_of(result)))
  end

  def test_says_why_the_full_output_could_not_be_saved
    missing = File.join(@dir, "no-such-directory")
    result = run_command("seq 1 3000", tool: bash(tmp_dir: missing))

    refute result.is_error
    assert_match(/\[Showing lines 1001-3000 of 3000\. Could not save the full output: ENOENT: No such file or directory, open '#{Regexp.escape(missing)}\/tlruby-bash-\h+\.log'\]\z/,
                 text_of(result))
    assert_match(/\AENOENT: /, result.details.fetch(:fullOutputError))
    refute result.details.key?(:fullOutputPath)
  end

  def test_a_full_disk_while_saving_is_reported_and_leaves_no_partial_file
    script = <<~RUBY
      require "tlruby/tools/bash"
      Signal.trap("XFSZ", "IGNORE")
      bash = TLRuby::Tools::Bash.new(cwd: ARGV[0], tmp_dir: ARGV[0])
      result = bash.execute({ "command" => "seq 1 100000" }, signal: nil)
      puts result.content.first.text[-200..]
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", script, @dir,
                                     rlimit_fsize: 8192)

    assert status.success?, output
    assert_match(/Could not save the full output: EFBIG: /, output)
    assert_empty Dir[File.join(@dir, "*.log")]
  end

  def test_memory_stays_flat_over_100_megabytes_of_output
    script = <<~'RUBY'
      require "tlruby/tools/bash"
      def peak = File.read("/proc/self/status")[/VmHWM:\s+(\d+)/, 1].to_i
      bash = TLRuby::Tools::Bash.new(cwd: ARGV[0], tmp_dir: ARGV[0])
      # A first, truncated run loads everything the measured one needs.
      bash.execute({ "command" => "seq 1 200000" }, signal: nil)
      before = peak
      command = "yes #{"a" * 99} | head -c 100000000"
      result = bash.execute({ "command" => command }, signal: nil) { |_partial| }
      puts peak - before, File.size(result.details.fetch(:fullOutputPath))
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", script, @dir)

    assert status.success?, output
    grown_kilobytes, saved_bytes = output.split.map(&:to_i)
    assert_equal 100_000_000, saved_bytes
    assert_operator grown_kilobytes, :<, 40_000
  end

  def test_output_is_shown_while_the_command_runs
    partials = []
    result = run_command("echo first; sleep #{patient(1)}; echo second") { |partial| partials << [now, text_of(partial), partial] }
    finished = now

    assert_empty partials.first.last.content
    seen = partials.find { |_, text, _| text == "first\n" }
    assert seen, partials.map { |_, text, _| text }.inspect
    assert_operator finished - seen.first, :>, 0.7
    assert_equal ["first\nsecond\n", "first\nsecond\n"], [partials.last[1], text_of(result)]
  end

  def test_a_chatty_command_sends_few_updates
    updates = 0
    result = run_command("for i in $(seq 1 5000); do echo line $i; done") { updates += 1 }

    assert_time(updates, :<, 25)
    assert text_of(result).include?("line 5000")
  end

  def test_truncated_updates_name_the_full_output_file
    partials = []
    result = run_command("seq 1 3000; sleep 0.3") { |partial| partials << partial }

    assert_equal full_output_path(result), partials.last.details.fetch(:fullOutputPath)
    assert partials.last.details.fetch(:truncation).fetch(:truncated)
  end

  def test_a_truncated_timeout_names_the_full_output_file
    limit = patient(0.5)
    result = run_command("seq 1 3000; sleep 30", timeout: limit)

    note = /\[Showing lines 1001-3000 of 3000\. Full output: ([^\]]+)\]\n\nCommand timed out after #{limit} seconds\z/
    path = text_of(result)[note, 1]
    assert path, text_of(result)[-300..]
    assert File.read(path).end_with?("2999\n3000\n")
  end

  def test_runs_beside_file_changes_as_in_pi
    assert_nil bash.changed_path({ "command" => "echo" })
  end

  def test_describes_itself_as_pi_does
    assert_equal "bash", bash.name
    assert_equal "Execute a bash command in the current working directory. Returns stdout and stderr. " \
                 "Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, " \
                 "full output is saved to a temp file. Optionally provide a timeout in seconds.", bash.description
    assert_equal ["command"], bash.parameters.fetch("required")
    assert_equal "Timeout in seconds (optional, no default timeout)",
                 bash.parameters.dig("properties", "timeout", "description")
  end
end
