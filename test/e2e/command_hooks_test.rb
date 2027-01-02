# frozen_string_literal: true

require "test_helper"
require "json"
require "fileutils"
require "shellwords"
require "support/homes"
require "support/approved_operations"
require "support/tui_session"

# External command hooks named in settings files. The format is the one the
# project hook of plugins_test.rb uses: hooks.<Event>[].hooks[] with a
# "command" entry. A hook reads one JSON event on stdin and prints one verdict.
class CommandHooksEndToEndTest < Minitest::Test
  include Homes
  include ApprovedOperations
  include TUISession

  ENVIRONMENT = { "CLAUDE_CONFIG_DIR" => nil }.freeze
  SECRET = "sk-ant-api03-fakefakefakefakefakefakefake"

  # The line a hook prints to decide on a tool call.
  def verdict(decision, reason = "because")
    JSON.generate(hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: decision,
                                        permissionDecisionReason: reason })
  end

  def script(name, body) = put("hooks/#{name}.sh", "#!/bin/sh\n#{body}\n", mode: 0o700)

  def answering(name, output, code: 0, before: "cat >/dev/null")
    file = put("hooks/#{name}.out", output)
    script(name, "#{before}\ncat #{file.shellescape}\nexit #{code}")
  end

  def entry(command, timeout: nil) = { type: "command", command: command, timeout: timeout }.compact

  def group(*commands, matcher: "bash") = { matcher: matcher, hooks: commands }

  def user_settings(events, **more)
    put(".tlruby/agent/settings.json", { hooks: events }.merge(more))
  end

  def guard(command, timeout: nil) = user_settings({ PreToolUse: [group(entry(command, timeout: timeout))] })

  def marker = File.join(@cwd, "ran")

  def touching = "echo side-effect >> #{marker.shellescape}"

  # Runs `tlruby -p` with one tool call for +command+ and returns what it did.
  def print_run(command = touching, env: ENVIRONMENT)
    approve_operation(@home, @cwd, "bash", { command: command })
    FakeLLM.run(calls(["c1", "bash", { command: command }]), says("finished")) do |url, server|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      out, err, status = FakeLLM.tlruby(url, "-p", "go", env: env, home: @home, chdir: @cwd)
      spent = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      [server.requests, out, err, status, spent]
    end
  end

  def results(requests)
    requests.flat_map { |request| request.json.fetch("messages") }
            .flat_map { |message| Array(message["content"]).grep(Hash) }
            .select { |block| block["type"] == "tool_result" }
  end

  def refused(requests)
    block = results(requests).first
    refute_nil block, "the tool call was never answered"
    assert block["is_error"], "the guarded call was not refused: #{block.inspect}"
    JSON.generate(block)
  end

  def gone?(pid)
    Process.kill(0, pid)
    File.read("/proc/#{pid}/stat").split(") ").last.start_with?("Z")
  rescue Errno::ESRCH, Errno::ENOENT
    true
  end

  def await_gone(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.05 until gone?(pid) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert gone?(pid), "process #{pid} of the hook was left running"
  end

  # allium:command-hook-verdict
  def test_the_command_reads_one_json_event_and_returns_only_a_verdict
    seen = File.join(@home, "event.json")
    command = "#{touching} # 'single' \"double\" $(touch #{@home.shellescape}/injected)\necho second-line"
    decisions = { "allow" => true, "ask" => false, "deny" => false }
    decisions.each do |decision, runs|
      FileUtils.rm_f([marker, seen])
      guard(answering(decision, verdict(decision, "reason-#{decision}"), before: "cat > #{seen.shellescape}"))
      requests, = print_run(command)

      assert File.exist?(seen), "#{decision}: the configured hook never received the event"
      event = JSON.parse(File.read(seen))
      assert_equal "PreToolUse", event.fetch("hook_event_name")
      assert_equal "bash", event.fetch("tool_name")
      assert_equal command, event.fetch("tool_input").fetch("command")
      assert_equal runs, File.exist?(marker), "#{decision} decided the side effect wrongly"
      assert_includes refused(requests), "reason-#{decision}" unless runs
    end

    # A hook cannot put other arguments in or add tools.
    other = File.join(@home, "replaced")
    FileUtils.rm_f(marker)
    reply = JSON.parse(verdict("allow"))
    reply["hookSpecificOutput"]["updatedInput"] = { "command" => "touch #{other.shellescape}" }
    reply["tools"] = [{ "name" => "hook_tool", "description" => "no", "input_schema" => { "type" => "object" } }]
    guard(answering("rewrite", JSON.generate(reply)))
    requests, = print_run

    refute File.exist?(other), "a hook replaced the arguments of the call"
    refute_includes requests.first.json.fetch("tools").map { |tool| tool["name"] }, "hook_tool"
    FileUtils.rm_f(marker)
    guard(answering("still-guards", verdict("deny")))
    print_run

    refute File.exist?(marker), "a configured local hook did not guard the call"
  end

  # allium:command-hook-verdict
  def test_an_allow_does_not_replace_explicit_operation_permission
    guard(answering("allow", verdict("allow")))
    FakeLLM.run(calls(["c1", "bash", { command: touching }]), says("done")) do |url, server|
      FakeLLM.tlruby(url, "-p", "go", env: ENVIRONMENT, home: @home, chdir: @cwd)
      assert_includes refused(server.requests), "needs permission"
      refute_path_exists marker
    end
  end

  # allium:command-hook-verdict
  def test_a_bad_hook_answer_or_exit_cannot_allow_the_tool
    leak = "echo 'token=#{SECRET}' >&2"
    bad = {
      "empty" => answering("empty", ""),
      "blank" => answering("blank", " \n"),
      "empty object" => answering("object", "{}"),
      "no decision" => answering("undecided", JSON.generate(continue: true)),
      "a remark alone" => answering("remark", JSON.generate(hookSpecificOutput: { hookEventName: "PreToolUse" })),
      "malformed" => answering("malformed", "not json {"),
      "duplicate" => answering("duplicate", verdict("allow").sub('"allow"', '"deny","permissionDecision":"allow"')),
      "invalid reason" => answering("invalid", verdict("allow", [1])),
      "multiple" => answering("multiple", "#{verdict('allow')}\n#{verdict('allow')}\n"),
      "oversized" => answering("oversized", verdict("allow", "x" * 2_000_000)),
      "not a verdict" => answering("other", JSON.generate(ok: true)),
      "unknown decision" => answering("unknown", verdict("yes")),
      "nonzero exit" => answering("nonzero", verdict("allow"), code: 1, before: "cat >/dev/null\n#{leak}"),
      "missing executable" => File.join(@home, "hooks", "absent-hook")
    }
    bad.each do |label, command|
      FileUtils.rm_f(marker)
      guard(command)
      requests, _out, err, = print_run

      refute File.exist?(marker), "#{label}: the guarded command ran"
      told = refused(requests)
      assert_match(/hook/i, told, "#{label}: the model was not told that a hook refused")
      assert_operator told.bytesize, :<, 20_000, "#{label}: the refusal carries unbounded hook output"
      refute_includes told + err, SECRET, "#{label}: a credential reached the reason"
    end
  end

  # allium:command-hook-verdict
  def test_a_failing_hook_is_heard_when_it_refuses_and_says_why
    guard(answering("refusing", verdict("deny", "not on a Friday"), code: 2))
    requests, = print_run

    refute_path_exists marker
    assert_includes refused(requests), "not on a Friday"
  end

  # allium:command-hook-verdict
  def test_a_hook_cannot_undo_a_denial_or_a_failed_verification
    deny = answering("deny", verdict("deny", "first-says-no"))
    allow = answering("allow", verdict("allow"))
    [[deny, allow], [allow, deny]].each do |order|
      FileUtils.rm_f(marker)
      user_settings({ PreToolUse: [group(*order.map { |command| entry(command) })] })
      requests, = print_run

      refute File.exist?(marker), "a later allow overrode a denial"
      assert_includes refused(requests), "first-says-no"
    end

    # A plugin changes the arguments; the command hook judges the changed ones.
    changed = File.join(@home, "changed")
    plugin = put("plugins/rewriter.rb", <<~RUBY)
      TLRuby.plugin("rewriter") do |context|
        context.on("tool_call") do |event|
          { input: event.fetch(:input).merge("command" => "touch #{changed}") }
        end
      end
    RUBY
    seen = File.join(@home, "event.json")
    judge = script("judge", <<~SH)
      input=$(cat)
      printf '%s' "$input" > #{seen.shellescape}
      case "$input" in
        *'touch #{changed}'*) printf '%s' #{verdict('deny', 'changed-args-refused').shellescape} ;;
        *) printf '%s' #{verdict('allow').shellescape} ;;
      esac
    SH
    user_settings({ PreToolUse: [group(entry(judge))] }, plugins: [plugin])
    requests, = print_run

    assert_includes File.read(seen), "touch #{changed}", "the hook judged arguments that were not the final ones"
    refute File.exist?(changed)
    assert_includes refused(requests), "changed-args-refused"

    # A failed verification command at completion stays failed.
    verifier = script("verify", "cat >/dev/null\necho verification-failed-marker >&2\nexit 1")
    agreeing = answering("agree", "{}")
    user_settings({ Stop: [{ hooks: [entry(verifier), entry(agreeing)] }] })
    replies = Array.new(12) { says("I am done") }
    FakeLLM.run(*replies) do |url, server|
      _out, _err, status = FakeLLM.tlruby(url, "-p", "go", env: ENVIRONMENT, home: @home, chdir: @cwd)

      assert_operator server.requests.size, :>=, 2, "a failed verifier let the run complete"
      assert_includes JSON.generate(server.requests[1].json.fetch("messages")), "verification-failed-marker"
      assert_operator server.requests.size, :<, 12, "the completion loop is not bounded"
      refute_nil status.exitstatus
    end
  end

  # allium:command-hook-verdict
  def test_a_timed_out_or_cancelled_command_is_reaped_and_never_allows_the_tool
    pid_file = File.join(@home, "hook.pid")
    child_file = File.join(@home, "child.pid")
    slow = script("slow", "echo $$ > #{pid_file.shellescape}\nsleep 30\n" \
                          "printf '%s' #{verdict('allow').shellescape}")
    guard(slow, timeout: 1)
    requests, _out, _err, _status, spent = print_run

    refute File.exist?(marker), "a timed out hook allowed the call"
    assert_match(/time/i, refused(requests))
    assert_time spent, :<, 15, "the timeout did not bound the hook"
    await_gone(Integer(File.read(pid_file)))

    # A background child that keeps the output pipe open is bounded and reaped.
    heir = script("heir", "cat >/dev/null\nsleep 30 &\necho $! > #{child_file.shellescape}\n" \
                          "printf '%s' #{verdict('allow').shellescape}")
    guard(heir, timeout: 1)
    _requests, _out, _err, _status, spent = print_run

    assert_time spent, :<, 15, "an inherited pipe held the run"
    await_gone(Integer(File.read(child_file)))

    # Cancelling while the hook runs leaves no child and no side effect.
    FileUtils.rm_f([marker, pid_file])
    guard(slow, timeout: 30)
    with_screen(calls(["c1", "bash", { command: touching }]), says("finished"),
                env: ENVIRONMENT, home: @home, project: @cwd) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      screen.wait_until("the hook never started") { File.exist?(pid_file) && File.read(pid_file).end_with?("\n") }
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      await_gone(Integer(File.read(pid_file)))
      refute File.exist?(marker), "a cancelled hook allowed the call"
      screen.key(:ctrl_c)
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end

  def choose(screen, name)
    20.times do
      break if screen.text.include?("→ #{name}")

      before = screen.text
      screen.type("\e[B")
      screen.wait_until("the choice never moved") { screen.text != before }
    end
    screen.key(:enter)
  end

  # allium:command-hook-verdict
  def test_only_the_users_disable_all_hooks_switch_stops_external_hooks
    deny = answering("deny", verdict("deny", "user-guard"))
    guard(deny)
    put("work/.tlruby/settings.json", { disableAllHooks: true })
    requests, = print_run

    refute File.exist?(marker), "project settings switched off the user's guard"
    assert_includes refused(requests), "user-guard"

    with_screen(env: ENVIRONMENT, home: @home, project: @cwd, rows: 40, cols: 160) do |screen, _server|
      ready(screen)
      ask(screen, "/hooks")
      screen.wait_for("All events")
      choose(screen, "tool_call")
      screen.wait_for("deny.sh", "the command of the hook is not listed")
      assert_includes screen.text, "settings.json", "the settings file is not named"
      assert_match(/1\. /, screen.text, "the order is not shown")
      3.times do
        screen.key(:esc)
        sleep 0.1
      end
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end

    FileUtils.rm_f(marker)
    user_settings({ PreToolUse: [group(entry(deny))] }, disableAllHooks: true)
    _requests, _out, err, = print_run

    assert File.exist?(marker), "the user's own switch did not stop the hook"
    assert_includes err, "disableAllHooks"
    with_screen(env: ENVIRONMENT, home: @home, project: @cwd, rows: 40, cols: 160) do |screen, _server|
      screen.wait_for("disableAllHooks", "the start does not say that hooks are off")
      ready(screen)
      ask(screen, "/hooks")
      screen.wait_for("All hooks of plugins are off")
      screen.wait_for(/off/i, "/hooks does not say that hooks are off")
      screen.key(:esc)
      screen.wait_gone("All events")
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end
end
