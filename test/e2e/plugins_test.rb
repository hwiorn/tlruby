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

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def tool_names(request) = request.json.fetch("tools", []).map { |tool| tool["name"] }

  def tool_results(request)
    request.json.fetch("messages").flat_map { |message| Array(message["content"]) }
           .grep(Hash).select { |block| block["type"] == "tool_result" }
  end
end
