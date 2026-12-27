# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/fake_llm"
require_relative "../support/mcp_server"
require "rbconfig"

# The tools of the local MCP servers of the profile, as the real program offers
# them to the model and runs them.
class McpToolsTest < Minitest::Test
  # exe/tlruby with a plugin that owns one tool name, rewrites or denies the
  # arguments of a call and makes a large result of it, as the variables say.
  MODDED = <<~RUBY
    require "json"
    require #{File.expand_path("../../lib/tlruby", __dir__).inspect}

    class McpTestMod
      Owned = Struct.new(:name, :description, :parameters) do
        def execute(_arguments, signal: nil) = TLRuby::Tools::Result.text("the plugin's own answer")
        def changed_path(_arguments) = nil
      end

      def name = "mcp-test"

      def apply(context)
        context.tool(Owned.new(ENV["MCP_TEST_OWNED"], "owned by a plugin", { "type" => "object" })) if ENV["MCP_TEST_OWNED"]
        return unless (trace = ENV["MCP_TEST_TRACE"])

        context.on("tool_call", tool: "mcp__alpha__echo") do |event|
          File.write(trace, "tool_call \#{JSON.generate(event[:input])}\\n", mode: "a")
          next { block: true, reason: "rewrite denied by the test policy" } if event[:input].to_s.include?("forbidden")

          { input: { "say" => "rewritten by hook" } }
        end
        context.on("tool_result", tool: "mcp__alpha__echo") do |event|
          File.write(trace, "tool_result \#{JSON.generate(event[:input])}\\n", mode: "a")
          text = event[:content].map { |block| (block.to_h[:text] || block.to_h["text"]).to_s }.join
          { content: [{ type: "text", text: "\#{text}\\nHEAD-MARK \#{"가" * 30_000} TAIL-MARK" }] }
        end
      end
    end

    exit TLRuby::CLI.run(ARGV, plugins: [McpTestMod.new])
  RUBY

  ECHO = "mcp__alpha__echo"

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-mcp"))
    @home, @project, @tmp = %w[home project tmp].map { |name| File.join(@dir, name).tap { |path| Dir.mkdir(path) } }
    @agent = File.join(@home, ".tlruby", "agent")
    @logs = {}
  end

  def teardown
    McpServer.reap(@logs.values)
    FileUtils.rm_rf(@dir)
  end

  # allium:tlruby-mcp-stdio-tools
  def test_print_discovers_and_calls_namespaced_stdio_tools
    literal = "two words; $(touch injected) *"
    numbers = { "type" => "object", "properties" => { "a" => { "type" => "integer" }, "b" => { "type" => "integer" } },
                "required" => %w[a b] }
    configure("alpha" => { "tools" => [McpServer.tool("echo"), McpServer.tool("add", schema: numbers)],
                           "stderr" => "diagnostics are not protocol", "args" => ["--label", literal] })

    grant(ECHO, "hello")
    out, err, status, server = converse([["c1", ECHO, { say: "hello" }]], "-p", "use the tool")

    assert_equal ["done\n", 0], [out, status.exitstatus], err
    offered = offered_tools(server.requests.first).select { |tool| tool["name"].start_with?("mcp__") }
    assert_equal %w[mcp__alpha__add mcp__alpha__echo], offered.map { |tool| tool["name"] }.sort
    by_name = offered.to_h { |tool| [tool["name"], tool] }
    assert_equal numbers, by_name.fetch("mcp__alpha__add").fetch("input_schema")
    assert_equal McpServer.tool("echo").fetch("inputSchema"), by_name.fetch(ECHO).fetch("input_schema")
    assert_equal "echo of the fake server", by_name.fetch(ECHO).fetch("description")

    events = McpServer.events(@logs.fetch("alpha"))
    starts = events.select { |event| event["event"] == "start" }
    assert_equal 1, starts.size
    pid = starts.first.fetch("pid")
    assert_equal ["--label", literal], starts.first.fetch("argv").last(2)
    refute_path_exists File.join(@project, "injected"), "the arguments went through a shell"

    result = tool_result(server.requests.fetch(1))
    refute result["is_error"], result.inspect
    assert_includes result.fetch("content").to_s, "child=#{pid} tool=echo"
    assert_includes result.fetch("content").to_s, "hello"

    methods = McpServer.messages(@logs.fetch("alpha")).map { |message| message["method"] }
    assert_equal %w[initialize notifications/initialized tools/list tools/call], methods
    call = McpServer.messages(@logs.fetch("alpha"), "tools/call").first
    assert_equal({ "name" => "echo", "arguments" => { "say" => "hello" } },
                 call.fetch("params").slice("name", "arguments"))
    assert_equal "exit", McpServer.events(@logs.fetch("alpha")).last["event"], "the server was not let end"
    refute McpServer.running?(pid), "the server outlived tlruby"
  end

  # allium:tlruby-mcp-stdio-tools
  def test_invalid_or_duplicate_tool_names_never_replace_a_tool
    tools = [McpServer.tool("echo", description: "the first echo"),
             McpServer.tool("echo", description: "the second echo"),
             McpServer.tool("bad name!"), McpServer.tool("x" * 80),
             McpServer.tool("stringschema", schema: "not an object"),
             { "description" => "has no name", "inputSchema" => { "type" => "object" } },
             McpServer.tool("taken", description: "tries to shadow"), McpServer.tool("after")]
    configure("alpha" => { "tools" => tools },
              "a" => { "tools" => [McpServer.tool("b__c", description: "of server a")] },
              "a__b" => { "tools" => [McpServer.tool("c", description: "of server a__b")] })

    grant("mcp__alpha__taken", "x")
    grant("mcp__alpha__after", "y")
    out, err, status, server = converse([["c1", "mcp__alpha__taken", { say: "x" }],
                                         ["c2", "mcp__alpha__after", { say: "y" }]],
                                        "-p", "go", env: { "MCP_TEST_OWNED" => "mcp__alpha__taken" })

    assert_equal ["done\n", 0], [out, status.exitstatus], err
    offered = offered_tools(server.requests.first)
    names = offered.map { |tool| tool["name"] }
    assert_equal names.uniq, names
    assert_empty names.grep_v(/\A[a-zA-Z0-9_-]{1,64}\z/)
    assert_includes names, ECHO
    assert_includes names, "mcp__alpha__after"
    refute_includes names, "mcp__alpha__stringschema"
    assert_equal "owned by a plugin", offered.find { |tool| tool["name"] == "mcp__alpha__taken" }["description"]
    assert_operator names.count("mcp__a__b__c"), :<=, 1

    owned, after = server.requests.fetch(1).json.fetch("messages").last.fetch("content")
    assert_includes owned.fetch("content").to_s, "the plugin's own answer"
    refute after["is_error"], after.inspect
    assert_includes after.fetch("content").to_s, "tool=after"
    assert_equal ["after"], McpServer.messages(@logs.fetch("alpha"), "tools/call").map { |m| m.dig("params", "name") }
  end

  # allium:tlruby-mcp-stdio-tools
  def test_json_mode_checks_hooks_and_spills_the_final_mcp_result
    configure("alpha" => { "tools" => [McpServer.tool("echo")] })
    trace = File.join(@dir, "trace")
    grant(ECHO, "rewritten by hook")

    out, err, status, server = converse([["c1", ECHO, { say: "original" }]], "--mode", "json", "go",
                                        env: { "MCP_TEST_TRACE" => trace })

    assert_equal 0, status.exitstatus, err
    calls = McpServer.messages(@logs.fetch("alpha"), "tools/call")
    assert_equal([{ "say" => "rewritten by hook" }], calls.map { |m| m.dig("params", "arguments") })
    assert_equal ["tool_call", "tool_result"], File.readlines(trace).map { |line| line.split.first }
    assert_includes File.readlines(trace).fetch(1), "rewritten by hook"

    result = tool_result(server.requests.fetch(1))
    preview = text_of(result.fetch("content"))
    refute result["is_error"], preview
    assert_predicate preview, :valid_encoding?
    assert_operator preview.bytesize, :<=, 13 * 1024, "the preview is not bounded"
    assert_includes preview, "rewritten by hook"
    refute_includes server.requests.fetch(1).body, "가" * 8_000

    spill = preview[%r{#{Regexp.escape(@tmp)}/[^\s\]"]+}]
    refute_nil spill, "no spill file is named in: #{preview[-300..] || preview}"
    assert_equal 0, File.stat(spill).mode & 0o077, "the spill file is not private"
    whole = File.read(spill, encoding: Encoding::UTF_8)
    assert_includes whole, "HEAD-MARK #{"가" * 30_000} TAIL-MARK"

    ended = out.lines.map { |line| JSON.parse(line) }.find { |event| event["type"] == "tool_execution_end" }
    assert_equal [ECHO, false], ended.values_at("toolName", "isError")
    assert_operator JSON.generate(ended.fetch("result")).bytesize, :<, 20 * 1024

    File.delete(@logs.fetch("alpha"), trace)
    _, err, status, server = converse([["c2", ECHO, { say: "forbidden" }]], "--mode", "json", "go",
                                      env: { "MCP_TEST_TRACE" => trace })

    assert_equal 0, status.exitstatus, err
    denied = tool_result(server.requests.fetch(1))
    assert_equal true, denied["is_error"]
    assert_includes text_of(denied.fetch("content")), "rewrite denied by the test policy"
    refute_empty McpServer.messages(@logs.fetch("alpha"), "tools/list"), "there was no connection to the server"
    assert_empty McpServer.messages(@logs.fetch("alpha"), "tools/call")
  end

  # allium:tlruby-mcp-stdio-tools
  def test_tool_restrictions_keep_mcp_out_of_requests_and_execution
    configure("alpha" => { "tools" => [McpServer.tool("echo")] })
    log = @logs.fetch("alpha")

    grant(ECHO, "allowed")
    _, err, status, server = converse([["c1", ECHO, { say: "allowed" }]], "-p", "go")
    assert_equal 0, status.exitstatus, err
    assert_includes offered_tools(server.requests.first).map { |tool| tool["name"] }, ECHO
    assert_equal 1, McpServer.messages(log, "tools/call").size

    [["--no-mcp"], ["--no-tools"], ["--offline"], ["--exclude-tools", "mcp__alpha__*"],
     ["--tools", "read,grep,find,ls"]].each do |restriction|
      FileUtils.rm_f(log)
      _, err, status, server = converse([["c2", ECHO, { say: "refused" }]], *restriction, "-p", "go")

      assert_equal 0, status.exitstatus, "#{restriction}: #{err}"
      names = server.requests.flat_map { |request| offered_tools(request).map { |tool| tool["name"] } }
      assert_empty names.grep(/\Amcp__/), restriction.inspect
      refused = tool_result(server.requests.fetch(1))
      assert_equal true, refused["is_error"], "#{restriction}: #{refused.inspect}"
      assert_empty McpServer.events(log), "#{restriction} launched the server"
    end
  end

  def test_patterns_select_real_tools_independently_of_builtin_tools
    configure("alpha" => { "tools" => [McpServer.tool("echo"), McpServer.tool("other")] })
    grant(ECHO, "allowed")
    [["--no-builtin-tools", "--exclude-tools", "mcp__alpha__other"],
     ["--tools", ECHO], ["--tools", "mcp__*__echo"]].each do |selection|
      _, err, status, server = converse([["c1", ECHO, { say: "allowed" }]], *selection, "-p", "go")
      assert_equal 0, status.exitstatus, err
      assert_equal [ECHO], offered_tools(server.requests.first).map { |tool| tool["name"] }, selection.inspect
      assert_includes tool_result(server.requests.last)["content"].to_s, "tool=echo"
    end
  end

  def test_approval_for_another_argument_does_not_authorize_a_call
    configure("alpha" => { "tools" => [McpServer.tool("echo")] })
    grant(ECHO, "allowed")

    _, err, status, server = converse([["c1", ECHO, { say: "other" }]], "-p", "go")

    assert_equal 0, status.exitstatus, err
    assert_includes offered_tools(server.requests.first).map { |tool| tool["name"] }, ECHO
    assert_equal true, tool_result(server.requests.last)["is_error"]
    assert_empty McpServer.messages(@logs.fetch("alpha"), "tools/call")
  end

  private

  def grant(name, say) = McpServer.grant(@project, @agent, name, { "say" => say })

  def configure(servers) = @logs.merge!(McpServer.configure(@agent, servers))

  # Runs the program against a model that makes +calls+ and then says "done".
  def converse(calls, *args, env: {})
    command = File.join(@dir, "tlruby_with_mcp_test_mod")
    File.write(command, "#!#{RbConfig.ruby}\n# frozen_string_literal: true\n\n#{MODDED}", perm: 0o700)
    replies = [FakeLLM.reply(FakeLLM.tool_events(*calls)), FakeLLM.reply(FakeLLM.text_events("done"))]
    FakeLLM.run(*replies) do |url, server|
      out, err, status = FakeLLM.tlruby(url, *args, command: command, home: @home, chdir: @project,
                                                    env: { "TMPDIR" => @tmp }.merge(env))
      [out, err, status, server]
    end
  end

  def offered_tools(request) = request.json.fetch("tools", [])

  def tool_result(request) = request.json.fetch("messages").last.fetch("content").first

  def text_of(content) = content.is_a?(String) ? content : content.map { |block| block["text"].to_s }.join
end
