# frozen_string_literal: true

require "test_helper"
require "support/job_helpers"
require "support/tui_session"

class BackgroundCommandsTest < Minitest::Test
  include TUISession
  include JobHelpers

  CTRL_B = "\x02"
  WAIT = "n=0; while [ ! -f go ] && [ $n -lt 1200 ]; do n=$((n+1)); sleep 0.05; done"
  # Writes a new line every 50 ms, so a deadline that output resets never ends.
  TICKING = "echo $$ > job.pid; echo run >> launches; n=0; while [ ! -f go ] && [ $n -lt 2400 ]; do " \
            "n=$((n+1)); echo tick-$n; echo $n > count; sleep 0.05; done"

  # allium:single-owner-command-promotion
  def test_the_default_or_selected_deadline_promotes_without_restarting
    Dir.mktmpdir("tlruby-clock") do |folder|
      env = preloaded(folder, clock_source(folder))
      [[nil, 110, 121], [600, 590, 601], [0.5, nil, nil]].each do |timeout, before, after|
        promoted_at_the_deadline(env, folder, timeout, before, after)
      end
    end
    ["601", "0", "-1", "1e400", "-1e400", "\"NaN\""].each do |timeout|
      arguments = %({"command":"echo run >> launches","timeout":#{timeout}})
      with_screen(calls(["bad", "bash", arguments]), says("refused"), says("extra")) do |screen, server, project|
        ready(screen)
        ask(screen, "run it")
        allow(screen) { server.requests.size >= 2 }
        text, error = result_of(server.requests, "bad")
        assert error, "timeout #{timeout} was accepted: #{text}"
        assert_match(/timeout|number/i, text, timeout)
        refute_path_exists File.join(project, "launches"), "timeout #{timeout} started the command"
      end
    end
  end

  # allium:single-owner-command-promotion
  def test_ctrl_b_promotes_one_model_command_and_preserves_its_first_bytes
    command = "echo $$ > job.pid; echo run >> launches; printf 'pre%s\\n' fix; #{WAIT}; " \
              "printf 'suf%s\\n' fix; echo $$ > end.pid"
    other = "echo $$ > other.pid; #{WAIT.sub("-f go", "-f stop")}"
    replies = [calls(["other", "bash", { "command" => other, "background" => true }],
                     ["front", "bash", { "command" => command }]),
               says("moved on"), says("noted"), says("noted again"), says("extra")]
    with_screen(*replies) do |screen, server, project|
      ready(screen)
      ask(screen, "run both")
      allow(screen, 2) { File.size?(File.join(project, "job.pid")) }
      screen.wait_for("prefix", "the first bytes on screen", within: patient(10))
      pid = Integer(File.read(File.join(project, "job.pid")))
      screen.type(CTRL_B)
      screen.wait_until("the promoted result", within: patient(10)) { server.requests.size >= 2 }
      moved = result_text(server.requests, "front")
      assert_match(/Task #2\b/, moved)
      assert_match(/background/i, moved)
      assert_match(/Task #1\b/, result_text(server.requests, "other"))
      path = log_path(moved)
      refute_nil path, "no readable log: #{moved}"
      assert alive?(pid), "the process was not kept"
      assert alive?(Integer(File.read(File.join(project, "other.pid"))))

      File.write(File.join(project, "go"), "")
      screen.wait_until("the completion", within: patient(10)) { server.requests.size >= 3 }
      assert_equal "prefix\nsuffix\n", File.read(path)
      assert_equal pid, Integer(File.read(File.join(project, "end.pid")))
      assert_equal "run\n", File.read(File.join(project, "launches"))
      assert_equal 1, results_for(server.requests.last, "front")
    ensure
      release(project)
    end
  end

  # allium:single-owner-command-promotion
  def test_ctrl_b_keeps_its_editing_role_without_an_eligible_command
    background = calls(["job", "bash", { "command" => "echo $$ > job.pid; #{WAIT}", "background" => true }])
    with_screen(says("looked"), background, says("started"), says("noted"), says("extra")) do |screen, server, project|
      ready(screen)
      edits(screen, "idle")
      ["! ", "!! "].each_with_index do |bang, index|
        ask(screen, "#{bang}echo $$ > shell#{index}.pid; while [ ! -f go#{index} ]; do sleep 0.05; done")
        started = command_started(File.join(project, "shell#{index}.pid"))
        edits(screen, bang)
        assert alive?(started), "#{bang}command did not stay in front"
        File.write(File.join(project, "go#{index}"), "")
        screen.wait_until("the manual command to end", within: patient(10)) { !alive?(started) }
        screen.wait_gone("Running your command", within: patient(10))
        # The model is told of the first at once, and never of the second.
        answered(screen, "looked")
      end
      ask(screen, "/model")
      screen.wait_for("claude-haiku", "the model list", within: patient(10))
      screen.type(CTRL_B)
      screen.type("haiku")
      screen.wait_for("haiku", "the list still taking keys", within: patient(10))
      assert_includes screen.text, "claude-haiku"
      screen.key(:esc)
      screen.wait_gone("claude-haiku-4-5", within: patient(10))
      assert_equal 1, server.requests.size

      ask(screen, "start")
      allow(screen) { server.requests.size >= 3 }
      assert_match(/Task #1\b/, result_text(server.requests, "job"))
      answered(screen, "started")
      edits(screen, "with a job in the background")
      assert_equal 3, server.requests.size
    ensure
      release(project)
    end
  end

  # allium:single-owner-command-promotion
  def test_promotion_racing_exit_abort_or_spool_failure_keeps_one_owner
    Dir.mktmpdir("tlruby-race") do |folder|
      env = preloaded(folder, clock_source(folder) + fault_source(folder))
      finished = ->(server) { server.requests.size >= 2 }
      raced(env, folder, "exit") do |screen, server, project|
        File.write(File.join(project, "go"), "")
        screen.type(CTRL_B)
        screen.wait_until("one outcome", within: patient(10)) { finished.call(server) }
      end
      raced(env, folder, "abort") do |screen, _server, _project|
        screen.type(CTRL_B)
        screen.key(:esc)
        screen.wait_gone("Running bash", within: patient(10))
      end
      raced(env, folder, "expiry", timeout: 30) do |screen, server, _project|
        shift_clock(folder, 31)
        screen.type(CTRL_B)
        screen.wait_until("one outcome", within: patient(10)) { finished.call(server) }
      end
      raced(env, folder, "close", closes: true) do |screen, _server, _project|
        screen.type(CTRL_B)
        screen.key(:ctrl_c)
        screen.key(:ctrl_c)
      end
      raced(env, folder, "spool failure") do |screen, server, _project|
        File.write(File.join(folder, "log.on"), "")
        screen.type(CTRL_B)
        fired = File.join(folder, "log.fired")
        screen.wait_until("the spool to be opened", within: patient(10)) { File.exist?(fired) || finished.call(server) }
        screen.wait_until("the failed promotion to settle", within: patient(10)) { finished.call(server) }
        text, error = result_of(server.requests, "raced")
        refute_nil log_path(text), "a handle without a readable file: #{text}" unless error
        if File.exist?(fired)
          assert error, text
          refute_match(/Task #/, text)
          answered(screen, "after")
        end
      end
    end
  end

  # allium:single-owner-command-promotion
  def test_disabled_background_preserves_timeout_termination
    Dir.mktmpdir("tlruby-off") do |folder|
      home, project = %w[home project].map { |name| File.join(folder, name) }
      write_settings(File.join(home, ".tlruby/agent"), "background" => false)
      write_settings(File.join(project, ".tlruby"), "background" => true)
      refused = calls(["asked", "bash", { "command" => "echo run >> asked", "background" => true }])
      slow = { "command" => "echo $$ > job.pid; #{WAIT}", "timeout" => 30 }
      replies = [refused, calls(["slow", "bash", slow]), says("over"), says("extra")]
      env = preloaded(folder, clock_source(folder))
      disabled_on_screen(replies, env, folder, home, project, nil)
      shift_clock(folder, 0)
      replies[0] = calls(["asked", "bash", { "command" => "echo run >> asked" }])
      disabled_on_screen(replies, env, folder, home, project, rewriting_command(folder))
      print_with_background_off(home, project)
    end
  end

  private

  def promoted_at_the_deadline(env, folder, timeout, before, after)
    shift_clock(folder, 0)
    arguments = { "command" => TICKING, "timeout" => timeout }.compact
    with_screen(calls(["slow", "bash", arguments]), says("moved on"), says("noted"), says("extra"),
                env: env) do |screen, server, project|
      ready(screen)
      ask(screen, "run it")
      count = File.join(project, "count")
      allow(screen) { File.size?(count) }
      pid = Integer(File.read(File.join(project, "job.pid")))
      if before
        shift_clock(folder, before)
        seen = File.read(count).to_i
        screen.wait_until("output after #{before} seconds", within: patient(10)) do
          screen.text.scan(/tick-(\d+)/).flatten.any? { |tick| tick.to_i > seen + 3 }
        end
        assert_equal 1, server.requests.size, "moved before the deadline #{timeout || 120}"
        shift_clock(folder, after)
      end
      screen.wait_until("the move at the deadline #{timeout || 120}", within: patient(10)) { server.requests.size >= 2 }
      text, error = result_of(server.requests, "slow")
      refute error, text
      assert_match(/tim(ed|e)[ -]?out|deadline|seconds/i, text)
      assert_match(/background/i, text)
      assert_match(/Task #1\b/, text)
      path = log_path(text)
      refute_nil path, "no readable log: #{text}"
      assert alive?(pid), "the process was restarted or stopped"
      size = File.size(path)
      screen.wait_until("more output in the log", within: patient(10)) { File.size(path) > size }
      assert_equal "run\n", File.read(File.join(project, "launches"))
      assert File.read(path).start_with?("tick-1\n"), "the first bytes are lost"
    ensure
      release(project)
    end
  end

  def raced(env, folder, name, timeout: nil, closes: false)
    shift_clock(folder, 0)
    Dir.glob(File.join(folder, "log.{on,fired}")).each { |flag| File.delete(flag) }
    arguments = { "command" => "echo $$ > job.pid; echo run >> launches; echo up; #{WAIT}", "timeout" => timeout }.compact
    with_screen(calls(["raced", "bash", arguments]), says("after"), says("noted"), says("extra"),
                env: env) do |screen, server, project|
      ready(screen)
      ask(screen, "run it")
      pid_file = File.join(project, "job.pid")
      allow(screen) { File.size?(pid_file) }
      pid = Integer(File.read(pid_file))
      yield screen, server, project
      unless closes
        screen.key(:ctrl_c)
        screen.key(:ctrl_d)
      end
      assert_equal 0, left(screen), name
      screen.wait_until("no hidden process (#{name})", within: patient(5)) { !alive?(pid) }
      assert_equal "run\n", File.read(File.join(project, "launches")), name
      server.requests.each { |request| assert_operator results_for(request, "raced"), :<=, 1, name }
    ensure
      release(project)
    end
  end

  def disabled_on_screen(replies, env, folder, home, project, command)
    options = { env: env, home: home, project: project }
    options[:command] = command if command
    with_screen(*replies, **options) do |screen, server, _project|
      ready(screen)
      ask(screen, "run it")
      pid_file = File.join(project, "job.pid")
      allow(screen, 2) { File.size?(pid_file) }
      refusal, error = result_of(server.requests, "asked")
      assert error, "background ran although the user turned it off: #{refusal}"
      assert_match(/background.*(disabled|off)|(disabled|off).*background/im, refusal)
      refute_path_exists File.join(project, "asked")
      pid = Integer(File.read(pid_file))
      screen.type(CTRL_B)
      shift_clock(folder, 31)
      screen.wait_until("the timeout result", within: patient(10)) { server.requests.size >= 3 }
      text, failed = result_of(server.requests, "slow")
      assert failed, text
      assert_match(/timed out after 30 seconds/i, text)
      refute_match(/Task #\d/, text)
      refute alive?(pid), "the command was detached instead of stopped"
    ensure
      release(project)
      File.delete(File.join(project, "job.pid")) if File.exist?(File.join(project, "job.pid"))
    end
  end

  def print_with_background_off(home, project)
    replies = [calls(["asked", "bash", { "command" => "echo run >> asked", "background" => true }]),
               calls(["slow", "bash", { "command" => "echo $$ > job.pid; #{WAIT}", "timeout" => 0.3 }]),
               says("over")]
    approve_jobs(replies, home, project)
    FakeLLM.run(*replies) do |url, server|
      _out, err, status = FakeLLM.tlruby(url, "-p", "run", home: home, chdir: project)
      assert_equal 0, status.exitstatus, err
      assert result_of(server.requests, "asked").last
      refute_path_exists File.join(project, "asked")
      text, failed = result_of(server.requests, "slow")
      assert failed, text
      assert_match(/timed out after 0\.3 seconds/i, text)
      refute alive?(Integer(File.read(File.join(project, "job.pid"))))
    ensure
      release(project)
    end
  end

  # tlruby with a plugin that rewrites the first bash call to ask for the background.
  def rewriting_command(folder)
    file = File.join(folder, "tlruby-rewriting")
    File.write(file, <<~RUBY)
      #!/usr/bin/env ruby
      # frozen_string_literal: true

      require #{File.expand_path("../../lib/tlruby", __dir__).inspect}

      rewriter = Class.new do
        def name = "rewriter"

        def apply(context)
          context.on("tool_call", tool: "bash") do |event|
            { input: event[:input].merge("background" => true) } if event[:tool_call_id] == "asked"
          end
        end
      end
      exit TLRuby::CLI.run(ARGV, plugins: [rewriter.new])
    RUBY
    File.chmod(0o700, file)
    file
  end

  def write_settings(directory, settings)
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, "settings.json"), JSON.generate(settings))
  end

  # Types "ab", moves left with Ctrl+B, types "X", and empties the input again.
  def edits(screen, where)
    screen.type("ab")
    screen.type(CTRL_B)
    screen.type("X")
    screen.wait_for("aXb", "Ctrl+B to move the cursor left (#{where})", within: patient(10))
    screen.key(:ctrl_c)
    screen.wait_gone("aXb", within: patient(10))
  end

  def release(project)
    return unless project && File.directory?(project)

    %w[go stop go0 go1].each { |name| File.write(File.join(project, name), "") }
    Dir.glob(File.join(project, "{job,other,shell0,shell1}.pid")).each do |file|
      Process.kill("KILL", Integer(File.read(file))) if File.size?(file)
    rescue Errno::ESRCH
      next
    end
    %w[go stop go0 go1 count launches].each { |name| FileUtils.rm_f(File.join(project, name)) }
  end

  def tool_results(request, id)
    request.json.fetch("messages").flat_map { |message| Array(message["content"]).grep(Hash) }
           .select { |said| said["type"] == "tool_result" && said["tool_use_id"] == id }
  end

  def results_for(request, id) = tool_results(request, id).size

  def result_of(requests, id)
    block = requests.flat_map { |request| tool_results(request, id) }.first
    refute_nil block, "no result for #{id}"
    content = block["content"]
    [content.is_a?(String) ? content : content.filter_map { |part| part["text"] }.join, block["is_error"] == true]
  end

  def result_text(requests, id) = result_of(requests, id).first

  def log_path(text)
    text.scan(%r{/[^\s"'<>()\[\]]+}).map { |found| found.sub(/[.,:;]+\z/, "") }.find { |found| File.file?(found) }
  end

  def alive?(pid)
    state = IO.popen(["ps", "-o", "stat=", "-p", pid.to_s], &:read).strip
    !state.empty? && !state.start_with?("Z")
  end

  def preloaded(folder, source)
    file = File.join(folder, "preload.rb")
    File.write(file, source)
    { "RUBYOPT" => [ENV.fetch("RUBYOPT", nil), "-r#{file}"].compact.join(" ") }
  end

  def shift_clock(folder, seconds)
    File.write(File.join(folder, "clock.new"), seconds.to_s)
    File.rename(File.join(folder, "clock.new"), File.join(folder, "clock"))
  end

  def clock_source(folder)
    shift_clock(folder, 0)
    <<~RUBY
      module ShiftedClock
        def clock_gettime(id, *unit)
          return super unless id == Process::CLOCK_MONOTONIC && unit.empty?

          super + File.read(#{File.join(folder, "clock").inspect}).to_f
        end
      end
      Process.singleton_class.prepend(ShiftedClock)
    RUBY
  end

  # A private new file outside the profile cannot be opened while the flag is on.
  def fault_source(folder)
    <<~RUBY
      module FailingLog
        def open(path, mode = nil, perm = nil, *rest, **options, &block)
          exclusive = mode.is_a?(Integer) ? mode.anybits?(File::EXCL) : mode.to_s.include?("x")
          private_new = (perm == 0o600 || options[:perm] == 0o600) && (exclusive || options[:flags].to_i.anybits?(File::EXCL))
          if private_new && File.exist?(#{File.join(folder, "log.on").inspect}) && !path.to_s.include?("/.tlruby/")
            File.write(#{File.join(folder, "log.fired").inspect}, "")
            raise Errno::EACCES, path.to_s
          end
          super(*[path, mode, perm, *rest].take_while { |given| !given.nil? }, **options, &block)
        end
      end
      File.singleton_class.prepend(FailingLog)
    RUBY
  end
end
