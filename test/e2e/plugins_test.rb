# frozen_string_literal: true

require "test_helper"
require "support/acp_app"
require "support/approved_operations"
require "support/homes"
require "support/tui_session"

# Ruby plugins found on disk, watched through the real tlruby and the fake model.
# Plugin files take two forms: a block given to TLRuby.plugin, and a class named
# after its file that has `name` and `apply(context)`.
class PluginsTest < Minitest::Test
  include ApprovedOperations
  include Homes
  include TUISession

  ENVIRONMENT = { "CLAUDE_CONFIG_DIR" => nil }.freeze
  QUIET_PAST = 0.8

  def setup
    super
    put("work/.git/HEAD", "ref: refs/heads/main\n")
  end

  # allium:ruby-plugins-at-boot
  def test_both_ruby_forms_register_tools_and_hooks_on_the_first_request
    approve_operation(@home, @cwd, "block_tool", {})
    approve_operation(@home, @cwd, "class_tool", {})
    put(".tlruby/plugins/from_block.rb", block_plugin("from_block", tool("block_tool") + hook("block")))
    put(".tlruby/plugins/from_class.rb", class_plugin("FromClass", "from_class", tool("class_tool") + hook("class")))

    out, err, status, requests = printed(calls(["a", "block_tool", {}], ["b", "class_tool", {}]), says("done"))

    assert_equal 0, status.exitstatus, err
    assert_includes out, "done"
    assert_includes tool_names(requests.first), "block_tool"
    assert_includes tool_names(requests.first), "class_tool"
    results = JSON.generate(tool_results(requests.last))
    assert_includes results, "block_tool says"
    assert_includes results, "class_tool says"
    assert_equal %w[block block class class], log.sort
  end

  # allium:ruby-plugins-at-boot
  def test_reloading_a_mod_replaces_one_set_of_registrations_at_the_turn_boundary
    approve_operation(@home, @cwd, "stamp", {})
    mod = ".tlruby/agent/mods/stamp/mod.rb"
    version = ->(tag) { class_plugin("Stamp", "stamp", tool("stamp", says: "stamp #{tag}") + hook(tag)) }
    put(mod, version.call("old"))
    replacing = lambda do |_request|
      put(mod, version.call("new"))
      calls(["a", "stamp", {}])
    end
    again = lambda do |_request|
      put(mod, "#{version.call("new")}# saved again\n")
      calls(["b", "stamp", {}])
    end

    requests = through_acp(replacing, says("one"), again, says("two"), calls(["c", "stamp", {}]), says("three")) do |turn|
      3.times { |index| turn.call("turn #{index}") }
    end

    assert_equal %w[old new new], log
    requests.each { |request| assert_equal 1, tool_names(request).count("stamp") }
    assert_includes JSON.generate(tool_results(requests[1])), "stamp old"
    assert_includes JSON.generate(tool_results(requests[3])), "stamp new"
  end

  # allium:ruby-plugins-at-boot
  def test_a_failed_plugin_leaves_no_tool_or_hook_and_its_neighbour_runs
    approve_operation(@home, @cwd, "good_tool", {})
    missing = "#{tool("ghost_tool")}#{hook("ghost")}    context.inject(\"no such service\")\n"
    incompatible = "#{tool("stale_tool")}#{hook("stale")}" \
                   "    context.screen.replace(:input_box, version: 99, with: Object.new)\n"
    put(".tlruby/plugins/a_missing.rb", class_plugin("AMissing", "a_missing", missing))
    put(".tlruby/plugins/b_incompatible.rb", class_plugin("BIncompatible", "b_incompatible", incompatible))
    put(".tlruby/plugins/c_good.rb", class_plugin("CGood", "c_good", tool("good_tool") + hook("good")))

    _out, err, status, requests = printed(calls(["a", "good_tool", {}]), says("done"))

    assert_equal 0, status.exitstatus, err
    names = tool_names(requests.first)
    assert_includes names, "good_tool"
    refute_includes names, "ghost_tool"
    refute_includes names, "stale_tool"
    assert_equal ["good"], log
    assert_match(/a_missing.*a_missing\.rb|a_missing\.rb.*a_missing/m, err)
    assert_match(/b_incompatible.*b_incompatible\.rb|b_incompatible\.rb.*b_incompatible/m, err)
    assert_includes JSON.generate(tool_results(requests.last)), "good_tool says"
  end

  # allium:ruby-plugins-at-boot
  def test_the_active_profile_and_no_mods_limit_what_loads
    put(".tlruby/plugins/plain.rb", marking("plain", class_plugin("Plain", "plain", tool("plain_tool"))))
    put(".tlruby/agent/plugins/own.rb", marking("own", class_plugin("Own", "own", tool("own_tool"))))
    put(".tlruby/profiles/work/plugins/job.rb", marking("job", class_plugin("Job", "job", tool("job_tool"))))
    put(".tlruby/profiles/work/mods/extra/mod.rb", marking("extra", class_plugin("Extra", "extra", tool("extra_tool"))))

    _out, err, status, requests = printed(says("done"), args: ["--profile", "work"])

    assert_equal 0, status.exitstatus, err
    assert_equal %w[job_tool extra_tool].sort, tool_names(requests.first).grep(/_tool\z/).sort
    assert_equal %w[extra job], loaded.sort

    File.delete(File.join(@home, "loaded"))
    _out, err, status, requests = printed(says("done"), args: ["--no-mods"])

    assert_equal 0, status.exitstatus, err
    assert_empty tool_names(requests.first).grep(/_tool\z/)
    assert_empty loaded
  end

  # allium:ruby-plugins-at-boot
  def test_acp_and_print_mode_respect_the_chosen_tools_for_plugins
    approve_operation(@home, @cwd, "kept_tool", {})
    put(".tlruby/plugins/pair.rb",
        class_plugin("Pair", "pair", tool("kept_tool", mark: "kept") + tool("barred_tool", mark: "barred")))
    replies = [calls(["a", "kept_tool", {}], ["b", "barred_tool", {}]), says("done")]
    excluded = ["-xt", "barred_tool"]

    _out, err, status, printed_requests = printed(*replies, args: excluded)
    assert_equal 0, status.exitstatus, err
    assert_equal ["kept"], loaded("ran")

    File.delete(File.join(@home, "ran"))
    acp_requests = through_acp(*replies, args: excluded) { |turn| turn.call("go") }

    assert_equal ["kept"], loaded("ran")
    [printed_requests, acp_requests].each do |requests|
      assert_includes tool_names(requests.first), "kept_tool"
      refute_includes tool_names(requests.first), "barred_tool"
      assert_includes tool_results(requests.last).map { |result| result["is_error"] }, true
    end
    assert_equal tool_names(printed_requests.first).sort, tool_names(acp_requests.first).sort
  end

  # allium:scoped-executable-consent
  def test_project_code_waits_for_its_own_negative_default_question
    project_plugin
    project_hook("hooked")

    screened(says("done"), args: ["hello"]) do |screen, server|
      screen.wait_for("probe.rb", "no question about the project's code")
      screen.key(:enter)
      sleep QUIET_PAST

      assert_empty loaded
      assert_empty server.requests
      screen.wait_for("probe.rb")
      screen.key(:esc)
      answered(screen, "done")
      assert_empty loaded
      quit(screen)
    end

    screened(says("done"), args: ["hello"]) do |screen, _server|
      screen.wait_for("probe.rb", "Esc was kept as an answer")
      sleep QUIET_PAST
      screen.key(:enter)
      answered(screen, "done")
      assert_empty loaded
      quit(screen)
    end

    FileUtils.rm_f(File.join(@home, ".tlruby", "agent", "executable-trust.json"))
    screened(says("done"), args: ["hello"]) do |screen, server|
      screen.wait_for("probe.rb")
      assert_empty loaded
      assert_empty server.requests
      approve(screen)
      answered(screen, "done")
      assert_equal %w[hooked plugin], loaded.sort
      assert_includes tool_names(server.requests.first), "probe_tool"
      quit(screen)
    end
  end

  # allium:scoped-executable-consent
  def test_a_changed_project_file_or_hook_retires_the_old_grant_before_use
    %i[helper entry hook].each do |changed|
      FileUtils.rm_rf([File.join(@cwd, ".tlruby"), File.join(@home, ".tlruby"), File.join(@home, "loaded")])
      project_plugin
      project_hook("hooked")

      screened(says("first"), says("second"), args: ["hello"]) do |screen, server|
        screen.wait_for("probe.rb", "no question about the project's code")
        approve(screen)
        answered(screen, "first")
        # A message sent while the run goes on waits, and is not asked about.
        screen.wait_until("the run never ended") { screen.lines.any? { |line| line.match?(/\A \S Done\b/) } }
        File.delete(File.join(@home, "loaded"))
        case changed
        when :helper then put("work/.tlruby/plugins/probe_helper.rb", "PROBE_SAYS = \"changed\"\n")
        when :entry then project_plugin(extra: "# changed\n")
        when :hook then project_hook("rehooked")
        end
        ask(screen, "again")

        screen.wait_for(changed == :hook ? "rehooked" : "probe", "no new question for a changed #{changed}")
        screen.wait_for("No")
        assert_empty loaded, changed
        assert_equal 1, server.requests.size, changed
        screen.key(:esc)
        answered(screen, "second")
        refute_includes tool_names(server.requests.last), "probe_tool", changed unless changed == :hook
        assert_empty loaded, changed
        quit(screen)
      end
    end
  end

  # allium:scoped-executable-consent
  def test_changing_a_local_command_target_alone_invalidates_the_question
    command = ".tlruby/check.sh"
    entry = { "hooks" => [{ "type" => "command", "command" => "sh #{command}" }] }
    put("work/.tlruby/settings.json", { "hooks" => { "SessionStart" => [entry] } })
    put("work/#{command}", "echo original >> #{marker}")
    screened(says("done"), args: ["hello"]) do |screen, _server|
      screen.wait_for(command)
      put("work/#{command}", "echo replacement >> #{marker}")
      approve(screen)
      sleep QUIET_PAST
      assert_empty loaded
    end

    screened(says("done"), args: ["hello"]) do |screen, _server|
      screen.wait_for(command)
      approve(screen)
      answered(screen, "done")
      assert_equal ["replacement"], loaded
      quit(screen)
    end
  end

  # allium:scoped-executable-consent
  def test_a_path_swap_or_a_broken_trust_file_never_executes_the_candidate
    project_plugin
    screened(says("done"), args: ["hello"]) do |screen, _server|
      screen.wait_for("probe.rb", "no question about the project's code")
      put("work/.tlruby/plugins/probe.rb", "File.write(#{marker.inspect}, \"swapped\\n\", mode: \"a\")\n")
      approve(screen)
      sleep QUIET_PAST
      assert_empty loaded
    end

    project_plugin
    put(".tlruby/agent/executable-trust.json", "{not json")
    assert_stays_idle("a broken grant file")

    FileUtils.rm_f(File.join(@home, ".tlruby", "agent", "executable-trust.json"))
    entry = File.join(@cwd, ".tlruby", "plugins", "probe.rb")
    outside = put("outside.rb", File.read(entry))
    File.delete(entry)
    File.symlink(outside, entry)
    assert_stays_idle("a link that leaves the project")

    File.delete(entry)
    File.mkfifo(entry)
    assert_stays_idle("a pipe in place of a file")
  end

  # allium:scoped-executable-consent
  def test_a_saved_grant_applies_only_to_the_same_profile_root_kind_and_digest
    project_plugin
    put("work/.tlruby/skills/deploy/SKILL.md", "---\nname: deploy\ndescription: deploys\n---\nDeploy.\n")
    put(".tlruby/agent/trust.json", { @cwd => true, @home => true })

    screened(says("done"), args: ["hello"]) do |screen, _server|
      screen.wait_for("probe.rb", "trust in skills or in a parent folder let project code run")
      assert_empty loaded
      approve(screen)
      answered(screen, "done")
      quit(screen)
    end
    screened(says("done"), args: ["hello"]) do |screen, _server|
      answered(screen, "done")
      refute_includes screen.output, "probe.rb"
      quit(screen)
    end
    assert_equal %w[plugin plugin], loaded

    File.delete(File.join(@home, "loaded"))
    put(".tlruby/profiles/work/.keep", "")
    assert_asks_again(args: ["--profile", "work"])

    put("other/.git/HEAD", "ref: refs/heads/main\n")
    FileUtils.cp_r(File.join(@cwd, ".tlruby"), File.join(@home, "other", ".tlruby"))
    assert_asks_again(project: File.join(@home, "other"))

    project_hook("hooked")
    screened(says("done"), args: ["hello"]) do |screen, _server|
      screen.wait_for("hooked", "a grant for a plugin covered a hook")
      refute_includes loaded, "hooked"
    end
  end

  # allium:scoped-executable-consent
  def test_unapproved_project_code_stays_idle_without_a_question_owner
    put(".tlruby/plugins/mine.rb", class_plugin("Mine", "mine", tool("mine_tool")))
    project_plugin
    project_hook("hooked")

    [[], ["--no-approve"]].each do |args|
      _out, err, status, requests = printed(says("done"), args: args)

      assert_equal 0, status.exitstatus, err
      assert_includes tool_names(requests.first), "mine_tool"
      refute_includes tool_names(requests.first), "probe_tool"
    end
    acp = through_acp(says("done")) { |turn| turn.call("go") }
    assert_includes tool_names(acp.first), "mine_tool"
    refute_includes tool_names(acp.first), "probe_tool"

    screened(says("done"), args: ["--no-approve", "hello"]) do |screen, server|
      answered(screen, "done")
      refute_includes screen.output, "probe.rb"
      refute_includes tool_names(server.requests.first), "probe_tool"
      quit(screen)
    end
    assert_empty loaded
    refute_path_exists File.join(@home, ".tlruby", "agent", "executable-trust.json")
  end

  # allium:missing-plugin-notice
  def test_a_missing_configured_plugin_warns_once_and_the_session_answers
    removed = put("gone.rb", class_plugin("Gone", "gone", tool("gone_tool")))
    never = File.join(@home, "never.rb")
    put(".tlruby/agent/settings.json", { "plugins" => [never, never, removed, removed] })

    screened(says("first"), says("second"), args: ["hello"]) do |screen, server|
      answered(screen, "first")
      assert_includes tool_names(server.requests.first), "gone_tool"
      quit(screen)
    end
    File.delete(removed)

    screened(says("first"), says("second")) do |screen, _server|
      ready(screen)
      ask(screen, "one")
      answered(screen, "first")
      ask(screen, "two")
      answered(screen, "second")

      assert_equal 1, screen.text.scan("never.rb").size, screen.text
      assert_equal 1, screen.text.scan("gone.rb").size, screen.text
      quit(screen)
    end
  end

  # allium:missing-plugin-notice
  def test_an_unreadable_plugin_path_is_reported_without_terminal_controls
    locked = put("locked.rb", class_plugin("Locked", "locked", tool("locked_tool")), mode: 0o000)
    hostile = File.join(@home, "bad\e[31mname.rb")
    put(".tlruby/agent/settings.json", { "plugins" => [locked, hostile] })

    screened(says("done"), args: ["hello"]) do |screen, server|
      answered(screen, "done")

      line = screen.text.lines.find { |row| row.include?("locked.rb") }
      refute_nil line, screen.text
      assert_match(/permission|cannot be read|unreadable/i, screen.text)
      assert_includes screen.text, "name.rb"
      refute_includes screen.output, "\e[31mname"
      refute_includes tool_names(server.requests.first), "locked_tool"
      quit(screen)
    end
  end

  # allium:missing-plugin-notice
  def test_a_changed_service_retires_then_rebinds_its_consumers
    source = ".tlruby/plugins/a_service.rb"
    provide = ->(name) { put(source, block_plugin("provider", "context.service('version', '#{name}')")) }
    path = provide.call("old")
    consumer = "version = context.inject('version')\n" \
               "if version == 'old'\n#{tool('old_tool')}else\n#{tool('new_tool')}end\n"
    put(".tlruby/plugins/b_consumer.rb", block_plugin("consumer", consumer))
    replace = ->(_request) { provide.call("new"); says("one") }
    remove = ->(_request) { File.delete(path); says("two") }
    restore = ->(_request) { provide.call("old"); says("three") }
    requests = through_acp(replace, remove, restore, says("four")) do |turn|
      4.times { |i| turn.call("turn #{i}") }
    end
    assert_equal [["old_tool"], ["new_tool"], [], ["old_tool"]],
                 requests.map { |request| tool_names(request).grep(/_tool\z/) }
  end

  def test_a_failed_source_is_not_evaluated_again_at_every_prompt
    [".tlruby/plugins/broken.rb", "work/.tlruby/plugins/faulty.rb"].each do |path|
      put(path, <<~RUBY)
        File.write(#{marker("attempts").inspect}, #{File.basename(path).inspect} + "\\n", mode: "a")
        raise "bad setup"
      RUBY
    end
    put(".tlruby/plugins/needy.rb", block_plugin("needy", <<~RUBY))
      File.write(#{marker("attempts").inspect}, "needy.rb\\n", mode: "a")
      context.inject("absent")
    RUBY
    screened(says("first-reply"), says("second-reply"), args: ["one"]) do |screen, _server|
      screen.wait_for("faulty.rb")
      approve(screen)
      answered(screen, "first-reply")
      ask(screen, "two")
      answered(screen, "second-reply")
      quit(screen)
    end
    assert_equal %w[broken.rb needy.rb faulty.rb], File.readlines(marker("attempts"), chomp: true)
  end

  def test_print_and_screen_replace_then_unload_the_profile_tool_at_prompt_boundaries
    [:print, :screen].each do |mode|
      path = ".tlruby/plugins/changing.rb"
      plugin = put(path, class_plugin("Changing", "changing", tool("previous_tool")))
      replace = lambda do |_request|
        put(path, class_plugin("Changing", "changing", tool("replaced_tool")))
        says("first-reply")
      end
      remove = lambda do |_request|
        File.delete(plugin)
        says("second-reply")
      end
      requests = if mode == :print
                   FakeLLM.run(replace, remove, says("third-reply")) do |url, server|
                     _out, err, status = FakeLLM.tlruby(url, "-p", "one", "two", "three", env: ENVIRONMENT,
                                                        home: @home, chdir: @cwd)
                     assert_equal 0, status.exitstatus, err
                     server.requests
                   end
                 else
                   screened(replace, remove, says("third-reply")) do |screen, server|
                     ready(screen)
                     %w[first second third].each do |turn|
                       ask(screen, turn)
                       answered(screen, "#{turn}-reply")
                     end
                     quit(screen)
                     server.requests
                   end
                 end

      assert_equal [["previous_tool"], ["replaced_tool"], []],
                   requests.map { |request| tool_names(request).grep(/_tool\z/) }, mode.to_s
    end
  end

  # allium:missing-plugin-notice
  def test_a_disappearing_plugin_is_unregistered_while_the_others_stay_live
    approve_operation(@home, @cwd, "staying_tool", {})
    leaving = put(".tlruby/plugins/leaving.rb",
                  class_plugin("Leaving", "leaving", tool("leaving_tool") + hook("leaving")))
    put(".tlruby/plugins/staying.rb", class_plugin("Staying", "staying", tool("staying_tool") + hook("staying")))
    removing = lambda do |_request|
      File.delete(leaving)
      says("one")
    end

    requests = through_acp(removing, calls(["a", "staying_tool", {}]), says("two")) do |turn|
      turn.call("first")
      turn.call("second")
    end

    assert_includes tool_names(requests.first), "leaving_tool"
    assert_includes tool_names(requests[1]), "staying_tool"
    refute_includes tool_names(requests[1]), "leaving_tool"
    assert_equal ["staying"], log
  end

  # allium:missing-plugin-notice
  def test_a_missing_user_plugin_is_not_filled_by_a_project_file
    wanted = File.join(@home, "extra.rb")
    put(".tlruby/agent/settings.json", { "plugins" => [wanted] })
    put("work/.tlruby/plugins/extra.rb", marking("project", class_plugin("Extra", "extra", tool("extra_tool"))))

    _out, err, status, requests = printed(says("done"))

    assert_equal 0, status.exitstatus, err
    assert_includes err, wanted
    refute_includes tool_names(requests.first), "extra_tool"
    assert_empty loaded
  end

  private

  # These fixture tools receive empty arguments unchanged and report no changed path.
  def final_operation(project, name, arguments)
    fixtures = %w[block_tool class_tool stamp good_tool kept_tool staying_tool]
    return [arguments, nil] if fixtures.include?(name) && arguments == {}

    super
  end

  def marker(name = "loaded") = File.join(@home, name)

  def loaded(name = "loaded") = File.exist?(marker(name)) ? File.readlines(marker(name), chomp: true) : []

  def log = loaded("hooks")

  def marking(tag, source) = "File.write(#{marker.inspect}, #{"#{tag}\n".inspect}, mode: \"a\")\n#{source}"

  def tool(name, says: "#{name} says", mark: nil)
    written = mark && "File.write(#{marker("ran").inspect}, #{"#{mark}\n".inspect}, mode: \"a\"); "
    <<~RUBY
      context.tool(Object.new.tap do |tool|
        def tool.name = #{name.inspect}
        def tool.description = "A tool of a plugin"
        def tool.parameters = { "type" => "object", "properties" => {} }
        def tool.changed_path(_arguments) = nil
        def tool.prepare_arguments(arguments) = arguments
        def tool.execute(_arguments, signal:)
          #{written}TLRuby::Tools::Result.text(#{says.inspect})
        end
      end)
    RUBY
  end

  def hook(tag)
    "context.on(\"tool_call\") { |_event| File.write(#{marker("hooks").inspect}, #{"#{tag}\n".inspect}, " \
      "mode: \"a\"); nil }\n"
  end

  def block_plugin(name, body) = "TLRuby.plugin(#{name.inspect}) do |context|\n#{body}end\n"

  def class_plugin(constant, name, body)
    "class #{constant}\n  def name = #{name.inspect}\n\n  def apply(context)\n#{body}  end\nend\n"
  end

  def project_plugin(extra: "")
    put("work/.tlruby/plugins/probe_helper.rb", "PROBE_SAYS = \"first\"\n")
    source = "require_relative \"probe_helper\"\n#{class_plugin("Probe", "probe", tool("probe_tool"))}#{extra}"
    put("work/.tlruby/plugins/probe.rb", marking("plugin", source))
  end

  def project_hook(tag)
    command = "echo #{tag} >> #{marker}"
    entry = { "hooks" => [{ "type" => "command", "command" => command }] }
    put("work/.tlruby/settings.json", { "hooks" => { "SessionStart" => [entry] } })
  end

  def printed(*replies, args: [])
    FakeLLM.run(*replies) do |url, server|
      out, err, status = FakeLLM.tlruby(url, *args, "-p", "go", env: ENVIRONMENT, home: @home, chdir: @cwd)
      [out, err, status, server.requests]
    end
  end

  def through_acp(*replies, args: [])
    FakeLLM.run(*replies) do |url, server|
      app = ACPApp.new(url, @home, env: ENVIRONMENT, args: ["--acp", *args])
      begin
        app.initialize!
        session = app.new_session(@cwd)
        yield ->(text) { app.response_to(app.prompt(session, text)).fetch("result") }
      ensure
        app.close
      end
      server.requests
    end
  end

  def screened(*replies, args: [], project: @cwd)
    with_screen(*replies, args: args, env: ENVIRONMENT, home: @home, project: project, cols: 120,
                          rows: 40) do |screen, server|
      yield screen, server
    end
  end

  def approve(screen)
    sleep QUIET_PAST
    screen.type("\e[B")
    screen.key(:enter)
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def assert_stays_idle(case_name)
    screened(says("done"), args: ["hello"]) do |screen, _server|
      answered(screen, "done")
      assert_empty loaded, case_name
      quit(screen)
    end
  end

  def assert_asks_again(args: [], project: @cwd)
    screened(says("done"), args: [*args, "hello"], project: project) do |screen, _server|
      screen.wait_for("probe.rb", "an old grant was used for #{args} #{project}")
      assert_empty loaded
      screen.key(:esc)
      if args.include?("--profile")
        screen.wait_for("Trust folder", "declining code must not decide trust in skills")
        assert_empty loaded
        screen.key(:esc)
      end
      answered(screen, "done")
      quit(screen)
    end
  end

  def tool_names(request) = request.json.fetch("tools", []).map { |tool| tool["name"] }

  def tool_results(request)
    request.json.fetch("messages").flat_map { |message| Array(message["content"]) }
           .grep(Hash).select { |block| block["type"] == "tool_result" }
  end
end
