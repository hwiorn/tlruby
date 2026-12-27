# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/fake_llm"
require_relative "../support/mcp_server"
require_relative "../support/mcp_http"
require "support/tui_session"
require "tlruby/file_lock"
require "fileutils"
require "rbconfig"
require "tmpdir"

# `tlruby mcp add|remove|list|logout` and /mcp, as the real program changes the
# chosen profile.
class McpCommandsTest < Minitest::Test
  include TUISession

  SECRETS = %w[env-SECRET-1111 header-SECRET-2222 url-SECRET-3333 query-SECRET-4444 other-SECRET-5555].freeze

  # exe/tlruby with a plugin that writes down each mcp_servers_change it is told.
  OBSERVED = <<~RUBY.freeze
    #!#{RbConfig.ruby}
    require "json"
    require #{File.expand_path("../../lib/tlruby", __dir__).inspect}

    class McpObserverMod
      def name = "mcp-observer"

      def apply(context)
        context.on("mcp_servers_change") do |event|
          File.write(ENV.fetch("MCP_TEST_TRACE"), "\#{JSON.generate(event.to_h)}\\n", mode: "a")
        end
      end
    end

    exit TLRuby::CLI.run(ARGV, plugins: [McpObserverMod.new])
  RUBY

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-mcp-commands"))
    @home, @project, @scratch = %w[home project scratch].map do |name|
      File.join(@dir, name).tap { |path| Dir.mkdir(path) }
    end
    @agent = File.join(@home, ".tlruby", "agent")
    @work = File.join(@home, ".tlruby", "profiles", "work")
    FileUtils.mkdir_p([@agent, @work])
    @logs = {}
  end

  def teardown
    McpServer.reap(@logs.values)
    FileUtils.rm_rf(@dir)
  end

  # allium:tlruby-mcp-administration
  def test_help_explains_saved_and_live_changes_without_reading_configuration
    config = File.join(@agent, "mcp.json")
    File.write(config, "not valid json")
    %w[--help -h].each do |flag|
      out, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", flag)
      assert status.success?, err
      assert_includes out, "add <server> -- <program>"
      assert_includes out, "--url"
      assert_includes out, "mcp.json"
      assert_match(/login.*browser/i, out)
      assert_includes out, "/mcp reconnect <server>"
    end
    assert_equal "not valid json", File.read(config)
  end

  # allium:tlruby-mcp-administration
  def test_add_list_and_remove_change_only_the_chosen_profile
    write_config(@agent, "other" => { "command" => "other-program", "env" => { "TOKEN" => "other-SECRET-5555" } })
    write_config(@work, "keep" => secret_entry)
    default_before = File.binread(File.join(@agent, "mcp.json"))
    local = stdio_entry("local")

    McpHTTP.run(auth: false) do |remote|
      FakeLLM.run do |url, llm|
        env = { "TLRUBY_PROFILE" => "work" }
        outputs = []
        run = lambda do |*args|
          out, err, status = tlruby(env, url, "mcp", *args)
          outputs << out << err
          assert_equal 0, status.exitstatus, "tlruby mcp #{args.first} failed: #{err}"
          out
        end

        run.call("add", "local", "--", local.fetch("command"), *local.fetch("args"))
        run.call("add", "remote", "--url", remote.url)
        listed = run.call("list")

        assert_match(/\bkeep\b/, listed)
        assert_match(/\blocal\b/, listed)
        assert_match(/\bremote\b/, listed)
        assert_match(/profile|mcp\.json/i, listed, "the source of an entry is not named")
        refute_match(/\bother\b/, listed, "a server of another profile was listed")
        saved = servers_of(@work)
        assert_equal %w[keep local remote], saved.keys.sort
        assert_equal local, saved.fetch("local").slice("command", "args")
        assert_equal remote.url, saved.fetch("remote").fetch("url")
        assert_equal secret_entry, saved.fetch("keep")

        run.call("remove", "local")
        after = run.call("list")

        assert_match(/\bremote\b/, after)
        refute_match(/\blocal\b/, after)
        assert_equal({ "keep" => secret_entry, "remote" => saved.fetch("remote") }, servers_of(@work))
        assert_equal default_before, File.binread(File.join(@agent, "mcp.json")), "the default profile was changed"
        SECRETS.each { |secret| refute_includes outputs.join, secret, "a secret was echoed" }
        assert_empty llm.requests, "a local config command asked the provider"
        assert_empty McpServer.events(@logs.fetch("local")), "a local config command started a server"
      end
    end
  end

  # allium:tlruby-mcp-administration
  def test_invalid_mcp_commands_preserve_the_original_config
    write_config(@agent, "keep" => { "command" => "keep-program", "args" => ["one"] })
    file = File.join(@agent, "mcp.json")
    original = File.binread(file)
    _, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", "list")
    assert_equal 0, status.exitstatus, "the positive control failed: #{err}"

    {
      ["add"] => /usage|name/i,
      %w[add fresh] => /usage|command|url/i,
      ["remove"] => /usage|name/i,
      ["add", "fresh", "--url", "ftp://127.0.0.1/mcp"] => /unsupported|transport|http/i,
      ["add", "keep", "--", "another-program"] => /keep.*(already|exists)|(already|exists).*keep/im,
      %w[remove nobody] => /nobody/,
      %w[logout nobody] => /nobody/
    }.each do |args, actionable|
      _, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", *args)

      refute_equal 0, status.exitstatus, "mcp #{args.join(" ")} succeeded"
      refute_match(/Unknown command/, err)
      assert_match actionable, err, "mcp #{args.join(" ")} did not say what to do"
      assert_equal original, File.binread(file), "mcp #{args.join(" ")} changed the configuration"
    end

    TLRuby::FileLock.hold(file) do
      _, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", "add", "fresh", "--", "fresh-program")

      refute_equal 0, status.exitstatus, "a locked configuration was written"
      assert_match(/lock|another process|busy/i, err)
      assert_equal original, File.binread(file)
    end

    File.write(file, "{\"mcpServers\": ")
    broken = File.binread(file)
    _, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", "add", "fresh", "--", "fresh-program")

    refute_equal 0, status.exitstatus, "a malformed configuration was overwritten"
    assert_match(/mcp\.json/, err)
    assert_equal broken, File.binread(file)
  end

  # allium:tlruby-mcp-administration
  def test_profile_edits_keep_literal_arguments_private_and_leave_siblings_alone
    url = "http://127.0.0.1:9"
    file = File.join(@work, "mcp.json")
    root = { "comment" => "keep me", "mcpServers" => {} }
    File.write(file, JSON.generate(root))
    File.chmod(0o644, file)
    literal = %w[--profile other --no-mcp @file $HOME env-SECRET-1111]

    out, err, status = tlruby({}, url, "--profile", "work", "mcp", "add", "local", "--", "program", *literal)
    assert_equal 0, status.exitstatus, err
    assert_equal 0o600, File.stat(file).mode & 0o777
    assert_equal literal, servers_of(@work).fetch("local").fetch("args")
    refute_includes out + err, "env-SECRET-1111"
    refute_path_exists File.join(@agent, "mcp.json")

    out, err, status = tlruby({}, url, "mcp", "list", "--profile", "work")
    assert_equal 0, status.exitstatus, err
    assert_includes out, "local"
    refute_includes out + err, "env-SECRET-1111"
    _, err, status = tlruby({}, url, "mcp", "--profile", "work", "remove", "local")
    assert_equal 0, status.exitstatus, err
    assert_equal root, JSON.parse(File.read(file))

    _, err, status = tlruby({}, url, "--profile", "typo", "mcp", "add", "local", "--", "program")
    refute status.success?
    assert_match(/no profile/i, err)
    refute_path_exists File.join(@home, ".tlruby", "profiles", "typo")
  end

  # allium:tlruby-mcp-administration
  def test_malformed_or_linked_config_cannot_cross_profile_boundaries
    url = "http://127.0.0.1:9"
    file = File.join(@agent, "mcp.json")
    ['[]', '{"mcpServers":false}', '{"mcpServers":{},"mcpServers":{}}', '{"env-SECRET-1111":'].each do |bytes|
      File.write(file, bytes)
      out, err, status = tlruby({}, url, "mcp", "add", "new", "--", "program")
      refute status.success?, "accepted invalid structure"
      assert_match(/mcp\.json/, err)
      refute_includes out + err, "env-SECRET-1111"
      assert_equal bytes, File.binread(file)
    end

    write_config(@work, "other" => secret_entry)
    target = File.join(@work, "mcp.json")
    original = File.binread(target)
    File.unlink(file)
    File.symlink(target, file)
    %w[list add].each do |action|
      rest = action == "add" ? %w[new -- program] : []
      out, err, status = tlruby({}, url, "mcp", action, *rest)
      refute status.success?, "followed a link into a different profile"
      assert_match(/mcp\.json/, err)
      refute_match(/other|SECRET/, out + err)
      assert_equal original, File.binread(target)
      assert File.symlink?(file)
    end

    File.unlink(file)
    File.link(target, file)
    out, err, status = tlruby({}, url, "mcp", "list")
    refute status.success?, "read an entry linked from another profile"
    assert_match(/mcp\.json/, err)
    refute_match(/other|SECRET/, out + err)
    assert_equal original, File.binread(target)
  end

  # allium:tlruby-mcp-administration
  def test_mcp_window_uses_the_saved_profile_and_emits_server_changes
    local = stdio_entry("alpha")
    trace = File.join(@scratch, "trace.jsonl")
    launcher = File.join(@scratch, "observed_tlruby")
    File.write(launcher, OBSERVED, perm: 0o755)

    McpHTTP.run(auth: false) do |remote|
      [["alpha", "--", local.fetch("command"), *local.fetch("args")], ["remote", "--url", remote.url]].each do |args|
        _, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", "add", *args)
        assert_equal 0, status.exitstatus, err
      end
      saved = servers_of(@agent)
      saved.fetch("alpha")["env"] = { "TOKEN" => "env-SECRET-1111" }
      saved.fetch("remote")["headers"] = { "X-Key" => "header-SECRET-2222" }
      write_config(@agent, saved)
      listed, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", "list")
      assert_equal 0, status.exitstatus, err

      with_screen(home: @home, project: @project, command: launcher, env: { "MCP_TEST_TRACE" => trace }) do |screen|
        ready(screen)
        ask(screen, "/mcp")
        screen.wait_until("the saved servers never connected", within: 30) do
          %w[alpha remote].all? { |name| screen.lines.any? { |line| line.include?(name) && line.match?(/\bconnected\b/i) } }
        end

        %w[alpha remote].each do |name|
          assert_match(/\b#{name}\b/, listed)
          row = screen.lines.find { |line| line.include?(name) }
          assert_match(/profile|mcp\.json/i, row, "the source of #{name} is not shown")
        end
        screen.wait_until("the plugin was not told of the servers") do
          File.exist?(trace) && %w[alpha remote].all? { |name| File.read(trace).include?(name) }
        end
        SECRETS.each do |secret|
          refute_includes screen.output, secret, "the screen showed a secret"
          refute_includes File.read(trace), secret, "the plugin was told a secret"
        end
      end
    end
  end

  # allium:tlruby-mcp-administration
  def test_logout_revokes_one_login_without_removing_servers
    McpHTTP.run do |one|
      McpHTTP.run do |two|
        McpHTTP.configure(@agent, "one" => one.url, "two" => two.url)
        browser = McpHTTP::Browser.new(File.join(@scratch, "browser"))
        browser.act("grant")
        %w[one two].each do |name|
          _, err, status = tlruby(browser.environment, "http://127.0.0.1:9", "mcp", "login", name)
          assert_equal 0, status.exitstatus, "the login to #{name} failed: #{err}"
        end
        configured = servers_of(@agent)
        refute_empty files_holding(one.issued_tokens), "the login to one kept no token"

        _, err, status = tlruby({}, "http://127.0.0.1:9", "mcp", "logout", "one")

        assert_equal 0, status.exitstatus, err
        assert_equal configured, servers_of(@agent), "logout removed or changed a server"
        assert_empty files_holding(one.issued_tokens), "a token of the server logged out from is still kept"
        refute_empty files_holding(two.issued_tokens), "the other login was lost"

        McpServer.grant(@project, @agent, "mcp__two__echo", { "text" => "second" })
        calls = [["c1", "mcp__one__echo", { text: "first" }], ["c2", "mcp__two__echo", { text: "second" }]]
        FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(*calls)), FakeLLM.reply(FakeLLM.text_events("done"))) do |url, llm|
          out, err, status = tlruby({}, url, "-p", "call both")

          assert_equal ["done\n", 0], [out, status.exitstatus], err
          assert_match(/mcp login one/, err)
          assert_empty one.rpc_requests("tools/call"), "the server logged out from was still called"
          assert_equal 1, two.rpc_requests("tools/call").size, "the other server was not called"
          assert_includes llm.requests.last.body, "echoed: second"
        end
      end
    end
  end

  # allium:tlruby-mcp-administration
  def test_remove_forgets_only_the_selected_servers_grant_without_contacting_it
    McpHTTP.run do |remote|
      McpHTTP.configure(@agent, "one" => remote.url, "two" => remote.url)
      browser = McpHTTP::Browser.new(File.join(@scratch, "browser"))
      url = "http://127.0.0.1:9"
      %w[one two].each do |name|
        _, err, status = tlruby(browser.environment, url, "mcp", "login", name)
        assert status.success?, err
      end
      tokens = remote.issued_tokens
      assert_equal 2, tokens.size
      before = remote.requests.size
      config = File.join(@agent, "mcp.json")
      File.chmod(0o400, config)
      _, err, status = tlruby({}, url, "mcp", "remove", "one")
      refute status.success?
      assert_match(/read-only/, err)
      refute_empty files_holding([tokens.first])
      File.chmod(0o600, config)
      _, err, status = tlruby({}, url, "mcp", "remove", "one")
      assert status.success?, err
      assert_equal ["two"], servers_of(@agent).keys
      assert_empty files_holding([tokens.first]), "the old grant could be revived by re-adding one"
      refute_empty files_holding([tokens.last]), "lost a sibling's grant at the same endpoint"
      _, err, status = tlruby({}, url, "mcp", "add", "one", "--url", remote.url)
      assert status.success?, err
      assert_equal before, remote.requests.size, "removing a grant contacted the server"
    end
  end

  # allium:tlruby-mcp-administration
  def test_remove_supersedes_a_login_that_has_not_saved_its_first_grant
    require "tlruby/mcp/credentials"
    url = "http://127.0.0.1:9"
    McpHTTP.configure(@agent, "pending" => url)
    pending = TLRuby::MCP::Credentials.new(name: "pending", folder: @agent, definition: { "url" => url })
    revision = pending.revision
    _, err, status = tlruby({}, url, "mcp", "remove", "pending")
    assert status.success?, err
    assert_raises(TLRuby::MCP::Failure) { pending.save("late", expires_at: nil, expected: revision) }
    assert_nil pending.token
  end

  private

  def secret_entry
    { "url" => "http://someone:url-SECRET-3333@127.0.0.1:9/mcp?token=query-SECRET-4444",
      "headers" => { "Authorization" => "Bearer header-SECRET-2222" },
      "env" => { "TOKEN" => "env-SECRET-1111" } }
  end

  def stdio_entry(name)
    scratch = File.join(@scratch, name)
    @logs.merge!(McpServer.configure(scratch, name => { "tools" => [McpServer.tool("echo")] }))
    servers_of(scratch).fetch(name)
  end

  def write_config(folder, servers)
    FileUtils.mkdir_p(folder)
    File.write(File.join(folder, "mcp.json"), JSON.generate("mcpServers" => servers))
  end

  def servers_of(folder) = JSON.parse(File.read(File.join(folder, "mcp.json"))).fetch("mcpServers")

  def tlruby(extra, url, *args)
    env = FakeLLM.environment(url, @home, extra, first_run: false)
    McpHTTP::Command.new(env, [FakeLLM::EXE, *args], chdir: @project).finish
  end

  def files_holding(tokens)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @home).select do |entry|
      path = File.join(@home, entry)
      File.file?(path) && !entry.include?("sessions") && tokens.any? { |token| File.binread(path).include?(token) }
    end
  end
end
