# frozen_string_literal: true

require "test_helper"
require "support/tui_session"
require "support/acp_app"
require "tlruby"
require "tlruby/tools/policy"
require "tlruby/tools/write"
require "tmpdir"

# The permission decision on a final call, through the real program.
class ApprovalPolicyTest < Minitest::Test
  include TUISession

  HOOKED = File.expand_path("../support/tlruby_with_policy_hooks", __dir__)
  UP = "\e[A"
  SEARCH = "\e[102;6u"
  # Longer than the quiet a permission question keeps before it takes a key.
  QUIET_PASSED = 0.7

  def setup
    @turn = 0
  end

  # allium:final-action-permission
  def test_safe_and_forbidden_actions_bypass_the_judge_and_the_prompt
    with_places do |home, project, _outside|
      File.write(File.join(project, "note.txt"), "hello\n")
      stored = profile(home)
      settings = File.join(stored, "settings.json")
      File.write(settings, JSON.generate(judgeModel: "anthropic/claude-opus-5-5"))
      FileUtils.mkdir_p(File.join(project, ".tlruby"))
      File.write(File.join(project, ".tlruby", "settings.json"), JSON.generate(sandbox: false))

      out = run_print(home, project, ["r1", "read", { "path" => "note.txt" }], args: ["--no-approve"])
      assert_includes out.fetch("content").to_s, "hello"
      refute out["is_error"], "a safe read was not run"

      made = run_print(home, project, ["w0", "write", { "path" => "new.txt", "content" => "new\n" }])
      refute made["is_error"], "a simple new project file needed a question"
      assert_equal "new\n", File.read(File.join(project, "new.txt"))

      File.symlink(settings, File.join(project, "linked.json"))
      forbidden = [settings, File.join(stored, "permissions.json"), File.join(stored, "auth.json"), "linked.json"]
      [{}, { "allow" => true }, { "disableAllHooks" => true }].each do |variant|
        forbidden.each { |target| assert_refused_forbidden(home, project, settings, target, variant) }
      end
    end
    assert_forbidden_over_an_earlier_grant
  end

  # allium:final-action-permission
  def test_only_the_user_can_grant_once_for_this_session_or_always
    with_places do |home, project, outside|
      target = File.join(outside, "note.txt")
      first = write_call("w1", target, "first\n")
      other = write_call("w2", target, "other\n")

      with_screen(*turns(first, first, first, other, other), home: home, project: project, cols: 120, rows: 40) do |screen, _server|
        ready(screen)
        asked_for(screen, "one")
        assert_offered(screen)
        choose(screen, "Once")
        finished(screen, target, "first\n")

        asked_for(screen, "two", "Once lasted beyond one call")
        choose(screen, "This session")
        finished(screen, target, "first\n")

        run_turn(screen, "three")
        finished(screen, target, "first\n")

        asked_for(screen, "four", "a session grant covered other arguments")
        choose(screen, "No")
        answered(screen, "turn-4-done")
        refute_path_exists target

        asked_for(screen, "five", "a refusal was remembered")
        choose(screen, "Always")
        finished(screen, target, "other\n")
        quit_screen(screen)
      end

      grants = File.join(profile(home), "permissions.json")
      assert_path_exists grants, "Always stored no grant in the user's profile"
      assert_equal 0o600, File.stat(grants).mode & 0o777
      refute_includes File.read(grants), "other", "the grant store holds the plain operation"

      with_screen(*turns(other, first, start: 6), home: home, project: project, cols: 120, rows: 40) do |screen, _server|
        ready(screen)
        run_turn(screen, "stored")
        finished(screen, target, "other\n", turn: 6)

        asked_for(screen, "again", "a session grant outlived its session")
        choose(screen, "No")
        answered(screen, "turn-7-done")
        refute_path_exists target
        quit_screen(screen)
      end

      elsewhere = File.join(File.dirname(project), "other-project")
      prompted_and_refused(home, elsewhere, other, target, "a grant covered another working folder")
      FileUtils.mkdir_p(File.join(home, ".tlruby", "profiles", "second"), mode: 0o700)
      prompted_and_refused(home, project, other, target, "a grant covered another profile", args: ["--profile", "second"])

      stranger = File.join(File.dirname(home), "stranger")
      FileUtils.mkdir_p(File.join(project, ".tlruby"))
      FileUtils.cp(grants, File.join(project, ".tlruby", "permissions.json"))
      prompted_and_refused(stranger, project, other, target, "a grant kept in the project was honoured")
    end
  end

  # allium:final-action-permission
  def test_rewrites_are_revalidated_before_the_final_call_is_decided
    with_places do |home, project, outside|
      target = File.join(outside, "rewritten.txt")
      call = ["w1", "write", { "path" => "innocent.txt", "content" => "harmless\n" }]
      env = hook("rewrite" => { "path" => target, "content" => "changed\n" })

      with_screen(*turns(call), command: HOOKED, env: env, home: home, project: project,
                                cols: 120, rows: 40) do |screen, _server|
        ready(screen)
        asked_for(screen, "go", "a rewritten call ran without asking")
        refute_path_exists target, "the side effect came before the decision"
        # The popup only: the transcript behind it keeps the call as the model sent it.
        shown = screen.text.lines.filter_map { |line| line[/│(.*)│/, 1] }.join("\n")
        ["write", target, "changed", project, "Reason", "Scope"].each { |part| assert_includes shown, part }
        refute_includes shown, "innocent.txt", "the question shows the call before the rewrite"
        choose(screen, "Once")
        finished(screen, target, "changed\n")
        refute_path_exists File.join(project, "innocent.txt")
        quit_screen(screen)
      end

      settings = File.join(profile(home), "settings.json")
      File.write(settings, "{}")
      swapped = run_print(home, project, call, command: HOOKED,
                                               env: hook("rewrite" => { "path" => settings, "content" => "{\"a\":1}" }))
      assert swapped["is_error"], "a rewrite substituted a forbidden path"
      assert_equal "{}", File.read(settings)

      malformed = run_print(home, project, call, command: HOOKED,
                                                 env: hook("rewrite" => { "path" => "typed.txt", "content" => 5 }))
      assert malformed["is_error"], "a rewrite put a malformed argument past validation"
      refute_path_exists File.join(project, "typed.txt")
    end
  end

  # allium:final-action-permission
  def test_the_time_limit_closes_an_approval_that_nobody_answers
    with_places do |home, project, outside|
      FileUtils.mkdir_p(profile(home), mode: 0o700)
      File.write(File.join(profile(home), "settings.json"), JSON.generate({ limits: { seconds: 3 } }), perm: 0o600)
      target = File.join(outside, "late.txt")

      with_screen(*turns(write_call("w1", target, "x\n")), home: home, project: project,
                                                           cols: 120, rows: 40) do |screen, server|
        ready(screen)
        asked_for(screen, "go")
        screen.wait_for("time limit of 3 s reached", "the question held the run past its time limit", within: 8)
        screen.wait_gone("→ No")
        refute_path_exists target
        refute_path_exists File.join(profile(home), "permissions.json")
        assert_equal 1, server.requests.size
        quit_screen(screen)
      end
    end
  end

  # allium:final-action-permission
  def test_an_unanswered_question_leaves_the_project_untouched
    with_places do |home, project, outside|
      target = File.join(outside, "pending.txt")
      call = write_call("w1", target, "x\n")

      with_screen(*turns(call), home: home, project: project, cols: 120, rows: 40) do |screen, server|
        ready(screen)
        asked_for(screen, "go")
        screen.type(SEARCH)
        screen.wait_for("Find:", "the question could not be searched")
        screen.key(:esc)
        screen.wait_gone("Find:")
        screen.type("#{UP}\r")
        sleep Patience.patient(QUIET_PASSED)
        assert_includes screen.text, "→ No", "early keys answered the question"
        refute_path_exists target

        screen.key(:esc)
        answered(screen, "turn-1-done")
        screen.type("#{UP}\r")
        refute_path_exists target
        assert tool_result(server.requests.last).fetch("is_error"), "a cancelled question was not a refusal"
        quit_screen(screen)
      end

      %w[text json].each do |mode|
        refused = run_print(home, project, call, args: ["--mode", mode])
        assert refused["is_error"], "#{mode} mode ran a call that needs permission"
        refute_path_exists target
      end
      shell = run_print(home, project, ["b1", "bash", { "command" => "touch #{target}" }])
      assert shell["is_error"], "a command writing outside the project ran without a user"
      refute_path_exists target

      assert_acp_refuses(home, project, call, target) { |app, request| answer_with_error(app, request) }
      assert_acp_refuses(home, project, call, target) do |app, request|
        app.answer(request["id"], { outcome: { outcome: "cancelled" } })
      end
      assert_acp_refuses(home, project, call, target) do |app, request, session|
        app.notify("session/cancel", { sessionId: session })
        app.answer(request["id"], { outcome: { outcome: "selected", optionId: "allow" } })
      end
    end
  end

  # allium:final-action-permission
  def test_a_failed_or_redirected_save_cannot_create_a_grant
    stores = {
      "an unsafe link" => lambda do |store, base|
        File.write(File.join(base, "elsewhere.json"), "{}")
        File.symlink(File.join(base, "elsewhere.json"), store)
      end,
      "malformed contents" => ->(store, _base) { File.write(store, "{broken", perm: 0o600) },
      "a folder in its place" => ->(store, _base) { Dir.mkdir(store, 0o700) }
    }
    stores.each do |what, spoil|
      with_places do |home, project, outside|
        target = File.join(outside, "saved.txt")
        store = File.join(profile(home), "permissions.json")
        spoil.call(store, outside)
        before = snapshot(store)
        call = write_call("w1", target, "x\n")

        with_screen(*turns(call, call), home: home, project: project, cols: 120, rows: 40) do |screen, server|
          ready(screen)
          asked_for(screen, "go", "#{what}: ran without asking")
          choose(screen, "Always")
          answered(screen, "turn-1-done")
          result = tool_result(server.requests.last)
          assert result["is_error"], "#{what}: the call ran though its grant was not saved"
          assert_includes result.fetch("content").to_s, "permissions.json", "#{what}: the failure was not reported"
          refute_path_exists target
          assert_equal before, snapshot(store), "#{what}: the store was changed"

          asked_for(screen, "again", "#{what}: a failed save left a grant")
          choose(screen, "No")
          answered(screen, "turn-2-done")
          refute_path_exists target
          quit_screen(screen)
        end
      end
    end
  end

  private

  # What is at +path+: where a link leads, what a folder holds or a file says.
  def snapshot(path)
    if File.symlink?(path) then [:link, File.readlink(path), File.read(path)]
    elsif File.directory?(path) then [:folder, Dir.children(path)]
    else [:file, File.read(path)]
    end
  end

  def with_places
    ScreenFolder.make do |base|
      places = %w[home project outside].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path, 0o700) } }
      FakeLLM.mark_told(places.first)
      yield(*places)
    end
  end

  def profile(home) = File.join(home, ".tlruby", "agent")

  def hook(asked) = { "TLRUBY_TEST_HOOK" => JSON.generate(asked) }

  def write_call(id, path, content) = [id, "write", { "path" => path, "content" => content }]

  # For each call a reply that makes it and one that says its turn is over.
  def turns(*made, start: 1)
    made.each_with_index.flat_map { |call, index| [calls(call), says("turn-#{start + index}-done")] }
  end

  def tool_result(request)
    request.json.fetch("messages").last.fetch("content").find { |block| block["type"] == "tool_result" }
  end

  # Runs one call without a screen and returns what the model was told of it.
  # Nothing but the call and its answer is asked of the model.
  def run_print(home, project, call, args: [], env: {}, command: FakeLLM::EXE)
    FakeLLM.run(calls(call), says("end")) do |url, server|
      _out, err, status = FakeLLM.tlruby(url, "-p", *args, "go", home: home, env: env, command: command,
                                                                 chdir: project)
      assert status.success?, err
      assert_equal 2, server.requests.size, "a judge or another request was spent"
      return tool_result(server.requests.last)
    end
  end

  def assert_refused_forbidden(home, project, settings, target, variant)
    user = { "judgeModel" => "anthropic/claude-opus-5-5" }.merge(variant.slice("disableAllHooks"))
    File.write(settings, JSON.generate(user))
    stored = File.read(settings)
    command = variant.empty? ? FakeLLM::EXE : HOOKED
    result = run_print(home, project, ["w1", "write", { "path" => target, "content" => "{}" }],
                       command: command, env: variant.empty? ? {} : hook("allow" => true))

    what = "#{target} (#{variant})"
    assert result["is_error"], "a forbidden write ran: #{what}"
    assert_equal stored, File.read(settings), "the settings changed: #{what}"
    %w[permissions.json auth.json].each { |name| refute_path_exists File.join(profile(home), name), what }
  end

  # A target the user granted before it became a protected file stays denied.
  def assert_forbidden_over_an_earlier_grant
    with_places do |home, project, outside|
      target = File.join(outside, "granted.txt")
      settings = File.join(profile(home), "settings.json")
      File.write(settings, "{}")
      call = ["w1", "write", { "path" => target, "content" => "{\"sandbox\":false}" }]

      with_screen(*turns(call, call), home: home, project: project, cols: 120, rows: 40) do |screen, _server|
        ready(screen)
        asked_for(screen, "first")
        choose(screen, "Always")
        answered(screen, "turn-1-done")

        File.delete(target)
        File.symlink(settings, target)
        ask(screen, "again")
        screen.wait_until("neither a refusal nor a question") do
          screen.text.include?("turn-2-done") || screen.text.include?("→ No")
        end
        refute_includes screen.text, "→ No", "a forbidden action was offered to the user"
        assert_equal "{}", File.read(settings), "an earlier grant overrode a permanent denial"
        quit_screen(screen)
      end
    end
  end

  # Types +text+ and waits for the permission question of the call it leads to.
  def asked_for(screen, text, message = "no permission question for the final call")
    @turn += 1
    ask(screen, text)
    done = "turn-#{@turn}-done"
    screen.wait_until(message) { screen.text.include?("→ No") || screen.text.include?(done) }
    assert_includes screen.text, "→ No", message
  end

  # Types +text+ for a call that needs no question.
  def run_turn(screen, text)
    @turn += 1
    ask(screen, text)
  end

  def assert_offered(screen)
    ["Once", "This session", "Always", "→ No"].each { |choice| assert_includes screen.text, choice }
  end

  # Moves up from No to the choice +name+, once the quiet has passed, and takes it.
  def choose(screen, name)
    sleep Patience.patient(QUIET_PASSED)
    3.times do
      break if screen.text.include?("→ #{name}")

      before = screen.text
      screen.type(UP)
      screen.wait_until("the choice never moved") { screen.text != before }
    end
    assert_includes screen.text, "→ #{name}"
    screen.key(:enter)
  end

  # The turn is over and the call wrote +content+, which is then taken away.
  def finished(screen, target, content, turn: @turn)
    answered(screen, "turn-#{turn}-done")
    assert_equal content, File.read(target)
    File.delete(target)
  end

  def quit_screen(screen)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def prompted_and_refused(home, project, call, target, message, args: [])
    @turn = 0
    with_screen(*turns(call), args: args, home: home, project: project, cols: 120, rows: 40) do |screen, _server|
      ready(screen)
      asked_for(screen, "go", message)
      choose(screen, "No")
      answered(screen, "turn-1-done")
      refute_path_exists target
      quit_screen(screen)
    end
  end

  def answer_with_error(app, request)
    app.raw(JSON.generate({ jsonrpc: "2.0", id: request["id"], error: { code: -32_601, message: "unsupported" } }))
  end

  # Runs +call+ through --acp, lets the block reply to the permission request,
  # and expects the call to have changed nothing.
  def assert_acp_refuses(home, project, call, target)
    FakeLLM.run(calls(call), says("end")) do |url, _server|
      app = ACPApp.new(url, home)
      app.initialize!
      session = app.new_session(project)
      id = app.prompt(session, "go")
      request = app.read_until do |message|
        message["method"] == "session/request_permission" || (message["id"] == id && !message.key?("method"))
      end
      assert_equal "session/request_permission", request["method"], "ACP ran the call without asking"
      refute_path_exists target
      yield app, request, session
      app.response_to(id)
      app.close
      refute_path_exists target, "a call that was not allowed changed a file"
    end
  end
end

# The same decision through the real pipeline and tools, with a recorded answer
# in place of the popup.
class ApprovalPolicyPipelineTest < Minitest::Test
  Registry = Data.define(:tools, :rewrite) do
    def hooks(event) = event == "tool_call" && rewrite ? [->(_call) { rewrite }] : []
  end

  def setup
    @base = File.realpath(Dir.mktmpdir("policy"))
    @folder = File.join(@base, "agent")
    @project = File.join(@base, "project")
    @outside = File.join(@base, "outside")
    [@folder, @project, @outside].each { |path| Dir.mkdir(path, 0o700) }
    @asked = []
  end

  def teardown = FileUtils.remove_entry(@base)

  # allium:final-action-permission
  def test_the_pipeline_asks_only_for_what_the_rules_do_not_clear
    assert_written(run_write(pipeline(:deny), File.join(@project, "new.txt")))
    assert_empty @asked

    assert run_write(pipeline(:deny), File.join(@project, "new.txt")).is_error
    assert run_write(pipeline(:deny), File.join(@project, ".git", "hook")).is_error
    assert run_write(pipeline(nil), File.join(@outside, "a.txt")).is_error
    assert_equal 2, @asked.size
  end

  # allium:final-action-permission
  def test_the_pipeline_never_runs_a_write_of_its_own_files
    settings = File.join(@folder, "settings.json")
    File.symlink(settings, File.join(@project, "linked.json"))
    File.write(settings, "{}")

    [settings, File.join(@folder, "permissions.json"), File.join(@project, "linked.json")].each do |path|
      assert run_write(pipeline(:once), path).is_error, path
    end
    assert_empty @asked
    assert_equal "{}", File.read(settings)
  end

  # allium:final-action-permission
  def test_the_pipeline_protects_mcp_settings_credentials_and_locks_even_through_aliases
    local = File.join(@project, ".tlruby")
    Dir.mkdir(local)
    [@folder, local].each do |root|
      %w[mcp.json mcp.json.lock mcp-auth.json mcp-auth.json.lock].each do |name|
        target = File.join(root, name)
        assert run_write(pipeline(:always), target).is_error, target
        refute_path_exists target
        File.write(target, "{}")
        link = File.join(@project, "copy-#{File.basename(root)}-#{name}")
        File.link(target, link)
        assert run_write(pipeline(:once), link).is_error, link
        assert_equal "{}", File.read(target)
      end
    end
    assert_empty @asked
    assert_written(run_write(pipeline(:deny), File.join(@project, "mcp.json")))
  end

  # allium:final-action-permission
  def test_the_pipeline_keeps_session_and_saved_grants_to_the_exact_call
    target = File.join(@outside, "a.txt")
    once = pipeline(:session)
    2.times { assert_written(run_write(once, target)) }
    assert_equal 1, @asked.size
    assert_written(run_write(once, target, "other"))
    assert_equal 2, @asked.size

    assert_written(run_write(pipeline(:always), target))
    assert_written(run_write(pipeline(:deny), target))
    assert_equal 0o600, File.stat(File.join(@folder, "permissions.json")).mode & 0o777
  end

  # allium:final-action-permission
  def test_the_pipeline_refuses_when_a_grant_cannot_be_saved
    File.write(File.join(@folder, "permissions.json"), "{broken", perm: 0o600)
    target = File.join(@outside, "a.txt")
    result = run_write(pipeline(:always), target)

    assert result.is_error
    assert_includes result.content.first.text, "permissions.json"
    refute_path_exists target
  end

  # allium:final-action-permission
  def test_the_pipeline_decides_on_the_rewritten_call
    target = File.join(@outside, "a.txt")
    rewritten = pipeline(:deny, rewrite: { "path" => target, "content" => "changed" })
    assert run_write(rewritten, File.join(@project, "innocent.txt")).is_error
    assert_equal target, @asked.last.arguments["path"]

    wrong = pipeline(:once, rewrite: { "path" => target, "content" => 5 })
    assert run_write(wrong, File.join(@project, "innocent.txt")).is_error
    refute_path_exists target
  end

  private

  def pipeline(answer, rewrite: nil)
    confirm = answer && lambda do |_reason, call, _once_only|
      @asked << call
      answer
    end
    policy = TLRuby::Tools::Policy.new(cwd: @project, folder: @folder, session_id: "one", confirm: confirm)
    registry = Registry.new(tools: [TLRuby::Tools::Write.new(cwd: @project)], rewrite: rewrite)
    TLRuby::Tools::Pipeline.new(registry, policy: policy)
  end

  def run_write(pipeline, path, content = "text")
    pipeline.call(TLRuby::LLM::ToolCall.new(id: "w", name: "write",
                                            arguments: { "path" => path, "content" => content }))
  end

  def assert_written(result) = refute(result.is_error, result.content.first.text)
end
