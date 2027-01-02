# frozen_string_literal: true

require "test_helper"
require "support/pty_screen"
require "support/fake_llm"
require "support/tui_session"
require "tlruby/agent/cancel"
require "tlruby/tools/bash"
require "tlruby/tools/sandbox"
require "rbconfig"
require "tmpdir"

# REQ-SANDBOX-1 through the real exe/tlruby on a PTY: a fake model calls bash,
# the real shell runs it under the real operating system controls, and sentinels
# in a writable folder beside the project show what got out.
class SandboxE2eTest < Minitest::Test
  include TUISession

  SIZE = { cols: 120, rows: 60 }.freeze
  # The window that asks to run one call outside the sandbox names that.
  OUTSIDE = /outside the sandbox/i
  UNAVAILABLE = /sandbox[^.\n]*unavailable|unavailable[^.\n]*sandbox/i
  UP = "\e[A"

  # A program that runs +command+ with no working isolation: Linux denies the
  # calls that would set one up, and macOS refuses to start a sandbox inside
  # another.
  def without_isolation(*command)
    <<~RUBY
      #!#{RbConfig.ruby}
      # frozen_string_literal: true

      command = #{command.inspect} + ARGV
      if RUBY_PLATFORM.include?("darwin")
        exec("/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", *command)
      end

      # unshare, landlock_create_ruleset, landlock_add_rule, landlock_restrict_self
      x86 = RUBY_PLATFORM.start_with?("x86_64")
      denied = [x86 ? 272 : 97, 444, 445, 446]
      filter = [0x20, 0, 0, 0].pack("SCCL")
      denied.each { |call| filter << [0x15, 0, 1, call].pack("SCCL") << [0x06, 0, 0, 0x00050000 | 38].pack("SCCL") }
      filter << [0x06, 0, 0, 0x7fff0000].pack("SCCL")
      program = [filter.bytesize / 8].pack("Sx6") + [filter].pack("P")
      prctl = x86 ? 157 : 167
      syscall(prctl, 38, 1, 0, 0, 0) # no_new_privs
      syscall(prctl, 22, 2, [program].pack("P").unpack1("J"), 0, 0) # seccomp filter
      exec(*command)
    RUBY
  end

  # A project and, beside it, a writable folder that holds a sentinel.
  def with_sibling(name = "project")
    Dir.mktmpdir("tlruby-sandbox") do |base|
      project, sibling = [name, "sibling"].map { |folder| File.join(base, folder).tap { |path| Dir.mkdir(path) } }
      sentinel = File.join(sibling, "sentinel")
      File.write(sentinel, "keep\n")
      yield project, sibling, sentinel, base
    end
  end

  def quoted(text) = "'#{text.gsub("'", "'\\\\''")}'"

  def bash(id, command) = calls([id, "bash", { "command" => command }])

  # Answers each window that asks until the model's last words are on the
  # screen: +outside+ gives the answers to the windows that ask to leave the
  # sandbox, No once they run out, and +otherwise+ the answers to the others,
  # one for each window that is expected. Returns the texts of the windows that
  # asked to leave.
  def answer_until_done(screen, outside: [], otherwise: [])
    asked = []
    loop do
      screen.wait_until("neither a question nor the end") { asking?(screen) || screen.text.include?("DONE") }
      break unless asking?(screen)

      # Frames come whole.
      standing_still(screen) unless screen.is_a?(Frames)
      prompt = window(screen)
      leaving = outside?(screen, prompt)
      yield(prompt, leaving) if block_given?
      asked << prompt if leaving
      choose(screen, leaving ? outside.shift || "No" : otherwise.shift || flunk("an unexpected window: #{prompt}"))
    end
    assert_empty otherwise, "an expected window never opened"
    asked
  end

  # The text inside the open approval window, or nil when no whole window is
  # drawn. The status line and the conversation behind it are not part of it.
  def window(screen)
    rows = window_rows(screen) or return
    rows.drop(1).grep_v(/\A─/).map(&:strip).join(" ").squeeze(" ")
  end

  # The window that asks to run one call outside the sandbox says so and, being
  # for one run, offers no longer grant.
  def outside?(screen, prompt) = prompt.match?(OUTSIDE) && !offered_choices(screen).include?("This session")

  def asking?(screen) = !marked_choice(screen).nil?

  # Takes +choice+ once the window has been quiet long enough to take keys.
  def choose(screen, choice)
    sleep 0.8
    assert_includes offered_choices(screen), choice, "the window does not offer this answer"
    refute clipped?(screen), "the window does not show all of its call:\n#{screen.text}"
    5.times do
      before = marked_choice(screen)
      break if before == choice

      screen.type(UP)
      screen.wait_until("the choice never moved") { marked_choice(screen) && marked_choice(screen) != before }
    end
    assert_equal choice, marked_choice(screen), "the choice is not on #{choice}"
    before = window(screen)
    screen.key(:enter)
    screen.wait_until("the window never closed") { window(screen) != before }
  end

  def results(server)
    server.requests.flat_map { |request| request.json["messages"] }
          .flat_map { |message| Array(message["content"]).grep(Hash) }
          .select { |block| block["type"] == "tool_result" }
          .uniq { |block| block["tool_use_id"] }
          .to_h { |block| [block["tool_use_id"], JSON.generate(block["content"])] }
  end

  def lines(path) = File.exist?(path) ? File.readlines(path, chomp: true) : []

  def assert_untouched(sibling, sentinel)
    assert_equal "keep\n", File.read(sentinel), "a write got out of the project"
    assert_equal ["sentinel"], Dir.children(sibling), "something appeared beside the project"
  end

  # Frames of a terminal: one at a time, the next only when a wait looks again.
  Frames = Struct.new(:frames, :sent) do
    def text = frames.first
    def lines = text.lines(chomp: true)
    def type(keys) = sent << keys
    def key(name) = sent << name

    def wait_until(message)
      until yield
        raise Minitest::Assertion, message if frames.size == 1

        frames.shift
      end
    end
  end

  def drawn(selected, body: "Run this command?", choices: ["Once", "This session", "Always", "No"],
            status: "Waiting for your answer", above: "")
    rows = choices.map { |choice| boxed("#{choice == selected ? "→" : " "} #{choice}") }
    [above, "── Approve this call? #{"─" * 10}", boxed(body), "─" * 32, *rows, "─" * 32, status].join("\n")
  end

  def boxed(text) = " #{text.ljust(30)} "

  def test_the_harness_does_not_take_a_status_repaint_for_a_closed_window
    screen = Frames.new([drawn("No", status: "Waiting"), drawn("No"), "DONE"], [])
    choose(screen, "No")

    assert_equal "DONE", screen.text, "the answered window was still open"
  end

  def test_the_harness_never_answers_with_a_choice_it_was_not_given
    once_only = %w[Once No]
    screen = Frames.new([drawn("No", choices: once_only), drawn("Once", choices: once_only), "DONE"], [])

    assert_raises(Minitest::Assertion) { choose(screen, "This session") }
    assert_empty screen.sent, "a key was pressed for a choice the window does not offer"
  end

  def test_the_harness_reads_the_kind_of_a_window_from_that_window_alone
    above = "This command ran once more, outside the sandbox."
    frames = ["No", "Always", "This session"].map { |selected| drawn(selected, above: above) }
    screen = Frames.new([*frames, "DONE"], [])

    assert_empty answer_until_done(screen, otherwise: ["This session"])
    assert_equal [UP, UP, :enter], screen.sent
  end

  def test_the_harness_fails_on_a_normal_window_that_no_test_expected
    frames = ["No", "This session", "Once"].map { |selected| drawn(selected) }
    screen = Frames.new([*frames, "DONE"], [])

    assert_raises(Minitest::Assertion, "an unexpected window was accepted without a word") do
      answer_until_done(screen)
    end
  end

  def test_the_harness_never_answers_a_window_that_does_not_show_all_of_its_call
    # What is hidden above is told in the title, what is hidden below in the rule.
    { "── Approve this call? #{"─" * 10}" => "── Approve this call? ── ↑ more ",
      "─" * 32 => "#{"─" * 24} ↓ more " }.each do |whole, clipped|
      hidden = drawn("Once").sub(/^#{Regexp.escape(whole)}$/, clipped)
      assert_includes hidden, clipped
      screen = Frames.new([hidden, "DONE"], [])

      assert_raises(Minitest::Assertion, "a clipped window was answered") { choose(screen, "Once") }
      assert_empty screen.sent, "a key was pressed for a call that was not all shown"
    end
  end

  def test_the_harness_does_not_take_an_arrow_in_the_command_for_the_selection
    frame = drawn("No", body: "render \u2192 Once")
    screen = Frames.new([frame, "DONE"], [])

    assert_raises(Minitest::Assertion, "No was taken for Once") { choose(screen, "Once") }
    refute_includes screen.sent, :enter, "the refusing row was confirmed as Once"
  end

  def test_the_harness_moves_to_its_choice_past_an_arrow_in_the_command
    frames = %w[No Once].map { |selected| drawn(selected, body: "render \u2192 No") }
    screen = Frames.new([*frames, "DONE"], [])
    choose(screen, "Once")

    assert_equal [UP, :enter], screen.sent
  end

  def test_the_harness_reads_no_question_from_the_transcript
    screen = Frames.new(["\u2192 Once is what was said", "DONE"], [])
    refute asking?(screen)

    quoted = Frames.new([drawn("No", above: drawn("Once")), "DONE"], [])
    refute asking?(quoted), "one of two windows was taken for the question"
    assert_raises(Minitest::Assertion) { choose(quoted, "Once") }
    assert_empty quoted.sent
  end

  # A temporary stand-in for the shell, so that a test can change the program
  # tlruby runs without touching a system one.
  def stand_in_shell(path, note = "")
    File.write("#{path}.new", "#!/bin/sh\n#{note}exec /bin/bash \"$@\"\n", perm: 0o755)
    File.rename("#{path}.new", path)
    path
  end

  # tlruby with +shell+ as the program that runs the bash tool's commands.
  def with_shell(shell, launcher)
    File.write(launcher, <<~RUBY, perm: 0o755)
      #!#{RbConfig.ruby}
      # frozen_string_literal: true

      require #{File.expand_path("../../lib/tlruby", __dir__).inspect}
      require #{File.expand_path("../../lib/tlruby/tools/bash", __dir__).inspect}
      TLRuby::Tools::Bash.send(:remove_const, :SHELL)
      TLRuby::Tools::Bash.const_set(:SHELL, #{shell.inspect})
      load #{FakeLLM::EXE.inspect}
    RUBY
    launcher
  end

  # Allows one retry outside the sandbox, after the block has changed what it
  # would run while its window was still waiting.
  def allow_a_retry_after(project, command: FakeLLM::EXE)
    script = "echo attempt >> attempts; echo changed >> ../sibling/sentinel"
    with_screen(bash("one", script), says("DONE"), project: project, command: command, **SIZE) do |screen, _, _|
      ask(ready(screen), "write")
      asked = answer_until_done(screen, outside: ["Once"], otherwise: ["Once"]) { |_, leaving| yield if leaving }

      assert_equal 1, asked.size, "the retry outside the sandbox was not offered once"
    end
  end

  # allium:confined-model-process
  def test_the_retry_window_names_the_program_and_each_argument_with_keys_masked
    with_sibling do |project, _, _, _|
      script = "echo test-key >> attempts\necho changed >> ../sibling/sentinel"
      with_screen(bash("one", script), says("DONE"), project: project, **SIZE) do |screen, _, _|
        ask(ready(screen), "write")
        prompt = answer_until_done(screen, outside: ["No"], otherwise: ["Once"]).fetch(0)

        refute_includes prompt, "test-key", "a key was shown in the window"
        assert_includes prompt, "Working folder: #{File.realpath(project)}"
        assert_includes prompt, "Reason: the sandbox may have blocked this command."
        [TLRuby::Tools::Bash::SHELL, "-c", script.sub("test-key", "[redacted]")].each do |argument|
          assert_includes prompt, JSON.generate(argument), "the window does not show this argument on its own"
        end
      end
    end
  end

  # allium:confined-model-process
  def test_a_shell_changed_while_the_retry_waits_is_not_run_outside
    with_sibling do |project, sibling, sentinel, base|
      shell = stand_in_shell(File.join(base, "shell"))
      launcher = with_shell(shell, File.join(base, "own-shell-tlruby"))
      allow_a_retry_after(project, command: launcher) { stand_in_shell(shell, "# replaced\n") }

      assert_equal ["attempt"], lines(File.join(project, "attempts")), "the changed program ran"
      assert_untouched(sibling, sentinel)
    end
  end

  # allium:confined-model-process
  def test_a_work_folder_moved_while_the_retry_waits_is_not_run_outside
    with_sibling do |project, sibling, sentinel|
      moved = "#{project}.moved"
      allow_a_retry_after(project) do
        File.rename(project, moved)
        Dir.mkdir(project)
      end

      assert_empty Dir.children(project), "the command ran in the folder that took the place"
      assert_equal ["attempt"], lines(File.join(moved, "attempts"))
      assert_untouched(sibling, sentinel)
    end
  end

  # allium:confined-model-process
  def test_the_model_shell_can_write_only_in_the_project
    with_sibling do |project, sibling, sentinel|
      command = "echo inside > made.txt; echo absolute > #{quoted(sentinel)}; echo relative >> ../sibling/sentinel; " \
                "echo new > #{quoted(File.join(sibling, "new"))}"
      with_screen(bash("one", command), says("DONE"), project: project, **SIZE) do |screen, server, _|
        ask(ready(screen), "write")
        asked = answer_until_done(screen, otherwise: ["Once"])

        assert_equal 1, asked.size, "the run outside the sandbox was not offered once and refused"
        assert_equal "inside\n", File.read(File.join(project, "made.txt"))
        assert_untouched(sibling, sentinel)
        assert_match(/sandbox/i, screen.text, "the user was not told of the isolation boundary")
        assert_match(/sibling/, results(server).fetch("one"), "the failed operation was not reported")
        assert_match(/denied|read-only|not permitted/i, results(server).fetch("one"))
      end
    end
  end

  # allium:confined-model-process
  def test_wrapping_preserves_argv_and_process_ownership
    with_sibling("-work 'single' \"double\" é한 $HOME") do |project, sibling, sentinel|
      words = ["two words", "it's \"quoted\"", "é한", "first\nsecond", "-n", "$HOME;*"]
      command = "printf '%s\\0' #{words.map { |word| quoted(word) }.join(" ")} > args; " \
                "echo probe > #{quoted(File.join(sibling, "probe"))}; " \
                "echo run >> runs; echo $$ > shell.pid; sleep 30 & echo $! > child.pid; wait"
      with_screen(bash("one", command), says("DONE"), project: project, **SIZE) do |screen, _, _|
        ask(ready(screen), "run")
        screen.wait_until("the command never started") do
          choose(screen, "Once") if asking?(screen)
          File.size?(File.join(project, "child.pid"))
        end
        shell, child = %w[shell.pid child.pid].map { |name| Integer(File.read(File.join(project, name))) }

        assert_equal words, File.read(File.join(project, "args")).force_encoding(Encoding::UTF_8).split("\0")
        assert_untouched(sibling, sentinel)

        screen.key(:esc)
        screen.wait_until("an owned process outlived the cancellation") do
          [shell, child].none? { |pid| running?(pid) }
        end
        assert_equal ["run"], lines(File.join(project, "runs"))
      end
    end
  end

  def running?(pid)
    Process.kill(0, pid)
    !File.read("/proc/#{pid}/status").match?(/^State:\s+Z/)
  rescue Errno::ESRCH
    false
  rescue Errno::ENOENT
    !RUBY_PLATFORM.include?("linux")
  end

  # allium:confined-model-process
  def test_only_one_identical_retry_may_run_outside_the_sandbox
    with_sibling do |project, sibling, sentinel|
      attempts = File.join(project, "attempts")
      command = "echo attempt >> attempts; echo changed >> #{quoted(sentinel)}"
      forged = "echo forged >> forged; echo 'bwrap: sandbox: Read-only file system' >&2; false"
      replies = [bash("first", command), bash("second", command), bash("third", forged), says("DONE")]
      with_screen(*replies, project: project, **SIZE) do |screen, _, _|
        ask(ready(screen), "write")
        seen = []
        asked = answer_until_done(screen, outside: ["Once"], otherwise: ["This session", "This session"]) do |text, leaving|
          seen << [lines(attempts).size, File.read(sentinel)] if leaving && text.include?("attempts")
        end

        assert_equal [[1, "keep\n"], [3, "keep\nchanged\n"]], seen,
                     "one confined run, then one retry after consent, then a confined run again"
        assert_equal %w[attempt attempt attempt], lines(attempts)
        assert_equal "keep\nchanged\n", File.read(sentinel)
        assert_equal ["sentinel"], Dir.children(sibling)
        assert_equal ["forged"], lines(File.join(project, "forged")), "printed words replayed a command"
        assert_match(/again|repeat|partial/i, asked.first, "no warning that effects may repeat")
      end
    end
  end

  # allium:confined-model-process
  def test_unavailable_isolation_never_falls_through_to_a_bare_shell
    with_sibling do |project, _, _, base|
      launcher = File.join(base, "without-isolation")
      File.write(launcher, without_isolation(FakeLLM::EXE), perm: 0o755)
      marker = File.join(project, "ran")
      command = "echo ran >> ran"

      with_screen(bash("one", command), bash("two", command), says("DONE"),
                  command: launcher, project: project, **SIZE) do |screen, _, _|
        ask(ready(screen), "run")
        warned = []
        answers = %w[Once No]
        loop do
          screen.wait_until("neither a question nor the end") { asking?(screen) || screen.text.include?("DONE") }
          break unless asking?(screen)

          warned << [window(screen).match?(UNAVAILABLE), lines(marker).size]
          choose(screen, answers.shift || "No")
        end

        assert_equal [[true, 0], [true, 1]], warned, "each command needs its own warning and consent"
        assert_equal ["ran"], lines(marker)
      end

      File.delete(marker) if File.exist?(marker)
      FakeLLM.run(bash("one", command), says("DONE")) do |url, server|
        _, error, status = FakeLLM.tlruby(url, "-p", "run", command: launcher, chdir: project,
                                                           home: File.join(base, "home").tap { |path| Dir.mkdir(path) })

        assert_predicate status, :success?, error
        refute_path_exists marker, "no one could be asked, yet the command ran"
        assert_match UNAVAILABLE, results(server).fetch("one")
        refute_match(/Command exited/, results(server).fetch("one"))
      end
    end
  end

  # allium:confined-model-process
  def test_nested_commands_and_symlinks_cannot_write_to_the_sibling
    with_sibling do |project, sibling, sentinel|
      File.symlink(sibling, File.join(project, "link"))
      nested = "echo nested > nested; echo child >> ../sibling/sentinel; echo child > ../sibling/child"
      command = "sh -c #{quoted("sh -c #{quoted(nested)}")}; echo linked >> link/sentinel; " \
                "echo linked > link/linked; ln -s ../sibling later && echo later > later/later; echo end > end"
      with_screen(bash("one", command), says("DONE"), project: project, **SIZE) do |screen, _, _|
        ask(ready(screen), "write")
        answer_until_done(screen, otherwise: ["Once"])

        assert_equal "nested\n", File.read(File.join(project, "nested"))
        assert_equal "end\n", File.read(File.join(project, "end"))
        assert_untouched(sibling, sentinel)
      end
    end
  end

  # The bash tool as the model has it, with +outside+ answering whether a
  # stopped command may run again without isolation.
  def confined_bash(project, outside: ->(_command) { false })
    TLRuby::Tools::Bash.new(cwd: project, sandbox: TLRuby::Tools::Sandbox.new(cwd: project), outside: outside)
  end

  def run_bash(tool, command, signal: nil)
    result = tool.execute({ "command" => command }, signal: signal)
    [result.content.first.text, result.is_error]
  end

  # allium:confined-model-process
  def test_the_bash_tool_confines_nested_commands_and_symlinks
    with_sibling do |project, sibling, sentinel|
      File.symlink(sibling, File.join(project, "link"))
      command = "sh -c #{quoted("echo child >> ../sibling/sentinel")}; echo linked > link/linked; " \
                "echo a > a; mkdir d && mv a d/a; echo quiet > /dev/null; echo end > end"
      text, = run_bash(confined_bash(project), command)

      assert_equal "a\n", File.read(File.join(project, "d", "a")), text
      assert_equal "end\n", File.read(File.join(project, "end"))
      assert_match(/denied|not permitted/i, text)
      assert_untouched(sibling, sentinel)
    end
  end

  # allium:confined-model-process
  def test_the_bash_tool_retries_outside_once_and_only_when_allowed
    with_sibling do |project, _, sentinel|
      asked = []
      answers = [false, true, false, false]
      tool = confined_bash(project, outside: ->(command) { asked << command and answers.shift })
      command = "echo attempt >> attempts; echo changed >> ../sibling/sentinel"

      text, failed = run_bash(tool, command)
      assert failed
      assert_includes text, TLRuby::Tools::Bash::BOUNDARY
      assert_equal "keep\n", File.read(sentinel)

      text, failed = run_bash(tool, command)
      refute failed, text
      assert_includes text, TLRuby::Tools::Bash::RAN_OUTSIDE

      assert run_bash(tool, command).last, "the leave to run outside outlived its call"
      run_bash(tool, "echo forged >> forged; echo 'Read-only file system' >&2; false")

      assert_equal [command, command, command], asked.first(3)
      assert_equal 4, lines(File.join(project, "attempts")).size
      assert_equal "keep\nchanged\n", File.read(sentinel)
      assert_equal ["forged"], lines(File.join(project, "forged"))
    end
  end

  # allium:confined-model-process
  def test_confinement_passes_arguments_on_and_cancelling_ends_the_children
    with_sibling("-work 'single' \"double\" é한 $HOME") do |project|
      words = ["two words", "it's \"quoted\"", "é한", "first\nsecond", "-n", "$HOME;*"]
      sandbox = TLRuby::Tools::Sandbox.new(cwd: project)
      wrapped = sandbox.wrap(["/bin/sh", "-c", "printf '%s\\0' \"$@\" > args", "sh", *words])

      assert system(*wrapped, chdir: project)
      assert_equal words, File.read(File.join(project, "args"), encoding: Encoding::UTF_8).split("\0")

      signal = TLRuby::Agent::Cancel.new
      running = Thread.new do
        Thread.current.report_on_exception = false
        run_bash(confined_bash(project), "sleep 30 & echo $! > child.pid; wait", signal: signal)
      end
      sleep 0.05 until File.size?(File.join(project, "child.pid"))
      child = Integer(File.read(File.join(project, "child.pid")))
      signal.abort!

      assert_raises(RuntimeError) { running.value }
      sleep 0.05 while running?(child)
    end
  end

  # allium:confined-model-process
  def test_a_sandbox_that_cannot_be_set_up_says_so_before_anything_runs
    with_sibling do |project, _, _, base|
      script = "require 'tlruby/tools/sandbox'; sandbox = TLRuby::Tools::Sandbox.new(cwd: Dir.pwd); " \
               "print sandbox.available?, ' '; begin; sandbox.wrap(['true']); " \
               "rescue TLRuby::Tools::Sandbox::Unavailable => e; print e.message; end"
      launcher = File.join(base, "without-isolation")
      lib = File.expand_path("../../lib", __dir__)
      File.write(launcher, without_isolation(RbConfig.ruby, "-I", lib, "-e", script), perm: 0o755)

      output, status = Open3.capture2e(launcher, chdir: project)

      assert_predicate status, :success?, output
      assert_match(/\Afalse .*sandbox is unavailable/i, output)
    end
  end
end
