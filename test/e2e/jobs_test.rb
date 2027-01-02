# frozen_string_literal: true

require "test_helper"
require "support/job_helpers"
require "tlruby"
require "tlruby/tasks"
require "support/tui_session"

class JobsTest < Minitest::Test
  include TUISession
  include JobHelpers

  KEY = "sk-ant-secretvalue-123456"
  LOG_BYTES = 5 * 1024 * 1024 * 1024

  # allium:owned-background-command
  def test_starting_in_background_returns_a_private_readable_log_without_changing_cwd
    command = <<~SH
      root=$PWD; echo $$ > "$root/job.pid"; cd /
      echo out-line; echo err-line >&2; printf 'sk-ant-secret'
      #{waiting}
      printf 'value-123456\\n'; echo late-line
    SH
    read_log = ->(request) { calls(["read", "read", { "path" => log_path(result_text([request], "job")) }]) }
    replies = [calls(["job", "bash", { "command" => command, "background" => true }]), says("started"),
               calls(["cwd", "bash", { "command" => "pwd" }]), says("talked meanwhile"), read_log, says("read the log"),
               says("extra")]
    with_screen(*replies, env: { "ANTHROPIC_API_KEY" => KEY }) do |screen, server, project|
      ready(screen)
      ask(screen, "start the server")
      allow(screen) { server.requests.size >= 2 }
      started = result_text(server.requests, "job")
      assert_match(/Task #1\b/, started)
      path = log_path(started)
      refute_nil path, "the result names no readable log: #{started}"
      assert_equal 0o600, File.stat(path).mode & 0o777
      screen.wait_until("output before the release", within: patient(10)) { File.read(path).include?("err-line") }
      assert_includes File.read(path), "out-line"
      refute_includes File.read(path), "sk-ant-secret"

      answered(screen, "started")
      ask(screen, "where are you")
      allow(screen) { server.requests.size >= 4 }
      answered(screen, "talked meanwhile")
      assert_includes result_text(server.requests, "cwd"), File.realpath(project)
      assert alive?(Integer(File.read(File.join(project, "job.pid")))), "the command ended before its release"

      File.write(File.join(project, "go"), "")
      allow(screen) { server.requests.size >= 6 }
      answered(screen, "read the log")
      read = result_text(server.requests, "read")
      assert_includes read, "out-line"
      assert_includes read, "late-line"
      assert_includes read, "[redacted]"
      refute_includes read, KEY
      refute_includes File.read(path), KEY
      notes = said_texts(server.requests.last).grep(/Task #1\b/)
      assert_equal 1, notes.size, "exactly one completion: #{notes.inspect}"
      assert_match(/exit\D*0\b/i, notes.first)
    ensure
      File.write(File.join(project, "go"), "") if project
      kill_recorded(project)
    end
  end

  # allium:owned-background-command
  def test_close_reaps_owned_groups_including_quiet_and_term_ignoring_children
    descendants = <<~SH
      root=$PWD; echo $$ > "$root/leader.pid"
      ( trap '' TERM; sh -c 'echo $PPID' > "$root/stubborn.pid"; n=0
        while [ $n -lt 600 ]; do n=$((n+1)); echo x >> "$root/ticks"; sleep 0.05; done ) >/dev/null 2>&1 &
      sleep 60 >/dev/null 2>&1 & echo $! > "$root/quiet.pid"
      while [ ! -s "$root/stubborn.pid" ]; do sleep 0.02; done
    SH
    scenarios = {
      "after the shell left quiet descendants" => [descendants, 2],
      "while output drains" => ["#{descendants}\nn=0; while [ $n -lt 1200 ]; do n=$((n+1)); echo drain; sleep 0.05; done", 2],
      "between spawn and registration" => ["#{descendants}\nsleep 60", 1]
    }
    control = Process.spawn("sleep", "120", pgroup: true)
    scenarios.each do |name, (command, requests)|
      with_screen(calls(["job", "bash", { "command" => command, "background" => true }]), says("started"),
                  says("extra")) do |screen, server, project|
        ready(screen)
        ask(screen, "start")
        pids = %w[leader quiet stubborn].map { |file| File.join(project, "#{file}.pid") }
        allow(screen) { pids.all? { |file| File.size?(file) } }
        owned = pids.map { |file| Integer(File.read(file)) }
        screen.wait_until("the start to be answered", within: patient(10)) { server.requests.size >= requests }
        screen.key(:ctrl_c)
        screen.key(requests == 2 ? :ctrl_d : :ctrl_c)
        assert_equal 0, left(screen), name
        screen.wait_until("every owned process to end (#{name})", within: patient(5)) { owned.none? { |pid| alive?(pid) } }
        refute File.exist?("/proc/#{owned.first}"), "the leader was not reaped (#{name})"
        assert_match(/Task #1\b/, result_text(server.requests, "job"), name) if requests == 2
        assert alive?(control), "an unrelated group was signalled (#{name})"
      ensure
        kill_recorded(project)
      end
    end
  ensure
    if control
      Process.kill("KILL", -control)
      Process.wait(control)
    end
  end

  # allium:owned-background-command
  def test_denial_or_failed_spawn_leaves_no_job_or_published_log
    Dir.mktmpdir("tlruby-fault") do |faults|
      env = preloaded(faults, fault_source(faults))
      job = ->(command) { calls(["job", "bash", { "command" => command, "background" => true }]) }
      refused = lambda do |name, command, **options, &prepare|
        with_screen(job.call(command), says("refused"), says("extra"), **options) do |screen, server, project|
          ready(screen)
          prepare&.call(project)
          ask(screen, "run it")
          allow(screen) { server.requests.size >= 2 }
          text, error = result_of(server.requests, "job")
          assert error, "#{name}: #{text}"
          refute_match(/Task #\d/, text, name)
          assert_nil log_path(text), "#{name} published a log"
          refute_path_exists File.join(faults, "ran"), "#{name} started a process"
        ensure
          kill_recorded(project)
          Dir.glob(File.join(faults, "*.on")).each { |flag| File.delete(flag) }
        end
      end
      touch = "touch '#{faults}/ran'"
      refused.call("a denied call", "rm -f nothing; #{touch}", env: { "TLRUBY_TEST_MODS" => "guard" },
                                                             command: File.expand_path("../support/tlruby_with_mods", __dir__))
      refused.call("an excluded tool", touch, args: ["--exclude-tools", "bash"])
      refused.call("a missing cwd", touch) { |project| FileUtils.remove_entry(project) }
      refused.call("a rejected launch", touch, env: env) { File.write(File.join(faults, "spawn.on"), "") }
      refused.call("an unusable log", touch, env: env) { File.write(File.join(faults, "log.on"), "") }
      assert_path_exists File.join(faults, "log.fired"), "no private job log was ever opened"
    end
  end

  # allium:owned-background-command
  def test_overflow_or_a_failed_log_write_ends_only_its_job
    Dir.mktmpdir("tlruby-limit") do |folder|
      budget = <<~RUBY
        TracePoint.new(:end) do |trace|
          owner = trace.self
          next unless owner.name == "TLRuby::Tasks" && owner.const_defined?(:LOG_BYTES, false)

          owner.send(:remove_const, :LOG_BYTES)
          owner.const_set(:LOG_BYTES, 4096)
        end.enable
      RUBY
      bytes = ->(count) { "head -c #{count} /dev/zero | tr '\\0' a" }
      job = ->(id, script) { [id, "bash", { "command" => "echo $$ > #{id}.pid; #{script}", "background" => true }] }
      one_job_stops(preloaded(folder, budget), nil,
                    [job.call("exact", bytes.call(4096)), job.call("over", "#{bytes.call(4097)}; #{waiting}"),
                     job.call("other", waiting)], "over", /limit/i) do |results|
        assert_equal 4096, File.size(log_path(results.call("exact")))
        assert_operator File.size(log_path(results.call("over"))), :<=, 4096
        assert_operator File.size(log_path(results.call("over"))), :>, 0
      end

      # A real file system refusal: no file of this tlruby may pass 64 KiB.
      wrapper = File.join(folder, "tlruby-small-files")
      File.write(wrapper, "#!/bin/bash\ntrap '' XFSZ\nulimit -f 64\nexec '#{FakeLLM::EXE}' \"$@\"\n")
      File.chmod(0o700, wrapper)
      one_job_stops({}, wrapper, [job.call("full", "#{bytes.call(200_000)}; #{waiting}"), job.call("other", waiting)],
                    "full", /write|disk|space|too large|I\/O/i) do |results|
        assert_operator File.size(log_path(results.call("full"))), :<=, 64 * 1024
      end
    end
    assert_equal LOG_BYTES, TLRuby::Tasks::LOG_BYTES
  end

  # allium:owned-background-command
  def test_print_has_a_ten_minute_background_limit_but_the_screen_does_not
    command = <<~SH
      echo $$ > job.pid; n=0
      while [ ! -f go ] && [ $n -lt 2400 ]; do n=$((n+1)); echo t-$n; sleep 0.05; done
    SH
    replies = [calls(["job", "bash", { "command" => command, "background" => true }]), says("started"), says("noted"),
               says("extra")]
    Dir.mktmpdir("tlruby-clock") do |folder|
      env = preloaded(folder, clock_source(folder))
      print_stops_at_the_limit(replies, env, folder)
      shift_clock(folder, 0)
      with_screen(*replies, env: env) do |screen, server, project|
        ready(screen)
        ask(screen, "start")
        allow(screen) { server.requests.size >= 2 }
        path = log_path(result_text(server.requests, "job"))
        refute_nil path
        shift_clock(folder, 601)
        size = File.size(path)
        screen.wait_until("output after ten minutes", within: patient(10)) { File.size(path) > size + 100 }
        assert alive?(Integer(File.read(File.join(project, "job.pid")))), "the screen stopped its job"
        assert_equal 2, server.requests.size
      ensure
        File.write(File.join(project, "go"), "") if project
        kill_recorded(project)
      end
    end
  end

  private

  def print_stops_at_the_limit(replies, env, folder)
    project = File.join(folder, "print")
    home = File.join(folder, "home")
    [project, home].each { |directory| Dir.mkdir(directory) }
    approve_jobs(replies, home, project)
    FakeLLM.run(*replies) do |url, server|
      errors = File.join(folder, "stderr")
      pid = Process.spawn(FakeLLM.environment(url, home, env), FakeLLM::EXE, "-p", "start",
                          chdir: project, out: File::NULL, err: errors, pgroup: true)
      status = nil
      await("the background result in print") { server.requests.size >= 2 }
      path = log_path(result_text(server.requests, "job"))
      refute_nil path, "no job log: #{result_text(server.requests, "job")}"
      job = Integer(File.read(File.join(project, "job.pid")))
      shift_clock(folder, 590)
      size = File.size(path)
      await("output before ten minutes") { File.size(path) > size + 100 }
      assert alive?(job), "print stopped its job early"
      shift_clock(folder, 601)
      await("print to end at the limit") { (status = Process.wait2(pid, Process::WNOHANG)&.last) }
      assert_predicate status, :exited?
      await("the job to end") { !alive?(job) }
      said = File.read(errors) + server.requests.flat_map { |request| said_texts(request) }.join("\n")
      assert_match(/600|ten.minute|time limit|timed out/i, said)
    ensure
      if pid && !status
        Process.kill("KILL", -pid)
        Process.wait(pid)
      end
      kill_recorded(project)
    end
  end

  def one_job_stops(env, wrapper, jobs, stopped, reason)
    options = { env: env }
    options[:command] = wrapper if wrapper
    with_screen(calls(*jobs), says("started"), says("noted"), says("noted again"), says("extra"),
                **options) do |screen, server, project|
      ready(screen)
      ask(screen, "start")
      allow(screen, jobs.size) { server.requests.size >= 2 }
      results = ->(id) { result_text(server.requests, id) }
      number = jobs.index { |id, *| id == stopped } + 1
      note = nil
      screen.wait_until("the notice of the stopped job", within: patient(10)) do
        note = server.requests.flat_map { |request| said_texts(request) }
                     .find { |text| text.match?(/Task ##{number}\b/) && text.match?(reason) }
      end
      assert_match(/exit|signal/i, note)
      screen.wait_for(reason, "the reason on screen", within: patient(10))
      refute alive?(Integer(File.read(File.join(project, "#{stopped}.pid")))), "#{stopped} still runs"
      assert alive?(Integer(File.read(File.join(project, "other.pid")))), "another job was stopped"
      yield results
    ensure
      File.write(File.join(project, "go"), "") if project
      kill_recorded(project)
    end
  end

  def waiting
    'n=0; while [ ! -f "${root:-.}/go" ] && [ $n -lt 1200 ]; do n=$((n+1)); sleep 0.05; done'
  end

  def result_of(requests, id)
    blocks = requests.flat_map { |request| request.json.fetch("messages") }
                     .flat_map { |message| Array(message["content"]).grep(Hash) }
    block = blocks.find { |said| said["type"] == "tool_result" && said["tool_use_id"] == id }
    refute_nil block, "no result for #{id}"
    content = block["content"]
    [content.is_a?(String) ? content : content.filter_map { |part| part["text"] }.join, block["is_error"] == true]
  end

  def result_text(requests, id) = result_of(requests, id).first

  def said_texts(request)
    request.json.fetch("messages").select { |message| message["role"] == "user" }.flat_map do |message|
      content = message["content"]
      content.is_a?(String) ? [content] : content.filter_map { |part| part["text"] if part["type"] == "text" }
    end
  end

  def log_path(text)
    text.scan(%r{/[^\s"'<>()\[\]]+}).map { |found| found.sub(/[.,:;]+\z/, "") }.find { |found| File.file?(found) }
  end

  def alive?(pid)
    state = IO.popen(["ps", "-o", "stat=", "-p", pid.to_s], &:read).strip
    !state.empty? && !state.start_with?("Z")
  end

  # Ends only the processes whose numbers the test's own commands wrote down.
  def kill_recorded(project)
    return unless project

    Dir.glob(File.join(project, "*.pid")).each do |file|
      # A shell may have been stopped before it wrote the number.
      pid = File.read(file).to_i
      Process.kill("KILL", pid) if pid.positive?
    rescue Errno::ESRCH
      next
    end
  end

  def await(what)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + patient(15)
    until yield
      flunk "timed out waiting for #{what}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit

      IO.select(nil, nil, nil, 0.02)
    end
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

  # Refusals of the operating system, switched on by a flag file: a fork that
  # fails, and a private new file outside the profile that cannot be opened.
  def fault_source(folder)
    <<~RUBY
      module FailingFork
        def fork(...)
          raise Errno::EAGAIN if File.exist?(#{File.join(folder, "spawn.on").inspect})

          super
        end
      end
      Process.singleton_class.prepend(FailingFork)
      Kernel.prepend(FailingFork)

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
