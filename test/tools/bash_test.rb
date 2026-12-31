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

  def test_a_tool_without_a_job_owner_does_not_run_background_requests_in_the_foreground
    pipeline = TLRuby::Tools::Pipeline.new(Registry.new([bash]))
    [true, "true", 1, nil].each do |value|
      arguments = { "command" => "echo ran > marker", "background" => value }
      result = call_tool(pipeline, "bash", arguments)

      refute_path_exists File.join(@dir, "marker"), value.inspect
      assert result.is_error, value.inspect
      assert_match(/background commands are disabled/i, text_of(result))
    end
    assert_empty Dir.children(@dir)

    result = call_tool(pipeline, "bash", { "command" => "echo still-here", "background" => false })
    refute result.is_error
    assert_equal "still-here", text_of(result).chomp
  end

  def test_a_sandbox_alone_cannot_authorize_or_coerce_background_requests
    sandbox = TLRuby::Tools::Sandbox.new(cwd: @dir)
    tool = TLRuby::Tools::Bash.new(cwd: @dir, tmp_dir: @dir, sandbox: sandbox)
    pipeline = TLRuby::Tools::Pipeline.new(Registry.new([tool]))
    [nil, "false", 0, true].each do |value|
      result = call_tool(pipeline, "bash", { "command" => "echo ran > marker", "background" => value })
      assert result.is_error, value.inspect
      assert_match(/background commands are disabled/i, text_of(result))
      refute_path_exists File.join(@dir, "marker")
    end
  ensure
    tool&.close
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

  def test_the_deadline_includes_time_running_before_the_launcher_returns
    delayed = Class.new(TLRuby::Tools::ProcessGroup) do
      private

      def start(...)
        super.tap { @elapsed = 31 }
      end

      def now = super + (@elapsed || 0)
    end
    group = delayed.new(["sleep", "3"], cwd: @dir)
    reads = 0
    ending = group.follow(30.0, -> { reads.positive? }) { reads += 1 }

    assert_equal :timed_out, ending
  ensure
    group&.close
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

  def test_passes_session_id_into_child_environment
    explicit = TLRuby::Tools::Bash.new(cwd: @dir, tmp_dir: @dir, session_id: "sess-explicit")
    result = run_command('printf %s "$TLRUBY_SESSION_ID"', tool: explicit)
    assert_equal "sess-explicit", result.content.first.text

    previous = Thread.current[:tlruby_session_id]
    Thread.current[:tlruby_session_id] = "sess-fiber"
    result = run_command('printf %s "$TLRUBY_SESSION_ID"', tool: bash)
    assert_equal "sess-fiber", result.content.first.text
  ensure
    Thread.current[:tlruby_session_id] = previous
  end

  def test_unsandboxed_background_allowed_only_when_opt_in_env_is_set
    saved = ENV["TLRUBY_UNSANDBOXED_BACKGROUND"]
    ENV.delete("TLRUBY_UNSANDBOXED_BACKGROUND")
    refute bash.send(:unsandboxed_background_allowed?)
    ENV["TLRUBY_UNSANDBOXED_BACKGROUND"] = "1"
    assert bash.send(:unsandboxed_background_allowed?)
    ENV["TLRUBY_UNSANDBOXED_BACKGROUND"] = "0"
    refute bash.send(:unsandboxed_background_allowed?)
  ensure
    saved.nil? ? ENV.delete("TLRUBY_UNSANDBOXED_BACKGROUND") : ENV["TLRUBY_UNSANDBOXED_BACKGROUND"] = saved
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

  # For a script of its own: it ends itself if it hangs, and once it names a
  # number in $withheld, only the harmless signal 0 is still delivered to it.
  # What else was aimed there is noted instead, so a number that may be anyone's
  # by then is never signalled.
  OWNERSHIP_PRELUDE = <<~'RUBY'
    require "json"
    require "tlruby/tools/bash"
    LIMIT = Float(ARGV[1])
    Thread.new do
      sleep(LIMIT)
      warn "the script overran #{LIMIT} s"
      exit!(3)
    end
    $withheld = nil
    $reached = []
    Process.singleton_class.prepend(Module.new do
      def kill(name, *ids)
        return super if name == 0 || ids.none? { |id| id.abs == $withheld }

        $reached << "#{name} #{ids.join(" ")}"
        raise Errno::ESRCH
      end
    end)
    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def settle(seconds)
      deadline = now + seconds
      sleep(0.01) while yield && now < deadline
    end
    def group_there?(pgid)
      Process.kill(0, -pgid)
      true
    rescue Errno::ESRCH
      false
    # macOS says this of a group of which only a zombie is left.
    rescue Errno::EPERM
      true
    end
    def child_left?
      Process.wait2(-1, Process::WNOHANG)
      true
    rescue Errno::ECHILD
      false
    end
    def command(text)
      TLRuby::Tools::ProcessGroup.new([TLRuby::Tools::Bash::SHELL, "-c", text], cwd: ARGV[0])
    end
  RUBY

  def ownership_report(body, *arguments)
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", OWNERSHIP_PRELUDE + body,
                                     @dir, patient(20).to_s, *arguments)
    assert status.success?, output
    JSON.parse(output.lines.last)
  end

  # While the output handler is held after the command has ended, either the
  # group's number stays taken, so it cannot become another's, or no teardown
  # aims at it any more.
  def test_a_held_output_handler_never_leaves_a_freed_group_number_to_be_signalled
    body = <<~'RUBY'
      def state(pid) = `ps -o stat= -p #{pid}`.strip
      abort "ps cannot report a process" if state(Process.pid).empty?

      group = command("echo $$ > pgid; echo out")
      output = +""
      pgid = nil
      outcome = group.follow(nil, -> { false }) do |chunk|
        next unless chunk

        output << chunk
        next if pgid

        pgid = Integer(File.read(File.join(ARGV[0], "pgid")))
        settle(LIMIT / 4) { !state(pgid).empty? && !state(pgid).start_with?("Z") }
        abort "the command did not end" unless state(pgid).empty? || state(pgid).start_with?("Z")
        # Time for whoever reaps it unasked to do so.
        settle(0.5) { !state(pgid).empty? }
        next if group_there?(pgid)

        $withheld = pgid
        ARGV[2] == "close" ? group.close : TLRuby::Tools::ProcessGroup.end_owned
        puts JSON.generate(witness: false, reached: $reached)
        $stdout.flush
        exit!(0)
      end
      group.close
      settle(2) { group_there?(pgid) }
      settle(2) { child_left? }
      puts JSON.generate(witness: true, outcome: outcome, success: group.status.success?, output: output,
                         group_left: group_there?(pgid), child_left: child_left?)
    RUBY

    reports = %w[end_owned close].to_h { |teardown| [teardown, ownership_report(body, teardown)] }
    pinned, freed = reports.partition { |_, report| report.fetch("witness") }.map(&:to_h)

    assert_empty freed.transform_values { |report| report.fetch("reached") }.reject { |_, reached| reached.empty? },
                 "a teardown signalled a group number that was free for reuse"
    pinned.each_value do |report|
      assert_equal ["exited", true, "out\n"], report.values_at("outcome", "success", "output")
      assert_equal [false, false], report.values_at("group_left", "child_left"), "the pin was not released"
    end
  end

  # A command that was launched but could not be taken over must be ended. The
  # failure is the one Process.detach meets when no thread can be started; an
  # implementation that does not depend on it has to run the command normally.
  # It ignores TERM and lives for a bounded time. Once it sees the release
  # marker, which is made only after its owner has left, it writes the late one.
  LASTING_DESCENDANT = <<~'RUBY'
    Signal.trap("TERM", "IGNORE")
    File.write("descendant", "#{Process.pid}\n#{Process.getpgrp}\n")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 8
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      File.write("late", "late\n", mode: "a") if File.exist?("release")
      sleep(0.01)
    end
  RUBY

  # The leader of the command. It starts the descendant in its own group, which
  # either closes what it was not given or inherits it, and keeps waiting.
  WAITING_LEADER = <<~'RUBY'
    require "rbconfig"
    File.write("leader", "#{Process.pid}\n#{Process.getpgrp}\n")
    Process.spawn(RbConfig.ruby, "--disable-gems", "descendant.rb", close_others: ARGV[0] == "closing",
                  in: File::NULL, out: File::NULL, err: File::NULL)
    sleep(8)
  RUBY

  # An owner that ends what it owns and leaves as the terminal watchdog does,
  # with or without another thread following and closing the command meanwhile.
  EMERGENCY_OWNER = <<~'RUBY'
    require "rbconfig"
    require "shellwords"
    Dir.chdir(ARGV[0])
    group = command("exec #{Shellwords.escape(RbConfig.ruby)} --disable-gems leader.rb #{ARGV[2]}")
    following = false
    follower = nil
    if ARGV[3] == "followed"
      follower = Thread.new do
        group.follow(10, -> { !(following = true) }) { nil }
        group.close
      end
    end
    settle(10) { !(File.exist?("descendant") && File.read("descendant").count("\n") == 2) }
    settle(10) { follower && !following }
    limits = nil
    exhausted = false
    begin
      if ARGV[4] == "exhausted"
        limits = Process.getrlimit(:NOFILE)
        Process.setrlimit(:NOFILE, 3, limits.last)
        begin
          $stderr.dup.close
        rescue SystemCallError
          # Linux says EINVAL here, others EMFILE.
          exhausted = true
        end
      end
      asked = now
      TLRuby::Tools::ProcessGroup.end_owned
      seconds = now - asked
    ensure
      Process.setrlimit(:NOFILE, *limits) if limits
    end
    follower&.join(LIMIT / 4)
    File.write("ended", JSON.generate("seconds" => seconds, "follower_done" => follower && !follower.alive?,
                                      "exhausted" => exhausted, "owned" => TLRuby::Tools::ProcessGroup::OWNED.size))
    exit!(1)
  RUBY

  # Holds a thread that asks for it at its next call of one IO method, until it
  # is let go, so that two threads meet in a known order. A hold nobody lets go
  # of never makes the call: it is recorded and the thread ends.
  HELD_CALLS = <<~'RUBY'
    $expired = []
    IO.prepend(Module.new do
      %i[read gets write_nonblock].each do |name|
        define_method(name) do |*arguments, **options, &block|
          held, arrived, go = Thread.current[:held]
          if held == name
            Thread.current[:held] = nil
            arrived << self
            unless go.pop(timeout: LIMIT / 4)
              $expired << name
              Thread.exit
            end
          end
          super(*arguments, **options, &block)
        end
      end
    end)
  RUBY

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_stops_a_descendant_that_closed_what_it_was_not_given
    assert_nothing_written_after_the_owner_left("closing", "alone")
  end

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_stops_a_descendant_that_inherited_everything
    assert_nothing_written_after_the_owner_left("inheriting", "alone")
  end

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_stops_a_command_that_is_followed_and_closed_meanwhile
    assert_nothing_written_after_the_owner_left("inheriting", "followed")
  end

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_stops_a_followed_command_when_no_descriptor_is_left
    ended = assert_nothing_written_after_the_owner_left("closing", "followed", "exhausted")

    assert_equal [true, true, 0], ended.values_at("exhausted", "follower_done", "owned"), ended.to_s
  end

  # The launch fails while an emergency exit already holds what it needs to end
  # it. Once the launch is rolled back its number is free, so nothing may be
  # aimed at it. The signal is withheld from then on and only recorded.
  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_never_signals_a_launch_that_was_rolled_back_meanwhile
    body = <<~'RUBY'
      Process.singleton_class.prepend(Module.new do
        def _fork
          pid = super
          $launched = pid if pid.positive?
          pid
        end
      end)
      at_status, read_status, at_order, send_order = Array.new(4) { Thread::Queue.new }

      launcher = Thread.new do
        Thread.current[:held] = [:read, at_status, read_status]
        TLRuby::Tools::ProcessGroup.new([File.join(ARGV[0], "missing")], cwd: ARGV[0])
        "started"
      rescue SystemCallError => error
        error.class.name
      end
      published = !at_status.pop(timeout: LIMIT / 4).nil?
      emergency = Thread.new do
        Thread.current[:held] = [:write_nonblock, at_order, send_order]
        TLRuby::Tools::ProcessGroup.end_owned
      end
      settle(LIMIT / 4) { at_order.empty? && emergency.alive? }
      captured = !at_order.empty?
      read_status << true
      outcome = launcher.join(LIMIT / 4)&.value
      reaped = begin
        Process.wait2($launched, Process::WNOHANG)
        false
      rescue Errno::ECHILD
        true
      end
      owned = TLRuby::Tools::ProcessGroup::OWNED.size

      $withheld = $launched
      send_order << true
      ended = !emergency.join(LIMIT / 4).nil?
      puts JSON.generate(published: published, captured: captured, outcome: outcome, reaped: reaped, owned: owned,
                         ended: ended, reached: $reached)
      $stdout.flush
      exit!(0)
    RUBY

    report = ownership_report(HELD_CALLS + body)

    assert_equal({ "published" => true, "captured" => true, "outcome" => "Errno::ENOENT", "reaped" => true,
                   "owned" => 0, "ended" => true, "reached" => [] }, report)
  end

  # One launch is held at the call named by the first argument while the
  # emergency exit runs from start to end. "read" is the wait for the command to
  # start, after it was let go; "gets" is the read of the guard's id, before.
  ADOPTION_UNDER_EMERGENCY = <<~'RUBY'
    Process.singleton_class.prepend(Module.new do
      def _fork
        pid = super
        $launched = pid if pid.positive?
        pid
      end
    end)
    stage = ARGV[2].to_sym
    at_hold, go_on = Array.new(2) { Thread::Queue.new }
    ready = File.join(ARGV[0], "ready")
    ran = -> { File.exist?(ready) && File.read(ready).end_with?("\n") }

    launcher = Thread.new do
      Thread.current[:held] = [stage, at_hold, go_on]
      group = command("trap '' TERM; echo $$ > ready; sleep 4")
      group.follow(LIMIT / 4, -> { false }) { nil }
      group.close
      # The group is reaped now, so its number is no longer ours to signal.
      $withheld = $launched
      group.close
      "adopted"
    rescue StandardError => error
      error.class.name
    end
    held = at_hold.pop(timeout: LIMIT / 4)
    # Before go, the guard's id must be waiting to be read; after it, the command must run.
    reached_point = if stage == :gets
      !held&.wait_readable(LIMIT / 8).nil?
    else
      settle(LIMIT / 8) { !ran.call }
      ran.call
    end

    asked = now
    TLRuby::Tools::ProcessGroup.end_owned
    seconds = now - asked
    overlapped = launcher.alive? && go_on.num_waiting == 1
    go_on << true
    finished = !launcher.join(LIMIT / 4).nil?
    settle(1) { group_there?($launched) }
    $withheld = $launched
    TLRuby::Tools::ProcessGroup.end_owned
    puts JSON.generate(reached_point: reached_point, overlapped: overlapped, expired: $expired, ran: ran.call,
                       finished: finished, outcome: finished ? launcher.value : nil,
                       owned: TLRuby::Tools::ProcessGroup::OWNED.size, group_left: group_there?($launched),
                       child_left: child_left?, reached: $reached, seconds: seconds)
    $stdout.flush
    exit!(0)
  RUBY

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_during_adoption_leaves_the_launch_able_to_finish
    assert_adoption_survives_an_emergency_exit("read", ran: true)
  end

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_before_the_command_is_let_go_never_runs_it
    assert_adoption_survives_an_emergency_exit("gets", ran: false)
  end

  def assert_adoption_survives_an_emergency_exit(held_at, ran:)
    report = ownership_report(HELD_CALLS + ADOPTION_UNDER_EMERGENCY, held_at)

    assert_equal({ "reached_point" => true, "overlapped" => true, "expired" => [], "ran" => ran,
                   "finished" => true, "outcome" => "adopted", "owned" => 0, "group_left" => false,
                   "child_left" => false, "reached" => [] }, report.except("seconds"), report.to_s)
    bound = TLRuby::Tools::ProcessGroup::KILL_AFTER_SECONDS + TLRuby::Tools::ProcessGroup::RELEASE_SECONDS
    assert_time report.fetch("seconds"), :<, bound + 0.25
  end

  # An owner whose first command keeps the emergency exit busy while a second,
  # which also ignores TERM, is launched: either only once the first has been
  # taken ("later"), or forked and running but not yet published ("forked").
  ADMISSION_OWNER = <<~'RUBY'
    require "rbconfig"
    require "shellwords"
    Dir.chdir(ARGV[0])
    Process.singleton_class.prepend(Module.new do
      def _fork
        pid = super
        if pid.positive? && (held = Thread.current[:forked])
          arrived, go = held
          arrived << true
          go.pop(timeout: LIMIT / 4)
        end
        pid
      end
    end)
    owned = TLRuby::Tools::ProcessGroup::OWNED
    first = command("trap '' TERM; : > first; sleep 4")
    settle(LIMIT / 4) { !File.exist?("first") }
    abort "the first command did not start" unless File.exist?("first")

    attempted = false
    launch = lambda do
      attempted = true
      command("trap '' TERM; exec #{Shellwords.escape(RbConfig.ruby)} --disable-gems descendant.rb")
      "admitted"
    rescue StandardError => error
      error.class.name
    end
    running = -> { File.exist?("descendant") && File.read("descendant").count("\n") == 2 }

    if ARGV[2] == "forked"
      arrived = Thread::Queue.new
      go = Thread::Queue.new
      launcher = Thread.new do
        Thread.current[:forked] = [arrived, go]
        launch.call
      end
      abort "the launch never forked" unless arrived.pop(timeout: LIMIT / 4)
      # A launch may keep its child from running until it is published.
      settle(1) { !running.call }
      ran_unpublished = running.call
      # Let go once the first is taken, or soon if the exit waits for this launch.
      Thread.new do
        settle(0.3) { owned.key?(first) }
        go << true
      end
    else
      launcher = Thread.new do
        settle(LIMIT / 4) { owned.key?(first) }
        launch.call
      end
    end

    asked = now
    TLRuby::Tools::ProcessGroup.end_owned
    seconds = now - asked
    owned_at_return = owned.size
    finished = !launcher.join(LIMIT / 4).nil?
    File.write("ended", JSON.generate("seconds" => seconds, "attempted" => attempted, "finished" => finished,
                                      "outcome" => finished ? launcher.value : nil, "ran_unpublished" => ran_unpublished,
                                      "owned_at_return" => owned_at_return, "owned" => owned.size))
    exit!(1)
  RUBY

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_admits_no_command_launched_after_it_began
    assert_nothing_launched_outlives_an_emergency_exit("later")
  end

  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_leaves_no_forked_but_unpublished_command_running
    assert_nothing_launched_outlives_an_emergency_exit("forked")
  end

  # The command has exited and been reaped, but what it started is still in its
  # group. A stop is held just before it signals the number, while an emergency
  # exit ends the group and frees it. The signal is withheld from then on and
  # only recorded, so it never reaches whoever may have the number next.
  # allium:emergency-screen-command-ownership
  def test_an_emergency_exit_leaves_no_stop_to_signal_the_number_it_freed
    body = <<~'RUBY'
      survivor_file = File.join(ARGV[0], "survivor")
      group = command("sleep 5 & echo \"$$ $!\" > survivor")
      outcome = group.follow(nil, -> { !!group.status }) { nil }
      pgid, survivor = File.read(survivor_file).split.map { |id| Integer(id) }
      survived = group_there?(pgid) && Process.getpgid(survivor) == pgid

      arrived = Thread::Queue.new
      go = Thread::Queue.new
      worker = nil
      trace = TracePoint.new(:call) do |point|
        next unless point.method_id == :signal_group && Thread.current == worker

        arrived << true
        go.pop(timeout: LIMIT / 4)
      end
      trace.enable
      start = Thread::Queue.new
      worker = Thread.new do
        start.pop
        group.stop
      end
      start << true
      # An implementation may leave the signal to the guard and never get there.
      settle(LIMIT / 4) { arrived.empty? && worker.alive? }

      TLRuby::Tools::ProcessGroup.end_owned
      settle(2) { group_there?(pgid) }
      group_left = group_there?(pgid)
      owned = TLRuby::Tools::ProcessGroup::OWNED.size
      $withheld = pgid
      go << true
      finished = !worker.join(LIMIT / 4).nil?
      trace.disable
      puts JSON.generate(outcome: outcome, survived: survived, group_left: group_left, owned: owned,
                         finished: finished, reached: $reached.map { |sent| sent.sub(pgid.to_s, "GROUP") })
      $stdout.flush
      exit!(0)
    RUBY

    report = ownership_report(body)

    assert_equal({ "outcome" => "aborted", "survived" => true, "group_left" => false, "owned" => 0,
                   "finished" => true, "reached" => [] }, report)
  end

  # Every descriptor limit from none to spare up to enough for a launch makes
  # another allocation of the start fail. With the collector off, one that is
  # left open stays visible.
  # allium:emergency-screen-command-ownership
  def test_a_launch_that_runs_out_of_descriptors_leaves_none_open
    body = <<~'RUBY'
      def open_descriptors = (0..255).select { |number| File.exist?("/dev/fd/#{number}") }

      GC.disable
      limits = Process.getrlimit(:NOFILE)
      failed = 0
      leaked = {}
      enough = nil
      (3..open_descriptors.max + 40).each do |limit|
        before = open_descriptors
        group = nil
        begin
          Process.setrlimit(:NOFILE, limit, limits.last)
          group = command("exit 0")
        rescue StandardError
          failed += 1
        ensure
          Process.setrlimit(:NOFILE, *limits)
        end
        if group
          group.follow(LIMIT / 4, -> { false }) { nil }
          group.close
          enough = limit
          break
        end
        left = open_descriptors - before
        leaked[limit] = left.size unless left.empty?
      end
      group = command("exit 0")
      outcome = group.follow(LIMIT / 4, -> { false }) { nil }
      group.close
      puts JSON.generate(failed: failed, leaked: leaked, enough: enough, recovered: outcome)
      $stdout.flush
      exit!(0)
    RUBY

    report = ownership_report(body)

    assert_operator report.fetch("failed"), :>, 0, report.to_s
    refute_nil report.fetch("enough"), report.to_s
    assert_equal [{}, "exited"], report.values_at("leaked", "recovered"), report.to_s
  end

  # allium:emergency-screen-command-ownership
  def assert_nothing_launched_outlives_an_emergency_exit(moment)
    File.write(File.join(@dir, "descendant.rb"), LASTING_DESCENDANT)
    log = File.join(@dir, "owner.log")
    pid = Process.spawn(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", OWNERSHIP_PRELUDE + ADMISSION_OWNER,
                        @dir, patient(20).to_s, moment, %i[out err] => log)
    status = nil
    wait_until(30) { status = Process.wait2(pid, Process::WNOHANG)&.last }
    File.write(File.join(@dir, "release"), "")
    marker = File.join(@dir, "descendant")
    descendant = File.exist?(marker) ? File.readlines(marker).first.to_i : nil
    @started << descendant if descendant
    # Time for one that still runs to write.
    sleep(0.3)
    wait_until { !alive?(descendant) } if descendant

    assert_equal 1, status.exitstatus, File.read(log)
    ended = JSON.parse(File.read(File.join(@dir, "ended")))
    late = File.join(@dir, "late")
    writes = File.exist?(late) ? File.readlines(late).size : 0
    assert_equal 0, writes, "the second command wrote #{writes} times after its owner left; #{ended}"
    assert_equal [true, true, 0, 0], ended.values_at("attempted", "finished", "owned_at_return", "owned"), ended.to_s
    bound = TLRuby::Tools::ProcessGroup::KILL_AFTER_SECONDS + TLRuby::Tools::ProcessGroup::RELEASE_SECONDS
    assert_time ended.fetch("seconds"), :<, bound + 0.25, ended.to_s
  ensure
    if pid && !status
      Process.kill(:KILL, pid)
      Process.wait(pid)
    end
  end

  # allium:emergency-screen-command-ownership
  def assert_nothing_written_after_the_owner_left(descriptors, following, spare = "spare")
    File.write(File.join(@dir, "leader.rb"), WAITING_LEADER)
    File.write(File.join(@dir, "descendant.rb"), LASTING_DESCENDANT)
    status, output = run_emergency_owner(descriptors, following, spare)

    assert_equal 1, status.exitstatus, output
    ended = File.join(@dir, "ended")
    assert_path_exists ended, "the owner left without finishing its teardown: #{output}"
    ended = JSON.parse(File.read(ended))
    leader, group = started_pids(2, "leader")
    assert_equal leader, group, "the command does not lead its group"
    descendant, descendant_group = File.readlines(File.join(@dir, "descendant")).map(&:to_i)
    @started << descendant
    assert_equal group, descendant_group, "the descendant is not in the group of the command"

    File.write(File.join(@dir, "release"), "")
    wait_until { !alive?(descendant) }

    late = File.join(@dir, "late")
    writes = File.exist?(late) ? File.readlines(late).size : 0
    assert_equal 0, writes, "the descendant wrote #{writes} times after its owner left; #{ended}"
    ended
  end

  # allium:emergency-screen-command-ownership
  def run_emergency_owner(descriptors, following, spare)
    log = File.join(@dir, "owner.log")
    pid = Process.spawn(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", OWNERSHIP_PRELUDE + EMERGENCY_OWNER,
                        @dir, patient(20).to_s, descriptors, following, spare, %i[out err] => log)
    status = nil
    wait_until(30) { status = Process.wait2(pid, Process::WNOHANG)&.last }
    [status, File.read(log)]
  ensure
    if pid && !status
      Process.kill(:KILL, pid)
      Process.wait(pid)
    end
  end

  def test_a_command_that_cannot_be_adopted_leaves_nothing_behind
    body = <<~'RUBY'
      $adopted = nil
      Process.singleton_class.prepend(Module.new do
        def detach(pid)
          $adopted = pid
          raise ThreadError, "can't create Thread: Resource temporarily unavailable"
        end
      end)
      late = File.join(ARGV[0], "late")

      begin
        group = command("sleep 1; : > late")
      rescue ThreadError
        settle(0.5) { group_there?($adopted) }
        alive = group_there?($adopted)
        unreaped = child_left?
        sleep(2)
        wrote = File.exist?(late)
        $withheld = $adopted
        TLRuby::Tools::ProcessGroup.end_owned
        puts JSON.generate(adopted: false, alive: alive, unreaped: unreaped, wrote: wrote, reached: $reached)
        $stdout.flush
        exit!(0)
      end
      outcome = group.follow(nil, -> { false }) { nil }
      group.close
      settle(2) { child_left? }
      puts JSON.generate(adopted: true, outcome: outcome, success: group.status.success?, wrote: File.exist?(late),
                         child_left: child_left?)
    RUBY

    report = ownership_report(body)

    if report.fetch("adopted")
      assert_equal ["exited", true, true, false], report.values_at("outcome", "success", "wrote", "child_left")
    else
      assert_equal({ "adopted" => false, "alive" => false, "unreaped" => false, "wrote" => false, "reached" => [] },
                   report)
    end
  end

  # A command admitted just before an emergency exit, held at one instruction of
  # its launch. It ignores TERM and writes only once it is told, which the test
  # does after its owner is gone.
  LATE_COMMAND = <<~'SH'
    trap "" TERM
    echo "$BASHPID" > running
    i=0
    while [ "$i" -lt 160 ]; do
      if [ -e release ]; then echo late > late; exit 0; fi
      sleep 0.02
      i=$((i + 1))
    done
  SH

  # Ends what it owns, as the screen's watchdog does, while another thread is
  # inside a launch: held before the fork ("pre-fork"), or in the child after it
  # has its own session and before there is a guard ("post-setsid").
  LATE_OWNER = <<~'RUBY'
    require "tlruby/tui/screen"
    moment, text = ARGV.drop(2)
    cwd = ARGV[0]
    owner = Process.pid
    record = lambda do |name, value|
      File.write(File.join(cwd, "#{name}.part"), JSON.generate(value))
      File.rename(File.join(cwd, "#{name}.part"), File.join(cwd, name))
    end
    hold = lambda do
      deadline = now + 0.8
      sleep 0.01 while now < deadline
    end
    admitted = Thread::Queue.new
    shutting_down = Thread::Queue.new
    held = TracePoint.new(:c_call) do |point|
      if point.method_id == :fork && moment == "pre-fork" && Process.pid == owner
        admitted.push(true)
        shutting_down.pop
        hold.call
      elsif point.method_id == :spawn && Process.pid != owner
        record.call("leader", { pid: Process.pid, group: Process.getpgrp, session: Process.getsid })
        hold.call if moment == "post-setsid"
      end
    end
    closing = TracePoint.new(:call) do |point|
      shutting_down.push(true) if point.method_id == :end_owned
    end

    TLRuby::TUI::Screen.new(ENV).trapping do |signals|
      worker = Thread.new do
        held.enable(target_thread: Thread.current)
        Thread.handle_interrupt(Object => :never) { command(text) }
      end
      worker.report_on_exception = false
      if moment == "pre-fork"
        admitted.pop
      else
        settle(LIMIT) { !File.exist?(File.join(cwd, "leader")) }
      end
      owned = TLRuby::Tools::ProcessGroup.const_get(:OWNED).size
      closing.enable
      started = now
      TLRuby::Tools::ProcessGroup.end_owned
      record.call("shutdown", { moment: moment, owned: owned, seconds: (now - started).round(3),
                                pending: worker.alive?, signals: signals.read_nonblock(256, exception: false).to_s })
      Process.exit!(1)
    end
  RUBY

  # allium:emergency-screen-command-ownership
  def test_a_command_still_before_its_fork_at_an_emergency_exit_writes_nothing_afterwards
    assert_an_admitted_launch_does_not_outlive_its_owner("pre-fork")
  end

  # allium:emergency-screen-command-ownership
  def test_a_command_with_its_session_but_no_guard_at_an_emergency_exit_writes_nothing_afterwards
    assert_an_admitted_launch_does_not_outlive_its_owner("post-setsid")
  end

  private

  # Every process of the owner's which has not yet become the command holds the
  # write end of +lifetime+, so at its end of file each has ended or become the
  # command: a launch that was stopped leaves no leader, one that was not leaves
  # the command running under the leader's own number.
  def assert_an_admitted_launch_does_not_outlive_its_owner(moment)
    control_in, ping = IO.pipe
    pong, control_out = IO.pipe
    control = spawn("/bin/bash", "-c", 'read -r -t 120 word && [ "$word" = ping ] && echo pong',
                    in: control_in, out: control_out, pgroup: true)
    lifetime, held = IO.pipe
    log = File.join(@dir, "owner.log")
    owner = spawn(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", OWNERSHIP_PRELUDE + LATE_OWNER,
                  @dir, patient(20).to_s, moment, LATE_COMMAND,
                  3 => held, out: log, err: log, pgroup: true)
    [control_in, control_out, held].each(&:close)
    status = nil
    wait_until(30) { status = Process.wait2(owner, Process::WNOHANG)&.last }
    owner = nil
    assert_equal 1, status.exitstatus, File.read(log)
    shutdown = JSON.parse(File.read(File.join(@dir, "shutdown")))
    assert_equal 1, shutdown.fetch("owned"), "the launch was not admitted: #{shutdown}"

    assert lifetime.wait_readable(patient(10)), "a launch was still under way 10 s after its owner"
    leader = File.join(@dir, "leader")
    pid = JSON.parse(File.read(leader)).fetch("pid") if File.exist?(leader)
    running = File.join(@dir, "running")
    wait_until { File.exist?(running) || !alive?(pid) } if pid
    survivor = !pid.nil? && own_group_leader?(pid)
    state = survivor ? File.read("/proc/#{pid}/stat").then { _1[_1.rindex(")") + 2] } : nil

    FileUtils.touch(File.join(@dir, "release"))
    late = File.join(@dir, "late")
    wait_until { File.exist?(late) || !alive?(pid) } if pid

    ping.puts("ping")
    assert pong.wait_readable(patient(10)), "the unrelated control did not answer"
    assert_equal "pong\n", pong.gets
    assert_predicate Process.wait2(control).last, :success?
    control = nil

    assert_equal({ "command running after its owner" => false, "late write" => false },
                 { "command running after its owner" => survivor, "late write" => File.exist?(late) },
                 "#{moment}: owner exit 1, leader #{pid.inspect} state #{state.inspect}, shutdown #{shutdown}")
  ensure
    [owner, control].compact.each do |child|
      Process.kill(:KILL, child)
      Process.wait(child)
    end
    end_leftover_group(File.join(@dir, "leader"))
    [ping, pong, lifetime].compact.each { _1.close unless _1.closed? }
  end

  # Whether +pid+ is still the live leader of its own group, started in this
  # test's directory, which no other process of the machine can be.
  def own_group_leader?(pid)
    alive?(pid) && Process.getpgid(pid) == pid && File.readlink("/proc/#{pid}/cwd") == File.realpath(@dir)
  rescue Errno::ENOENT, Errno::ESRCH
    false
  end

  def end_leftover_group(record)
    return unless File.exist?(record)

    pid = JSON.parse(File.read(record)).fetch("pid")
    Process.kill(:KILL, -pid) if own_group_leader?(pid)
  rescue Errno::ESRCH
    # It ended between the look and the signal.
  end
end
