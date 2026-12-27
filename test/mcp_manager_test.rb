# frozen_string_literal: true

require "test_helper"
require "support/mcp_http"
require "tmpdir"
require "tlruby"
require "tlruby/cli/choice"
require "tlruby/mcp/manager"

class McpManagerTest < Minitest::Test
  def setup
    @home = Dir.mktmpdir
    @folder = File.join(@home, "agent")
    @root = File.join(@home, "project")
    @local = File.join(@root, ".tlruby")
    [@folder, @root, @local].each { |path| Dir.mkdir(path) }
    @server = McpHTTP::Server.new(auth: false)
  end

  def teardown
    @manager&.close
    @server.close
    FileUtils.remove_entry(@home)
  end

  def test_logout_keeps_the_approved_address_but_never_follows_new_project_input
    write(@local, @server.url)
    start
    assert_nil @manager.definition("web")
    assert_includes @manager.question, "web"
    @manager.answer(true)
    assert_equal({ "url" => @server.url }, @manager.definition("web"))
    assert @manager.logged_out("web")
    assert_equal :needs_login, @manager.statuses.first.state
    assert_equal({ "url" => @server.url }, @manager.definition("web"))
    write(@local, "#{@server.url}/new")
    assert_nil @manager.definition("web")
  end

  def test_project_login_hint_does_not_send_the_user_to_the_profile
    McpHTTP.run do |issuer|
      write(@local, issuer.url)
      start
      @manager.answer(true)
      Timeout.timeout(5) { sleep 0.01 while @manager.statuses.first.state == :connecting }
      assert_equal :needs_login, @manager.statuses.first.state
      assert_includes @manager.statuses.first.error, "/mcp"
      refute_includes @manager.drain_warnings.join, "tlruby mcp login"
    end
  end

  def test_project_connection_uses_its_own_login_and_not_the_profile
    require "tlruby/mcp/oauth"
    McpHTTP.run do |issuer|
      browser = McpHTTP::Browser.new(File.join(@home, "browser"))
      write(@local, issuer.url)
      settings = { name: "web", definition: { "url" => issuer.url }, folder: @folder, browser: browser.path }
      assert TLRuby::MCP::OAuth.new(**settings).login(timeout: 5.0)
      assert TLRuby::MCP::OAuth.new(**settings, project: @root).login(timeout: 5.0)
      start
      @manager.answer(true)
      Timeout.timeout(5) { sleep 0.01 while @manager.statuses.first.state == :connecting }
      assert_equal :connected, @manager.statuses.first.state
      assert_equal issuer.issued_tokens.last, issuer.rpc_requests("initialize").first.bearer
    ensure
      @manager&.close
    end
  end

  def test_changed_project_cannot_use_an_already_connected_tool
    write(@local, @server.url)
    start
    @manager.answer(true)
    Timeout.timeout(5) { sleep 0.01 until @manager.apply_pending }
    tool = @kernel.tools.find { |item| item.name == "mcp__web__echo" }
    refute_nil tool
    refute tool.execute({ "text" => "before" }).is_error
    write(@local, "#{@server.url}/new")
    assert tool.execute({ "text" => "after" }).is_error
    assert_equal 1, @server.rpc_requests("tools/call").size
    assert_nil @manager.definition("web")
  end

  def test_user_can_select_a_specific_tool_in_profile_settings
    write(@folder, @server.url)
    File.write(File.join(@folder, "settings.json"), JSON.generate(defaultTools: ["mcp__web__echo"]))
    start
    assert_equal ["mcp__web__echo"], @names
    assert_equal :connected, @manager.statuses.first.state
  end

  private

  def write(folder, url)
    File.write(File.join(folder, "mcp.json"), JSON.generate(mcpServers: { web: { url: url } }))
  end

  def start
    args = TLRuby::CLI::Args.parse([])
    config = TLRuby::Config.load(home: @home, cwd: @root, env: {}, folder: @folder)
    choice = TLRuby::CLI::Choice.new(args, config: config, cwd: @root, tools: [], warnings: $stderr)
    kernel = @kernel = TLRuby::Kernel.new(warnings: $stderr)
    @names = choice.tools
    @manager = TLRuby::MCP::Manager.new(args, choice, kernel, @names, cwd: @root, home: @home, folder: @folder, screen: true)
    @manager.start
  end
end
