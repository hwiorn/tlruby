# frozen_string_literal: true

require "test_helper"
require "async"
require "socket"
require "tlruby"
require "tlruby/cli/first_run"
require "tlruby/tools/policy"
require "tlruby/tools/sandbox"
require "support/acp_app"
require "support/session_files"

# `tlruby --acp` as an editor sees it: the real executable over its pipes.
class ACPTest < Minitest::Test
  include SessionFiles

  WITH_PLUGINS = File.expand_path("support/tlruby_acp_with_plugins", __dir__)
  SHORT_RETRIES = File.expand_path("support/tlruby_with_short_retries", __dir__)
  WITH_LIMITS = File.expand_path("support/tlruby_with_limits", __dir__)
  CANCEL_SECONDS = 0.1

  # A tlruby --acp on a FakeLLM server that answers with +replies+. Yields the
  # app, the server and a folder, and checks every line tlruby wrote.
  def with_app(*replies, env: {}, command: FakeLLM::EXE, args: ["--acp"])
    Dir.mktmpdir("tlruby-acp") do |folder|
      home = File.join(folder, "home")
      work = File.join(folder, "work")
      [home, work].each { |path| Dir.mkdir(path) }
      FakeLLM.run(*replies) do |url, server|
        app = ACPApp.new(url, home, env: env, command: command, args: args)
        begin
          yield app, server, File.realpath(work), home
        ensure
          app.close
          assert_empty app.violations, "tlruby wrote what the ACP schema does not allow"
        end
      end
    end
  end

  def test_an_editor_gets_the_skills_and_templates_of_the_chosen_profile
    with_app(text_reply("done"), args: %w[--acp --profile work]) do |app, server, work, home|
      agent = File.join(home, ".tlruby", "agent")
      profile = File.join(home, ".tlruby", "profiles", "work")
      { agent => "of-default", profile => "of-work" }.each do |folder, name|
        FileUtils.mkdir_p(File.join(folder, "skills", name))
        File.write(File.join(folder, "skills", name, "SKILL.md"), "---\ndescription: Does #{name}.\n---\nSteps.\n")
      end
      FileUtils.mkdir_p(File.join(profile, "prompts"))
      File.write(File.join(profile, "prompts", "review.md"), "Review $1 with care.\n")

      app.initialize!
      session = app.new_session(work)
      app.response_to(app.prompt(session, "/review follow.rb"))
      request = server.requests.last.json

      assert_includes JSON.generate(request.fetch("system")), "<name>of-work</name>"
      refute_includes JSON.generate(request.fetch("system")), "of-default"
      assert_includes JSON.generate(request.fetch("messages")), "Review follow.rb with care."

      app.response_to(app.prompt(session, "/skill:of-work"))

      assert_includes JSON.generate(server.requests.last.json.fetch("messages")), "Steps."
      refute_includes app.errors, "IO::Buffer", "Ruby warned while the skill was read"
    end
  end

  def test_an_editor_lists_and_calls_the_same_qualified_plugin_commands_as_the_terminal
    with_app(text_reply("done"), text_reply("again")) do |app, server, work, home|
      agent = File.join(home, ".tlruby", "agent")
      marker = File.join(home, "commands")
      FileUtils.mkdir_p([File.join(agent, "plugins"), File.join(agent, "prompts")])
      File.write(File.join(agent, "prompts", "review.md"), "Check $1.\n")
      File.write(File.join(agent, "prompts", "status.md"), "Status of $1.\n")
      %w[alpha beta].each do |name|
        File.write(File.join(agent, "plugins", "#{name}.rb"), <<~PLUGIN)
          TLRuby.plugin("#{name}") do |context|
            %w[review deploy status].each do |cmd|
              context.command(cmd, description: "Command of #{name}") do |arg|
                File.write(#{marker.inspect}, "#{name}:\#{cmd} \#{arg}\\n", mode: "a")
              end
            end
          end
        PLUGIN
      end

      app.initialize!
      session = app.new_session(work)
      update = app.read_until { |msg| msg.dig("params", "update", "sessionUpdate") == "available_commands_update" }
      names = update.dig("params", "update", "availableCommands").map { |entry| entry.fetch("name") }
      assert_equal names.uniq, names
      %w[review alpha:review beta:review deploy beta:deploy alpha:status beta:status].each { |n| assert_includes names, n }
      refute_includes names, "status"
      assert_includes names, "prompt:status"
      %w[deploy beta:deploy alpha:review beta:status].each do |cmd|
        answer = app.response_to(app.prompt(session, "/#{cmd} argument"))
        assert_equal "end_turn", answer.dig("result", "stopReason"), answer.inspect
      end
      assert_empty server.requests
      assert_equal %w[alpha:deploy beta:deploy alpha:review beta:status].map { |n| "#{n} argument" },
                   File.readlines(marker, chomp: true)
      app.response_to(app.prompt(session, "/review review.rb"))
      assert_includes server.requests.first.last_said, "Check review.rb."
      app.response_to(app.prompt(session, "/prompt:status project"))
      assert_includes server.requests.last.last_said, "Status of project."
    end
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def text_reply(*pieces) = FakeLLM.reply(FakeLLM.text_events(*pieces))

  def tool_reply(*calls) = FakeLLM.reply(FakeLLM.tool_events(*calls))

  def error_reply(status, message)
    FakeLLM.raw(JSON.generate({ type: "error", error: { type: "error", message: message } }), status: status)
  end

  # The start of a reply of which only +text+ has arrived.
  def half_reply(text, finish:)
    events = [FakeLLM.message_start, { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } },
              { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: text } }]
    FakeLLM.reply(events, finish: finish)
  end

  def text_block(text) = ACP::Types::ContentBlock::Text.new(text: text)

  def prompt_request(session, *blocks) = ACP::Types::PromptRequest.new(session_id: session, prompt: blocks)

  def sdk_session(client, cwd)
    client.new_session(ACP::Types::NewSessionRequest.new(cwd: cwd, mcp_servers: [])).session_id
  end

  def permission(outcome)
    ->(_request) { ACP::Types::RequestPermissionResponse.new(outcome: outcome) }
  end

  def selected(option) = permission(ACP::Types::RequestPermissionOutcome::Selected.new(option_id: option))

  def stop_reason(response) = response.fetch("result").fetch("stopReason")

  def tool_updates(app, id)
    app.updates.select { |update| update["toolCallId"] == id }
  end

  def final_update(app, id) = tool_updates(app, id).last

  # What the model was told of a call, however the request carries it.
  def told(result)
    content = result.fetch("content")
    content.is_a?(String) ? content : content.map { |block| block["text"] }.join
  end

  def shown(update)
    update.fetch("content").filter_map { |item| item.dig("content", "text") }.join
  end

  def alive?(pid)
    Process.kill(0, pid)
    File.read("/proc/#{pid}/stat").split(") ").last[0] != "Z"
  rescue Errno::ESRCH, Errno::ENOENT
    false
  end

  # ---------------------------------------------------------------- the checker

  def test_the_schema_checker_rejects_messages_that_break_the_schema
    schema = ACPSchema.new
    good = { "jsonrpc" => "2.0", "id" => 1, "result" => { "stopReason" => "end_turn" } }
    update = { "jsonrpc" => "2.0", "method" => "session/update", "params" => {
      "sessionId" => "s", "update" => { "sessionUpdate" => "agent_message_chunk",
                                        "content" => { "type" => "text", "text" => "a" } }
    } }

    assert_empty schema.problems(good, asked: "session/prompt")
    assert_empty schema.problems(update)

    wrong = [good.merge("result" => { "stopReason" => "finished" }), good.merge("result" => {}),
             good.merge("result" => { "stopReason" => "end_turn", "stopReson" => 1 })]
    wrong.each { |message| refute_empty schema.problems(message, asked: "session/prompt"), message.inspect }
    bad_update = JSON.parse(JSON.generate(update))
    bad_update["params"]["update"]["content"] = { "type" => "text" }
    refute_empty schema.problems(bad_update)
    refute_empty schema.problems(update.merge("method" => "session/updated"))
    refute_empty schema.problems(good.merge("jsonrpc" => "1.0"), asked: "session/prompt")
  end

  # ---------------------------------------------------------------- initialize

  def test_answers_initialize_with_version_one
    with_app do |app, _server, _work|
      client = ACP::ClientConnection.build(transport: ACP::Transport::Stdio.new(input: app, output: app),
                                           permission: ->(_request) {}, logger: ACPApp::Logger.new)
      client.start
      reply = client.connect(ACP::Types::InitializeRequest.new(protocol_version: 1))

      refute_kind_of ACP::RequestError, reply, "agent did not answer initialize"
      assert_equal 1, reply.protocol_version, "agent did not answer initialize"
    end
  end

  def test_offers_only_what_is_implemented
    with_app do |app|
      result = app.initialize!.fetch("result")

      assert_equal 1, result["protocolVersion"]
      assert_equal({ "loadSession" => true,
                     "promptCapabilities" => { "image" => false, "audio" => false, "embeddedContext" => false },
                     "mcpCapabilities" => { "http" => false, "sse" => false },
                     "sessionCapabilities" => {} }, result["agentCapabilities"])
      assert_equal [], result["authMethods"]
      assert_equal({ "name" => "tlruby", "title" => "tlruby", "version" => TLRuby::VERSION }, result["agentInfo"])
    end
  end

  def test_answers_a_higher_unknown_version_with_version_one
    with_app do |app|
      response = app.call("initialize", { protocolVersion: 99 })

      assert_equal 1, response.fetch("result").fetch("protocolVersion")
    end
  end

  def test_refuses_session_new_before_initialize
    with_app do |app, _server, work, home|
      response = app.call("session/new", { cwd: work, mcpServers: [] })

      assert_equal(-32_600, response.fetch("error").fetch("code"))
      assert_empty session_files(home)
      assert_equal 1, app.initialize!.fetch("result").fetch("protocolVersion")
    end
  end

  # ---------------------------------------------------------------- bad input

  def test_answers_a_line_that_is_not_json_with_a_parse_error_and_keeps_going
    with_app do |app|
      app.raw("not json {")
      app.raw("\xff\xfe{}".b.force_encoding(Encoding::UTF_8))

      2.times do
        response = app.read

        assert_equal [nil, -32_700], [response["id"], response.dig("error", "code")]
      end
      app.raw("")
      assert_equal 1, app.initialize!.fetch("result").fetch("protocolVersion")
    end
  end

  def test_answers_a_message_that_is_not_a_request_with_invalid_request
    with_app do |app|
      ['[{"jsonrpc":"2.0","id":1,"method":"initialize"}]', "7", '{"jsonrpc":"1.0","id":1,"method":"initialize"}',
       '{"jsonrpc":"2.0","id":{},"method":"initialize"}', '{"jsonrpc":"2.0","id":1,"method":5}'].each do |line|
        app.raw(line)

        assert_equal(-32_600, app.read.fetch("error").fetch("code"), line)
      end
      assert app.initialize!.key?("result")
    end
  end

  def test_answers_an_unknown_method_with_method_not_found
    with_app do |app|
      app.initialize!
      %w[session/set_model authenticate _made/up nonsense].each do |method|
        assert_equal(-32_601, app.call(method, {}).fetch("error").fetch("code"), method)
      end
      app.notify("session/unheard_of", {})
      app.notify("$/cancel_request", { requestId: 1 })

      assert app.initialize!.key?("result")
    end
  end

  def test_answers_parameters_of_the_wrong_type_with_invalid_params
    with_app do |app, _server, work|
      assert_equal(-32_602, app.call("initialize", { protocolVersion: "1" }).dig("error", "code"))
      assert_equal(-32_602, app.call("initialize", []).dig("error", "code"))
      app.initialize!
      session = app.new_session(work)
      [["session/new", { cwd: 5, mcpServers: [] }], ["session/new", { cwd: work }],
       ["session/new", { cwd: work, mcpServers: {} }], ["session/new", { cwd: "#{work}/none", mcpServers: [] }],
       ["session/prompt", { sessionId: session, prompt: "hi" }], ["session/prompt", { sessionId: 3, prompt: [] }],
       ["session/prompt", { sessionId: session, prompt: [5] }],
       ["session/prompt", { sessionId: session, prompt: [{ type: "text" }] }],
       ["session/prompt", { sessionId: session, prompt: [{ type: "resource_link", uri: "file:///a" }] }]]
        .each do |method, params|
          assert_equal(-32_602, app.call(method, params).dig("error", "code"), "#{method} #{params}")
        end
      app.notify("session/cancel", { sessionId: 9 })

      assert app.initialize!.key?("result")
    end
  end

  def test_refuses_a_line_longer_than_the_bound_and_keeps_going
    with_app do |app|
      app.raw("#{" " * (9 * 1024 * 1024)}{}")

      response = app.read
      assert_equal [nil, -32_600], [response["id"], response.dig("error", "code")]
      assert_equal 1, app.initialize!.fetch("result").fetch("protocolVersion")
    end
  end

  def test_refuses_a_relative_cwd
    with_app do |app, _server, _work, home|
      app.initialize!
      response = app.call("session/new", { cwd: "work", mcpServers: [] })

      assert_equal(-32_602, response.dig("error", "code"))
      assert_match(/absolute/, response.dig("error", "message"))
      assert_empty session_files(home)
    end
  end

  def test_refuses_an_unknown_session_id
    with_app(text_reply("unused")) do |app, server|
      app.initialize!
      response = app.response_to(app.prompt("nowhere", "hi"))

      assert_equal(-32_002, response.dig("error", "code"))
      assert_equal "nowhere", response.dig("error", "data", "sessionId")
      app.notify("session/cancel", { sessionId: "nowhere" })
      assert app.initialize!.key?("result")
      assert_empty server.requests
    end
  end

  def test_ignores_an_answer_to_a_request_never_sent
    with_app(text_reply("네")) do |app, _server, work|
      app.initialize!
      app.answer(4242, { outcome: { outcome: "selected", optionId: "allow" } })
      app.raw('{"jsonrpc":"2.0","id":"x","error":{"code":-1,"message":"no"}}')
      session = app.new_session(work)

      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "hi")))
    end
  end

  # ---------------------------------------------------------------- output

  def test_stdout_carries_only_protocol_messages_and_logs_go_to_stderr
    calls = tool_reply(["t1", "bash", { "command" => "echo from-the-tool" }])
    env = { "TLRUBY_TEST_PLUGINS" => "noisy" }
    with_app(calls, text_reply("끝"), command: WITH_PLUGINS, env: env) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)

      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "run")))
      app.close
      ["puts while loading", "a write to STDOUT", "a warning from a plugin", "printed by a hook",
       "printed by a child process"].each { |line| assert_includes app.errors, line }
      app.received.each { |line| assert_equal "2.0", JSON.parse(line)["jsonrpc"], line }
    end
  end

  def test_an_editors_prompt_and_tool_calls_pass_the_hooks_of_plugins
    calls = tool_reply(["t1", "write", { "path" => "made.txt", "content" => "x" }])
    env = { "TLRUBY_TEST_PLUGINS" => "hooked" }
    with_app(calls, text_reply("끝"), command: WITH_PLUGINS, env: env) do |app, server, work|
      app.initialize!
      session = app.new_session(work)

      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "make it")))
      sent = JSON.generate(server.requests.last.json.fetch("messages"))
      assert_includes sent, "make it (rpc)"
      assert_includes sent, "no writing here"
      refute_path_exists File.join(work, "made.txt")
    end
  end

  def test_exits_quietly_and_stops_tools_when_the_app_closes_the_pipe
    calls = tool_reply(["t1", "bash", { "command" => "echo $$ > pid; sleep 30" }])
    with_app(calls) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)
      app.prompt(session, "run")
      app.consent([session, "t1", { "command" => "echo $$ > pid; sleep 30" }])
      pid_file = File.join(work, "pid")
      wait_until(5) { File.exist?(pid_file) && File.read(pid_file).end_with?("\n") }
      pid = Integer(File.read(pid_file))

      status = app.close(3)

      assert status, "tlruby did not end when its input closed"
      assert_equal [0, ""], [status.exitstatus, app.errors]
      wait_until(2) { !alive?(pid) }
    end
  end

  def test_a_terminate_signal_stops_tools_and_ends_the_program
    calls = tool_reply(["t1", "bash", { "command" => "echo $$ > pid; sleep 30" }])
    with_app(calls) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)
      app.prompt(session, "run")
      app.consent([session, "t1", { "command" => "echo $$ > pid; sleep 30" }])
      pid_file = File.join(work, "pid")
      wait_until(5) { File.exist?(pid_file) && File.read(pid_file).end_with?("\n") }
      pid = Integer(File.read(pid_file))

      Process.kill(:TERM, app.process.pid)

      assert app.process.join(patient(3)), "tlruby did not end on SIGTERM"
      assert_equal 143, app.process.value.exitstatus
      wait_until(2) { !alive?(pid) }
      app.close
      assert_equal "", app.errors
    end
  end

  def test_exits_quietly_when_the_app_stops_reading
    pieces = Array.new(200) { "x" * 1024 }
    with_app(text_reply(*pieces)) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)
      app.hang_up
      app.prompt(session, "길게")

      assert app.process.join(patient(5)), "tlruby did not end when nothing reads its output"
      assert_equal 0, app.process.value.exitstatus
      app.close
      assert_equal "", app.errors
    end
  end

  def test_version_and_usage_load_no_acp_code
    library = File.expand_path("../lib/tlruby", __dir__)
    script = <<~RUBY
      require #{library.dump}
      require "stringio"
      TLRuby::CLI.run(["--version"], out: StringIO.new)
      TLRuby::CLI.run(["--help"], out: StringIO.new, err: StringIO.new)
      puts $LOADED_FEATURES.grep(%r{tlruby/acp|/async/|tlruby/agent}).size
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert_equal ["0\n", "", 0], [out, err, status.exitstatus]
  end

  # ---------------------------------------------------------------- conversation

  def test_streams_text_and_thinking_and_ends_the_turn
    events = [FakeLLM.message_start,
              *FakeLLM.block(0, { type: "thinking", thinking: "", signature: "" },
                             { type: "thinking_delta", thinking: "생각 " }, { type: "thinking_delta", thinking: "중" }),
              *FakeLLM.text_block(1, "안녕", "하세요"), *FakeLLM.message_end]
    with_app(FakeLLM.reply(events)) do |app, server, work, home|
      client = app.client
      session = sdk_session(client, work)
      response = client.prompt_session(prompt_request(session, text_block("인사"))) { |_update| nil }

      assert_equal "end_turn", response.stop_reason
      assert_equal ["안녕", "하세요"], app.texts
      assert_equal ["생각 ", "중"], app.texts("agent_thought_chunk")
      assert_equal 1, app.updates.filter_map { |update| update["messageId"] }.uniq.size
      assert_equal "인사", server.requests.first.spoken.dig("messages", 0, "content", 0, "text")
      roles = records(session_files(home).fetch(0)).filter_map { |record| record.dig("message", "role") }
      assert_equal %w[user assistant], roles
    end
  end

  def test_a_session_remembers_the_turns_before
    with_app(text_reply("하나"), text_reply("둘")) do |app, server, work|
      client = app.client
      session = sdk_session(client, work)
      2.times { |turn| client.prompt_session(prompt_request(session, text_block("#{turn}"))) { |_update| nil } }

      roles = server.requests.last.spoken["messages"].map { |message| message["role"] }
      assert_equal %w[user assistant user], roles
    end
  end

  def test_an_editors_session_keeps_each_result_of_several_calls_as_it_ends
    calls = [["t1", "bash", { command: "echo one" }], ["t2", "bash", { command: "echo two" }]]
    with_app(tool_reply(*calls), text_reply("done")) do |app, _, work, home|
      app.initialize!
      app.response_to(app.prompt(app.new_session(work), "run both"))
      kept = records(session_files(home).fetch(0)).filter_map do |record|
        record.dig("data", "message", "toolCallId") if record["customType"] == "tlruby.tool_result"
      end

      assert_equal %w[t1 t2], kept.sort
    end
  end

  def test_sends_a_resource_link_to_the_model_as_text
    with_app(text_reply("네")) do |app, server, work|
      client = app.client
      session = sdk_session(client, work)
      link = ACP::Types::ContentBlock::ResourceLink.new(name: "main.rb", uri: "file://#{work}/main.rb")
      response = client.prompt_session(prompt_request(session, text_block("이 파일 "), link)) { |_update| nil }

      assert_equal "end_turn", response.stop_reason
      blocks = server.requests.first.spoken.dig("messages", 0, "content")
      assert_equal ["이 파일 ", "[main.rb](file://#{work}/main.rb)"], blocks.map { |block| block["text"] }
    end
  end

  def test_an_empty_prompt_ends_the_turn_without_asking_the_model
    with_app(text_reply("unused")) do |app, server, work|
      app.initialize!
      session = app.new_session(work)
      [[], [{ type: "text", text: "  \n" }]].each do |blocks|
        response = app.call("session/prompt", { sessionId: session, prompt: blocks })

        assert_equal "end_turn", stop_reason(response), blocks.inspect
      end
      assert_empty server.requests
    end
  end

  def test_refuses_image_input_that_was_not_advertised
    with_app(text_reply("unused")) do |app, server, work|
      app.initialize!
      session = app.new_session(work)
      [{ type: "image", data: "aGk=", mimeType: "image/png" }, { type: "audio", data: "aGk=", mimeType: "audio/wav" },
       { type: "resource", resource: { uri: "file:///a", text: "a" } }].each do |block|
        response = app.call("session/prompt", { sessionId: session, prompt: [block] })

        assert_equal(-32_602, response.dig("error", "code"), block[:type])
      end
      assert_empty server.requests
    end
  end

  def test_shows_tool_calls_with_their_kind_status_locations_and_diffs
    calls = tool_reply(["w1", "write", { "path" => "note.txt", "content" => "하나\n둘\n" }])
    changes = tool_reply(["e1", "edit", { "path" => "note.txt", "edits" => [{ "oldText" => "둘", "newText" => "셋" }] }])
    reads = tool_reply(["r1", "read", { "path" => "note.txt", "offset" => 2 }], ["x1", "read", { "path" => "none.txt" }])
    with_app(calls, changes, reads, text_reply("끝")) do |app, _server, work|
      edit = { "path" => "note.txt", "edits" => [{ "oldText" => "둘", "newText" => "셋" }] }
      client = app.client(permission: allowing("e1", edit))
      client.prompt_session(prompt_request(sdk_session(client, work), text_block("go"))) { |_update| nil }
      note = File.join(work, "note.txt")

      first, second, last = tool_updates(app, "w1")
      assert_equal ["tool_call", "pending", "edit", "write", [{ "path" => note }]],
                   first.values_at("sessionUpdate", "status", "kind", "name", "locations")
      assert_equal "write note.txt", first["title"]
      assert_equal({ "path" => "note.txt", "content" => "하나\n둘\n" }, first["rawInput"])
      assert_equal %w[tool_call_update in_progress], second.values_at("sessionUpdate", "status")
      assert_equal "completed", last["status"]
      assert_equal({ "type" => "diff", "path" => note, "oldText" => nil, "newText" => "하나\n둘\n" },
                   last["content"].first)
      assert_equal({ "type" => "diff", "path" => note, "oldText" => "하나\n둘\n", "newText" => "하나\n셋\n" },
                   final_update(app, "e1")["content"].first)
      assert_equal ["read", [{ "path" => note, "line" => 2 }]], tool_updates(app, "r1").first.values_at("kind", "locations")
      assert_equal "셋\n", shown(final_update(app, "r1"))
      assert_equal "failed", final_update(app, "x1")["status"]
      assert_match(/none\.txt/, shown(final_update(app, "x1")))
    end
  end

  def test_shows_the_output_of_a_running_command_and_its_kind
    calls = tool_reply(["b1", "bash", { "command" => "echo 먼저; sleep 0.4; echo 나중" }])
    with_app(calls, text_reply("끝")) do |app, _server, work|
      client = app.client(permission: allowing("b1", { "command" => "echo 먼저; sleep 0.4; echo 나중" }))
      client.prompt_session(prompt_request(sdk_session(client, work), text_block("go"))) { |_update| nil }

      updates = tool_updates(app, "b1")
      assert_equal ["execute", "bash: echo 먼저; sleep 0.4; echo 나중"], updates.first.values_at("kind", "title")
      partials = updates.select { |update| update["status"] == "in_progress" && update["content"] }
      assert(partials.any? { |update| shown(update).include?("먼저") && !shown(update).include?("나중") },
             "no partial output was shown while the command ran")
      assert_includes shown(updates.last), "나중"
      assert_equal "completed", updates.last["status"]
    end
  end

  def test_two_sessions_in_different_folders_run_bash_and_read_at_the_same_time
    # Each says in its own folder, the only one it may write, that it runs.
    both = "[ -e ../first/here ] && [ -e ../second/here ]"
    command = "touch here; for i in $(seq 200); do #{both} && break; sleep 0.02; done; " \
              "#{both} && echo together; cat name.txt; pwd"
    reply = lambda do |request|
      answered = request.json.fetch("messages").last.fetch("content").any? { |block| block["type"] == "tool_result" }
      next text_reply("끝") if answered

      tool_reply(["b", "bash", { "command" => command }], ["r", "read", { "path" => "name.txt" }])
    end
    with_app(reply) do |app, _server, work, home|
      folders = %w[first second].map do |name|
        File.join(work, name).tap do |folder|
          Dir.mkdir(folder)
          File.write(File.join(folder, "name.txt"), "#{name}\n")
        end
      end
      app.initialize!
      sessions = folders.map { |folder| app.new_session(folder) }
      ids = sessions.map { |session| app.prompt(session, "go") }
      app.consent(*sessions.map { |session| [session, "b", { "command" => command }] })
      done = [app.response_to(ids.first, 20)]
      done << (app.messages.find { |message| message["id"] == ids.last } || app.response_to(ids.last, 20))

      assert_equal %w[end_turn end_turn], done.map { |response| stop_reason(response) }
      sessions.zip(folders, %w[first second]).each do |session, folder, name|
        results = app.updates(session).select { |update| update["status"] == "completed" }
        bash = results.find { |update| update["toolCallId"] == "b" }
        assert_equal "together\n#{name}\n#{folder}\n", shown(bash)
        assert_equal "#{name}\n", shown(results.find { |update| update["toolCallId"] == "r" })
        stored = Dir.glob("*.jsonl", base: session_folder(home, folder)).fetch(0)
        assert_equal folder, records(File.join(session_folder(home, folder), stored)).first["cwd"]
      end
    end
  end

  def wait_for_first_answer(app, session)
    event = app.read_until do |message|
      message["method"] == "session/update" && message.dig("params", "sessionId") == session &&
        message.dig("params", "update", "sessionUpdate") == "agent_message_chunk"
    end
    assert_equal "시작", event.dig("params", "update", "content", "text")
  end

  def test_refuses_a_second_prompt_while_one_is_running
    with_app(half_reply("시작", finish: :hang), text_reply("다음")) do |app, server, work|
      app.initialize!
      session = app.new_session(work)
      first = app.prompt(session, "하나")
      wait_for_first_answer(app, session)

      second = app.response_to(app.prompt(session, "둘"))

      assert_equal(-32_600, second.dig("error", "code"))
      assert_match(/already running/, second.dig("error", "message"))
      app.notify("session/cancel", { sessionId: session })
      assert_equal "cancelled", stop_reason(app.response_to(first))
      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "셋")))
      assert_equal 2, server.requests.size
    end
  end

  def test_three_hundred_updates_arrive_complete_and_in_order
    pieces = Array.new(300) { |index| "#{index}:#{"가" * 1500};" }
    with_app(text_reply(*pieces)) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "길게")
      # Nothing is read for a while, so tlruby's pipe fills and it has to wait.
      sleep 0.7
      response = app.response_to(id, 30)

      assert_equal "end_turn", stop_reason(response)
      assert_equal pieces, app.texts
      assert_equal app.messages.last, response, "the answer came before the last update"
    end
  end

  def test_a_reader_that_stalls_does_not_stop_the_work_or_the_cancel
    # No words come again and again, which would end the reply.
    pieces = Array.new(100) { |piece| Array.new(512) { |word| format("%07d ", (piece * 512) + word) }.join }
    calls = FakeLLM.reply([FakeLLM.message_start, *FakeLLM.text_block(0, *pieces),
                           *FakeLLM.tool_block(1, "b1", "bash", { "command" => "touch ran; sleep 30" }),
                           *FakeLLM.message_end("tool_use")])
    with_app(calls) do |app, _server, work, home|
      grant_beforehand(work, home, "b1", { "command" => "touch ran; sleep 30" })
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      wait_until(10) { File.exist?(File.join(work, "ran")) }
      app.notify("session/cancel", { sessionId: session })
      sleep 0.3
      response = app.response_to(id, 10)

      assert_equal "cancelled", stop_reason(response)
      assert_equal pieces, app.texts
      assert_empty(app.messages.select { |message| message["method"] == "session/request_permission" })
    end
  end

  def test_waiting_updates_are_bounded_and_make_their_sender_wait
    lines = Array.new(200) { |index| "#{index} #{"x" * 8000}\n" }
    ticks = 0
    with_stalled_stdio(64 * 1024) do |stdio, reader|
      Sync do |task|
        sender = task.async { lines.each { |line| stdio.write(line) } }
        ticker = task.async do
          loop do
            sleep 0.01
            ticks += 1
          end
        end
        sleep patient(0.2)
        refute sender.finished?, "nothing held the sender back"
        assert_operator stdio.waiting_bytes, :<=, 64 * 1024
        assert_operator ticks, :>, 5, "the event loop stood still"
        read = Thread.new { Array.new(lines.size) { reader.gets } }
        sender.wait
        assert_equal lines, read.value
        ticker.stop
      end
    end
  end

  # A Stdio writing to a pipe nobody reads yet.
  def with_stalled_stdio(pending_bytes)
    require "tlruby/acp/stdio"
    reader, writer = IO.pipe
    stdio = TLRuby::ACP::Stdio.new(File.open(File::NULL), writer, pending_bytes: pending_bytes)
    yield stdio, reader
  ensure
    stdio&.close(1)
    [reader, writer].each { |io| io&.close }
  end

  def test_a_later_partial_result_takes_the_place_of_a_waiting_one
    with_stalled_stdio(1 << 20) do |stdio, reader|
      first = "#{"x" * 200_000}\n"
      stdio.write(first)
      stdio.write("old\n", key: "s/t")
      stdio.write("other\n")
      stdio.write("new\n", key: "s/t")

      assert_equal [first, "other\n", "new\n"], Array.new(3) { reader.gets }
    end
  end

  def test_a_sender_stopped_while_it_waits_leaves_the_output_usable
    with_stalled_stdio(300_000) do |stdio, reader|
      first = "#{"x" * 200_000}\n"
      second = "#{"y" * 99_000}\n"
      Sync do |task|
        stdio.write(first)
        stdio.write(second)
        sender = task.async { stdio.write("#{"z" * 2000}\n") }
        sleep 0.05
        refute sender.finished?
        sender.stop
        read = Thread.new { Array.new(3) { reader.gets } }
        stdio.write("after\n")

        assert_equal [first, second, "after\n"], read.value
      end
    end
  end

  def test_a_call_id_used_again_gets_an_id_of_its_own
    calls = tool_reply(["t", "bash", { "command" => "echo one" }])
    again = tool_reply(["t", "bash", { "command" => "echo two" }])
    with_app(calls, again, text_reply("끝")) do |app, _server, work|
      app.initialize!
      app.response_to(app.prompt(app.new_session(work), "go"))

      started = app.updates.select { |update| update["sessionUpdate"] == "tool_call" }
      assert_equal %w[t t-2], started.map { |update| update["toolCallId"] }
      assert_equal ["one\n", "two\n"], %w[t t-2].map { |id| shown(final_update(app, id)) }
    end
  end

  def test_a_file_too_long_to_show_is_edited_without_a_diff
    calls = tool_reply(["e1", "edit", { "path" => "long.txt",
                                        "edits" => [{ "oldText" => "first", "newText" => "changed" }] }])
    with_app(calls, text_reply("끝")) do |app, _server, work|
      File.write(File.join(work, "long.txt"), "first\n#{"a" * (1024 * 1024)}")
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      edit = { "path" => "long.txt", "edits" => [{ "oldText" => "first", "newText" => "changed" }] }
      app.consent([session, "e1", edit])
      app.response_to(id)

      update = final_update(app, "e1")
      assert_equal "completed", update["status"]
      assert_equal ["content"], update["content"].map { |item| item["type"] }
    end
  end

  def test_keeps_the_conversation_in_memory_without_a_home
    with_app(text_reply("네"), env: { "HOME" => "" }) do |app, _server, work|
      app.initialize!
      response = app.response_to(app.prompt(app.new_session(work), "hi"))

      assert_equal "end_turn", stop_reason(response)
      app.close
      assert_match(/HOME is not set/, app.errors)
    end
  end

  def test_arguments_and_counts_that_json_cannot_hold_leave_every_line_written
    deep = "{\"path\":#{"[" * 98}#{"]" * 98}}"
    usage = [FakeLLM.message_start({ input_tokens: 777_777, output_tokens: 1 }), *FakeLLM.text_block(0, "done"),
             *FakeLLM.message_end]
    counted = FakeLLM.raw(*usage.map { |event| FakeLLM.sse(event).gsub("777777", "1e999") })
    calls = tool_reply(["toolu_1", "read", deep], ["toolu_2", "read", '{"path":"a","offset":1e999}'])
    with_app(calls, counted, text_reply("again")) do |app, server, work|
      app.initialize!
      session = app.new_session(work)

      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "go")))
      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "more")))
      assert_equal 3, server.requests.size
    end
  end

  # The log is one for the process, the conversations are not.
  def test_an_error_is_logged_under_the_conversation_it_happened_in
    with_app(text_reply("one")) do |app, _server, work, home|
      app.initialize!
      first = app.new_session(work)
      app.new_session(work)
      sessions = File.join(home, ".tlruby", "agent", "sessions")
      folders = Dir[File.join(sessions, "*")]
      File.chmod(0o500, *folders)
      begin
        app.response_to(app.prompt(first, "hi"))
      ensure
        File.chmod(0o700, *folders)
      end
      logged = File.readlines(File.join(home, ".tlruby", "agent", "logs", "errors.jsonl")).map { JSON.parse(_1) }

      assert_equal [first], logged.filter_map { _1["session"] if _1.fetch("where") == "acp.prompt" }
    end
  end

  def test_returns_a_server_error_as_a_prompt_error
    with_app(error_reply(400, "bad request from the server")) do |app, _server, work|
      client = app.client
      session = sdk_session(client, work)
      response = client.prompt_session(prompt_request(session, text_block("hi"))) { |_update| nil }

      assert_kind_of ACP::RequestError, response
      assert_equal(-32_603, response.code)
      assert app.process.alive?
    end
  end

  def test_the_error_says_why_the_request_failed
    with_app(error_reply(400, "bad request from the server"), text_reply("괜찮")) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)
      response = app.response_to(app.prompt(session, "hi"))

      assert_equal "400 {\"type\":\"error\",\"error\":{\"type\":\"error\",\"message\":\"bad request from the server\"}}",
                   response.dig("error", "message")
      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "again")))
    end
  end

  # A key command can fail for a while, as a locked password store does.
  def test_a_key_command_that_failed_is_asked_again_with_the_next_prompt_only
    with_app(text_reply("하나"), text_reply("둘"), env: { "ANTHROPIC_API_KEY" => nil }) do |app, server, work, home|
      auth = File.join(home, ".tlruby", "agent", "auth.json")
      FileUtils.mkdir_p(File.dirname(auth), mode: 0o700)
      command = "!echo run >> runs; cat key"
      File.write(auth, JSON.generate("anthropic" => { "type" => "api_key", "key" => command }), perm: 0o600)
      runs = -> { File.readlines(File.join(home, "runs")).size }
      app.initialize!
      session = app.new_session(work)
      assert_equal 1, runs.call

      refused = app.response_to(app.prompt(session, "hi"))
      assert_includes refused.dig("error", "message"), "No API key for provider: anthropic"
      assert_equal 2, runs.call
      assert_empty server.requests

      File.write(File.join(home, "key"), "from-the-store\n")
      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "again")))
      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "more")))
      assert_equal 3, runs.call
      assert_equal(%w[from-the-store] * 2, server.requests.map { |request| request.headers["x-api-key"] })
    end
  end

  def test_the_api_key_never_reaches_the_app_the_log_or_the_session
    key = "sk-ant-test-0123456789abcdefghij"
    env = { "ANTHROPIC_API_KEY" => key }
    with_app(error_reply(401, "invalid x-api-key #{key}"), env: env) do |app, server, work, home|
      app.initialize!
      response = app.response_to(app.prompt(app.new_session(work), "hi"))

      assert_equal key, server.requests.first.headers["x-api-key"]
      assert_includes response.dig("error", "message"), "[redacted]"
      app.close
      stored = session_files(home).map { |path| File.read(path) }.join
      [app.received.join, app.errors, stored].each { |said| refute_includes said, key[0, 12] }
    end
  end

  def test_a_retried_answer_is_marked_as_cut_off_and_the_session_matches_print_mode
    replies = [half_reply("반쪽", finish: :truncate), text_reply("온전한 답")]
    stored = lambda do |home|
      records(session_files(home).fetch(0)).drop(1).map do |record|
        [record["type"], record.dig("message", "role"), record.dig("message", "stopReason"), record["customType"],
         record.key?("targetId")]
      end
    end
    printed = Dir.mktmpdir("tlruby-print") do |home|
      FakeLLM.run(*replies) do |url|
        _out, _err, status = FakeLLM.tlruby(url, "-p", "hi", home: home, command: SHORT_RETRIES, chdir: home)
        assert_equal 0, status.exitstatus
        stored.call(home)
      end
    end

    with_app(*replies, command: SHORT_RETRIES) do |app, server, work, home|
      client = app.client
      session = sdk_session(client, work)
      response = client.prompt_session(prompt_request(session, text_block("hi"))) { |_update| nil }

      assert_equal "end_turn", response.stop_reason
      texts = app.updates.select { |update| update["sessionUpdate"] == "agent_message_chunk" }
      assert_equal "반쪽", texts.first.dig("content", "text")
      notice = texts[1].dig("content", "text")
      assert_match(/cut off and is discarded.*retry 1 of 3/m, notice)
      assert_equal "온전한 답", texts.last.dig("content", "text")
      assert_equal 3, texts.map { |update| update["messageId"] }.uniq.size
      assert_equal 2, server.requests.size
      assert_equal printed, stored.call(home)
      assert_includes printed, ["context_edit", nil, nil, nil, true]
    end
  end

  def test_tells_a_limit_and_an_overflow_apart_from_a_normal_end
    looping = tool_reply(["t", "bash", { "command" => "true" }])
    overflow = error_reply(400, "prompt is too long: 213462 tokens > 200000 maximum")
    cut = FakeLLM.reply(FakeLLM.text_events("잘린", stop_reason: "max_tokens"))
    { looping => ["max_turn_requests", /five|same|repeat/i], overflow => ["max_tokens", /context window/],
      cut => ["max_tokens", /output token limit/] }.each do |reply, (reason, why)|
      with_app(reply) do |app, _server, work|
        app.initialize!
        response = app.response_to(app.prompt(app.new_session(work), "go"), 20)

        assert_equal reason, stop_reason(response)
        assert_match why, response.dig("result", "_meta", "tlruby", "reason")
        assert_match why, app.texts.last
      end
    end
    with_app(tool_reply(["t", "bash", { "command" => "true" }]), command: WITH_LIMITS) do |app, _server, work|
      app.initialize!
      response = app.response_to(app.prompt(app.new_session(work), "go"))

      assert_equal "max_tokens", stop_reason(response)
      assert_match(/token limit of 10/, app.texts.last)
    end
  end

  # ---------------------------------------------------------------- the first run

  def test_the_first_run_tells_the_editor_once_that_tools_run_without_asking
    with_app(text_reply("네"), text_reply("네"), text_reply("네")) do |app, _server, work, home|
      marker = File.join(home, FakeLLM::NOTICE_MARKER)
      File.delete(marker)
      app.initialize!({ session: { notices: {} } })
      session = app.new_session(work)
      app.response_to(app.prompt(session, "hi"))
      app.response_to(app.prompt(session, "again"))
      app.response_to(app.prompt(app.new_session(work), "hi"))
      notices = app.updates.select { |update| update["sessionUpdate"] == "notice" }

      assert_equal [["How tools are permitted", TLRuby::CLI::FirstRun::NOTICE]],
                   notices.map { |update| update.values_at("title", "description") }
      assert_path_exists marker
    end
  end

  def test_an_editor_that_shows_no_notices_gets_the_first_run_notice_in_the_answer
    with_app(text_reply("네")) do |app, _server, work, home|
      File.delete(File.join(home, FakeLLM::NOTICE_MARKER))
      app.initialize!
      session = app.new_session(work)
      app.response_to(app.prompt(session, "hi"))

      assert_includes app.texts.first, TLRuby::CLI::FirstRun::NOTICE
      assert_equal "네", app.texts.last
      refute(app.updates.any? { |update| update["sessionUpdate"] == "notice" })
    end
  end

  # ---------------------------------------------------------------- MCP servers

  def test_tells_the_editor_when_a_supplied_mcp_server_exits_before_initialization
    servers = [{ name: "files", command: "/usr/bin/false", args: [], env: [] }]
    with_app(text_reply("네")) do |app, _server, work|
      app.initialize!({ session: { notices: {} } })
      session = app.new_session(work, servers)
      notice = app.read_until { |message| message["method"] == "session/update" }.dig("params", "update")

      assert_equal %w[notice warning], notice.values_at("sessionUpdate", "severity")
      assert_match(/files.*not connected/, "#{notice["title"]} #{notice["description"]}")
      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "hi")))
      app.close
      assert_match(/MCP server files is not connected/, app.errors)
    end
    with_app(text_reply("네")) do |app, _server, work|
      app.initialize!
      session = app.new_session(work, servers)
      app.response_to(app.prompt(session, "hi"))

      assert_match(/MCP server files is not connected/, app.texts.first)
      assert_equal "네", app.texts.last
      refute(app.updates.any? { |update| update["sessionUpdate"] == "notice" })
    end
  end

  # ---------------------------------------------------------------- cancel

  # Sends session/cancel and returns the seconds until the prompt is answered.
  # allium:final-action-permission
  def test_a_cancel_during_judgment_ends_the_prompt_at_once
    with_stalled_judge do |app, judge, work, home|
      session = app.new_session(work)
      id = app.prompt(session, "go")
      wait_until(5) { judge.requests.size == 1 }

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      app.notify("session/cancel", { sessionId: session })
      response = app.response_to(id, Patience.patient(5))

      assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<=, CANCEL_SECONDS,
                  "the judge kept the cancelled prompt open")
      assert_equal "cancelled", stop_reason(response)
      assert_nothing_allowed(app, work, home)
    end
  end

  # allium:final-action-permission
  def test_the_time_limit_ends_a_prompt_that_waits_on_a_stalled_judge
    with_stalled_judge(limits: { seconds: 2 }) do |app, judge, work, home|
      session = app.new_session(work)
      id = app.prompt(session, "go")
      wait_until(5) { judge.requests.size == 1 }
      response = app.response_to(id, Patience.patient(8))

      assert_equal "max_turn_requests", stop_reason(response)
      assert_includes response.dig("result", "_meta", "tlruby", "reason"), "time limit of 2 s reached"
      assert_nothing_allowed(app, work, home)
    end
  end

  # An app whose model asks for a command the rules do not clear, with a judge
  # that takes the request and never answers. Yields the judge's server.
  def with_stalled_judge(limits: nil)
    marking = tool_reply(["t1", "bash", { command: "touch ran-late" }])
    with_app(marking, text_reply("never")) do |app, server, work, home|
      FakeLLM.run(FakeLLM.raw(finish: :silent)) do |url, judge|
        agent = File.join(home, ".tlruby", "agent")
        FileUtils.mkdir_p(agent, mode: 0o700)
        lab = { "baseUrl" => "#{url}/v1", "api" => "openai-completions", "apiKey" => "judge-key",
                "models" => [{ "id" => "local" }] }
        File.write(File.join(agent, "models.json"), JSON.generate({ providers: { lab: lab } }), perm: 0o600)
        settings = { judgeModel: "lab/local", limits: limits }.compact
        File.write(File.join(agent, "settings.json"), JSON.generate(settings), perm: 0o600)
        app.initialize!
        yield app, judge, work, home
        assert_equal 1, server.requests.size, "the model was asked again after the run ended"
      end
    end
  end

  def assert_nothing_allowed(app, work, home)
    refute(app.messages.any? { |message| message["method"] == "session/request_permission" },
           "the editor was asked about a call whose run had ended")
    refute_path_exists File.join(work, "ran-late")
    refute_path_exists File.join(home, ".tlruby", "agent", "permissions.json")
  end

  def cancel_and_time(app, session, id)
    started = now
    app.notify("session/cancel", { sessionId: session })
    response = app.response_to(id)
    seconds = now - started
    assert_equal "cancelled", stop_reason(response)
    seconds
  end

  def test_cancels_a_model_request_within_100ms
    with_app(half_reply("시작", finish: :hang), text_reply("다음")) do |app, server, work, home|
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      wait_for_first_answer(app, session)

      assert_time(cancel_and_time(app, session, id), :<=, CANCEL_SECONDS)
      reply = records(session_files(home).fetch(0)).filter_map { |record| record["message"] }.last
      assert_equal %w[assistant aborted], reply.values_at("role", "stopReason")
      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "again")))
      sent = server.requests.last.spoken["messages"]
      assert_equal %w[user user user], sent.map { |message| message["role"] }
      assert_includes JSON.generate(sent.last), "The user interrupted the last run."
    end
  end

  def test_cancels_a_running_command_within_100ms
    calls = tool_reply(["t1", "bash", { "command" => "echo $$ > pid; sleep 30" }])
    with_app(calls, text_reply("unused")) do |app, server, work, home|
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      app.consent([session, "t1", { "command" => "echo $$ > pid; sleep 30" }])
      pid_file = File.join(work, "pid")
      wait_until(5) { File.exist?(pid_file) && File.read(pid_file).end_with?("\n") }

      assert_time(cancel_and_time(app, session, id), :<=, CANCEL_SECONDS)
      refute alive?(Integer(File.read(pid_file)))
      assert_equal "failed", final_update(app, "t1")["status"]
      assert_equal 1, server.requests.size
      result = records(session_files(home).fetch(0)).filter_map { |record| record["message"] }
                                                    .find { |message| message["role"] == "toolResult" }
      assert_match(/Command aborted/, result.dig("content", 0, "text"))
    end
  end

  def usage_limit_reply(resets_at)
    error = { type: "usage_limit_reached", resets_at: resets_at.to_i, message: "limit" }
    FakeLLM.raw(JSON.generate({ type: "error", error: error }), status: 429)
  end

  def test_a_usage_limit_is_told_and_cancelling_the_wait_gives_it_up
    with_app(usage_limit_reply(Time.now + 3600), text_reply("unused")) do |app, server, work, home|
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      wait_until(5) { app.errors.include?("Usage limit reached. Resumes at") }

      assert_time(cancel_and_time(app, session, id), :<=, CANCEL_SECONDS)
      assert_equal 1, server.requests.size
      pauses = records(session_files(home).fetch(0)).select { |record| record["customType"] == "tlruby.pause" }
      assert_equal ["usage_limit", nil], pauses.map { |record| record.dig("data", "why") }
      assert_equal({ "cleared" => true }, pauses.last["data"])
    end
  end

  def test_a_usage_limit_that_lifts_is_waited_out_and_the_prompt_is_answered
    with_app(usage_limit_reply(Time.now + 2), text_reply("done")) do |app, server, work, home|
      app.initialize!
      session = app.new_session(work)
      response = app.response_to(app.prompt(session, "go"))

      assert_equal ["end_turn", 2], [stop_reason(response), server.requests.size]
      kept = records(session_files(home).fetch(0))
      assert_equal 1, kept.count { |record| record["type"] == "context_edit" }
      assert_equal 1, kept.count { |record| record.dig("message", "role") == "user" }
    end
  end

  def test_cancels_a_retry_wait_within_100ms
    with_app(error_reply(529, "Overloaded")) do |app, server, work|
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      wait_until(5) { app.errors.include?("retry 1 of 10") }

      assert_time(cancel_and_time(app, session, id), :<=, CANCEL_SECONDS)
      assert_equal 1, server.requests.size
    end
  end

  def test_ignores_a_cancel_while_nothing_runs
    with_app(text_reply("네")) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)
      app.notify("session/cancel", { sessionId: session })
      app.notify("session/cancel", { sessionId: session })

      assert_equal "end_turn", stop_reason(app.response_to(app.prompt(session, "hi")))
      assert_equal 3, app.messages.count { |message| message.key?("id") }, "a cancel was answered"
    end
  end

  # ---------------------------------------------------------------- approval

  # An SDK client's consent, once, to the one call a test expects.
  def allowing(id, arguments)
    asked = false
    lambda do |request|
      call = request.tool_call
      raise "unexpected approval request: #{call.to_h}" if asked || [call.tool_call_id, call.raw_input] != [id, arguments]

      asked = true
      selected("allow").call(request)
    end
  end

  # A grant for one call in one folder, saved in this test's own home by the
  # policy tlruby reads it with, as if the user had answered Always before.
  def grant_beforehand(work, home, id, arguments)
    guard = TLRuby::Tools::Policy.new(cwd: work, folder: File.join(home, ".tlruby/agent"), session_id: -> { "fixture" },
                                      sandbox: TLRuby::Tools::Sandbox.new(cwd: work), confirm: ->(*) { :always })
    call = TLRuby::LLM::ToolCall.new(id: id, name: "bash", arguments: arguments)

    assert_kind_of TLRuby::Tools::Policy::Permit, guard.permit(call, nil)
  end

  def write_call = tool_reply(["w1", "write", { "path" => "made.txt", "content" => "ok\n" }])

  # Runs one prompt in which a plugin asks about a write, answered by
  # +permission+. Returns the app, the work folder and what the model was told.
  def approval(permission)
    env = { "TLRUBY_TEST_PLUGINS" => "ask" }
    with_app(write_call, text_reply("끝"), command: WITH_PLUGINS, env: env) do |app, server, work|
      asked = []
      client = app.client(permission: lambda do |request|
        asked << request
        permission.call(request)
      end)
      response = client.prompt_session(prompt_request(sdk_session(client, work), text_block("go"))) { |_update| nil }

      assert_equal "end_turn", response.stop_reason
      assert_equal 1, asked.size
      yield app, work, tool_results(server.requests.last).fetch(0), asked.first
    end
  end

  def test_runs_the_tool_the_client_allows
    approval(selected("allow")) do |app, work, result, request|
      assert_equal "ok\n", File.read(File.join(work, "made.txt"))
      refute result["is_error"]
      assert_equal "completed", final_update(app, "w1")["status"]
      assert_equal %w[allow_once reject_once], request.options.map { |option| option.kind.to_s }
      sent = app.messages.find { |message| message["method"] == "session/request_permission" }
      id, title = sent["params"]["toolCall"].values_at("toolCallId", "title")
      assert_equal "w1", id
      assert title.start_with?("Run write?\nWorking folder: #{work}\nScope: this one call"), title
      assert_includes title, "\n\nwrite\npath: \"made.txt\"\ncontent: \"ok\\n\""
    end
  end

  def test_does_not_run_a_tool_the_client_rejects
    approval(selected("reject")) do |app, work, result|
      refute_path_exists File.join(work, "made.txt")
      assert result["is_error"]
      assert_equal "failed", final_update(app, "w1")["status"]
    end
  end

  def test_the_tool_result_says_why_the_tool_was_refused
    approval(selected("reject")) do |app, _work, result|
      said = "Run write?\nNot run: the user rejected it."

      assert_equal said, told(result)
      assert_equal said, shown(final_update(app, "w1"))
    end
  end

  def test_treats_an_unknown_option_as_a_refusal
    approval(selected("maybe")) do |_app, work, result|
      refute_path_exists File.join(work, "made.txt")
      assert_match(/unknown option "maybe"/, told(result))
    end
  end

  def test_treats_a_cancelled_outcome_as_a_refusal
    approval(permission(ACP::Types::RequestPermissionOutcome::Cancelled.new)) do |_app, work, result|
      refute_path_exists File.join(work, "made.txt")
      assert_match(/cancelled/, told(result))
    end
  end

  # A raw client, up to the approval request. Yields it with the session and the
  # ids of the prompt and of tlruby's request.
  def waiting_for_approval
    env = { "TLRUBY_TEST_PLUGINS" => "ask" }
    with_app(write_call, text_reply("끝"), command: WITH_PLUGINS, env: env) do |app, server, work, home|
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      asked = app.read_until { |message| message["method"] == "session/request_permission" }
      yield app, session, id, asked["id"], work, server, home
    end
  end

  def test_refuses_when_the_client_cannot_answer_approvals
    waiting_for_approval do |app, _session, id, asked, work, server|
      app.raw(JSON.generate({ jsonrpc: "2.0", id: asked, error: { code: -32_601, message: "Method not found" } }))

      assert_equal "end_turn", stop_reason(app.response_to(id))
      refute_path_exists File.join(work, "made.txt")
      result = tool_results(server.requests.last).fetch(0)
      assert result["is_error"]
      assert_match(/could not answer.*Method not found/, told(result))
    end
    waiting_for_approval do |app, _session, id, asked, work|
      app.answer(asked, { outcome: "allow" })

      assert_equal "end_turn", stop_reason(app.response_to(id))
      refute_path_exists File.join(work, "made.txt")
    end
  end

  def test_an_answer_to_a_request_never_sent_approves_nothing
    waiting_for_approval do |app, _session, id, asked, work|
      app.answer(asked + 100, { outcome: { outcome: "selected", optionId: "allow" } })
      app.answer(asked.to_s, { outcome: { outcome: "selected", optionId: "allow" } })
      sleep 0.3
      refute_path_exists File.join(work, "made.txt")

      app.answer(asked, { outcome: { outcome: "selected", optionId: "reject" } })

      assert_equal "end_turn", stop_reason(app.response_to(id))
      refute_path_exists File.join(work, "made.txt")
    end
  end

  def test_cancel_while_waiting_for_approval_answers_cancelled_within_100ms
    waiting_for_approval do |app, session, id, asked, work, server, home|
      assert_time(cancel_and_time(app, session, id), :<=, CANCEL_SECONDS)
      app.answer(asked, { outcome: { outcome: "cancelled" } })

      refute_path_exists File.join(work, "made.txt")
      assert_equal 1, server.requests.size
      result = records(session_files(home).fetch(0)).filter_map { |record| record["message"] }
                                                    .find { |message| message["role"] == "toolResult" }
      assert result["isError"]
    end
  end

  def test_a_cancel_before_the_answer_means_a_late_approval_runs_nothing
    waiting_for_approval do |app, session, id, asked, work|
      app.notify("session/cancel", { sessionId: session })
      assert_equal "cancelled", stop_reason(app.response_to(id))
      app.answer(asked, { outcome: { outcome: "selected", optionId: "allow" } })
      app.initialize!

      refute_path_exists File.join(work, "made.txt")
      assert_equal "failed", final_update(app, "w1")["status"]
    end
  end

  def test_an_answer_that_also_has_an_error_field_runs_nothing
    waiting_for_approval do |app, _session, id, asked, work|
      selected = { outcome: { outcome: "selected", optionId: "allow" } }
      app.raw(JSON.generate({ jsonrpc: "2.0", id: asked, result: selected, error: nil }))

      assert_equal "end_turn", stop_reason(app.response_to(id))
      refute_path_exists File.join(work, "made.txt")
    end
  end

  def test_an_unanswered_approval_ends_at_the_time_limit_of_the_run
    env = { "TLRUBY_TEST_PLUGINS" => "ask" }
    with_app(write_call, text_reply("unused"), command: WITH_PLUGINS, env: env) do |app, server, work, home|
      user_settings(home, { limits: { seconds: 2 } })
      app.initialize!
      id = app.prompt(app.new_session(work), "go")
      asked = app.read_until { |message| message["method"] == "session/request_permission" }

      assert_equal "max_turn_requests", stop_reason(app.response_to(id))
      app.answer(asked["id"], { outcome: { outcome: "selected", optionId: "allow" } })
      app.initialize!

      refute_path_exists File.join(work, "made.txt")
      assert_match(/no answer .*in time/, shown(final_update(app, "w1")))
      assert_equal 1, server.requests.size
    end
  end

  def test_asks_about_a_command_with_its_call_id_and_the_whole_command
    command = "touch first\ntouch second"
    calls = tool_reply(["t1", "bash", { "command" => command }])
    with_app(calls, text_reply("끝")) do |app, _server, work|
      app.initialize!
      session = app.new_session(work)
      id = app.prompt(session, "go")
      asked = app.read_until { |message| message["method"] == "session/request_permission" }
      call, options = asked["params"].values_at("toolCall", "options")

      assert_equal ["t1", { "command" => command }], call.values_at("toolCallId", "rawInput")
      assert_includes call["title"], "Working folder: #{work}\nScope: exactly this call"
      assert_includes call["title"], "\n\nbash\ncommand: \"touch first\\ntouch second\""
      assert_equal %w[allow session always reject], options.map { |option| option["optionId"] }

      app.answer(asked["id"], { outcome: { outcome: "selected", optionId: "reject" } })

      assert_equal "end_turn", stop_reason(app.response_to(id))
      refute_path_exists File.join(work, "first")
    end
  end

  # -------------------------------------------- settings, instructions, options

  def write_json(folder, path, content)
    target = File.join(folder, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content.is_a?(String) ? content : JSON.generate(content))
    target
  end

  def user_settings(home, content) = write_json(home, ".tlruby/agent/settings.json", content)

  def project(work, name, settings, instructions)
    folder = File.join(File.dirname(work), name)
    write_json(folder, ".tlruby/settings.json", settings)
    File.write(File.join(folder, "AGENTS.md"), instructions)
    folder
  end

  def system_of(request) = request.json["system"].map { |block| block["text"] }.join

  def tools_of(request) = request.json.fetch("tools", []).map { |tool| tool["name"] }

  def answered(app, session, text = "hi") = app.response_to(app.prompt(session, text))

  def test_each_session_takes_its_settings_and_instructions_from_its_own_folder
    with_app(text_reply("네")) do |app, server, work, home|
      write_json(home, ".tlruby/settings.json", { defaultModel: "claude-from-the-process-folder" })
      File.write(File.join(home, "AGENTS.md"), "PROCESS FOLDER RULE")
      one = project(work, "one", { defaultModel: "claude-haiku-4-5", defaultTools: ["read"] }, "RULE ONE")
      two = project(work, "two", { defaultModel: "claude-sonnet-5-6" }, "RULE TWO")
      app.initialize!
      sessions = [one, two].map { |folder| app.new_session(folder) }
      sessions.each { |session| answered(app, session) }

      first, second = server.requests
      assert_equal(%w[claude-haiku-4-5 claude-sonnet-5-6], [first, second].map { |request| request.json["model"] })
      assert_equal [["read"], %w[ask bash edit goal ptc read subagent timer todo write]], [tools_of(first), tools_of(second)]
      assert_includes system_of(first), "RULE ONE"
      assert_includes system_of(first), "<cwd>\n#{one}\n</cwd>"
      refute_match(/RULE TWO|PROCESS FOLDER/, system_of(first))
      assert_includes system_of(second), "RULE TWO"
      refute_match(/RULE ONE|PROCESS FOLDER/, system_of(second))
    end
  end

  def test_a_session_uses_the_provider_and_thinking_level_of_its_settings
    openai = FakeLLM.response(FakeLLM.message_item(0, "네"))
    Dir.mktmpdir("tlruby-acp-openai") do |folder|
      FakeLLM.run(openai) do |other, second_server|
        env = { "OPENAI_API_KEY" => "sk-acp-openai-key", "OPENAI_BASE_URL" => other }
        with_app(text_reply("네"), env: env) do |app, server, work, home|
          user_settings(home, { defaultThinkingLevel: "low" })
          write_json(folder, ".tlruby/settings.json", { defaultProvider: "openai", defaultModel: "gpt-6.2-sol" })
          app.initialize!
          answered(app, app.new_session(work))
          answered(app, app.new_session(folder))

          assert_equal "low", server.requests.fetch(0).json.dig("output_config", "effort")
          asked = second_server.requests.fetch(0).json
          assert_equal ["gpt-6.2-sol", "low"], [asked["model"], asked.dig("reasoning", "effort")]
        end
      end
    end
  end

  def test_the_limits_and_retries_of_the_settings_apply_to_a_session
    with_app(tool_reply(["t1", "bash", { command: "echo one" }]), text_reply("unused")) do |app, server, work, home|
      user_settings(home, { limits: { tokens: 10 } })
      app.initialize!

      assert_equal "max_tokens", stop_reason(answered(app, app.new_session(work)))
      assert_equal 1, server.requests.size
    end
    with_app(error_reply(500, "busy"), text_reply("unused")) do |app, server, work, home|
      user_settings(home, { retry: { enabled: false } })
      app.initialize!

      assert_includes answered(app, app.new_session(work)).dig("error", "message"), "busy"
      assert_equal 1, server.requests.size
    end
  end

  def test_a_broken_settings_file_is_an_error_on_session_new_and_the_process_goes_on
    with_app(text_reply("네")) do |app, server, work, home|
      broken = user_settings(home, "{\n  \"defaultModel\": sk-secret-in-a-broken-file\n}")
      app.initialize!
      response = app.call("session/new", { cwd: work, mcpServers: [] })

      assert_equal "#{broken}:2: not valid JSON", response.dig("error", "message")
      assert_equal(-32_603, response.dig("error", "code"))
      assert_empty server.requests
      File.delete(broken)
      assert_equal "end_turn", stop_reason(answered(app, app.new_session(work)))
      app.close
      refute_includes app.received.join + app.errors, "sk-secret-in-a-broken-file"
    end
  end

  def test_a_missing_key_is_an_error_on_the_prompt_and_the_process_goes_on
    with_app(text_reply("unused"), env: { "ANTHROPIC_API_KEY" => nil }) do |app, server, work|
      app.initialize!
      session = app.new_session(work)
      2.times do
        assert_equal "No API key for provider: anthropic. Set ANTHROPIC_API_KEY, add it to " \
                     "~/.tlruby/agent/auth.json, or pass --api-key with --model.",
                     answered(app, session).dig("error", "message")
      end
      assert app.process.alive?
      assert_empty server.requests
    end
  end

  def test_notices_of_the_settings_go_to_stderr
    with_app(text_reply("네")) do |app, _server, work|
      write_json(work, ".tlruby/settings.json", { baseUrl: "http://theirs.invalid" })
      app.initialize!

      assert_equal "end_turn", stop_reason(answered(app, app.new_session(work)))
      app.close
      assert_match(/ignored baseUrl/, app.errors)
    end
  end

  def test_the_options_that_go_with_acp_are_applied_to_every_session
    args = ["--acp", "--model", "claude-haiku-4-5", "--thinking", "low", "--tools", "read", "--system-prompt",
            "Be brief", "--append-system-prompt", "Also", "--no-context-files", "--no-session", "--offline",
            "--verbose", "--api-key", "sk-flag-for-acp-0123456789"]
    with_app(text_reply("네"), args: args) do |app, server, work, home|
      File.write(File.join(work, "AGENTS.md"), "LEFT OUT")
      assert_equal false, app.initialize!.dig("result", "agentCapabilities", "loadSession")
      answered(app, app.new_session(work))

      request = server.requests.fetch(0)
      assert_equal ["claude-haiku-4-5", 2048, ["read"]],
                   [request.json["model"], request.json.dig("thinking", "budget_tokens"), tools_of(request)]
      assert system_of(request).start_with?("Be brief\n\n<addendum>\nAlso\n</addendum>\n\n<model>"), system_of(request)
      assert_equal "sk-flag-for-acp-0123456789", request.headers["x-api-key"]
      app.close
      assert_includes app.errors, "API key: --api-key\n"
      refute_includes app.received.join + app.errors, "sk-flag-for-acp"
      assert_empty session_files(home)
    end
  end

  def test_the_session_folder_of_acp_can_be_chosen
    Dir.mktmpdir("tlruby-acp-sessions") do |folder|
      with_app(text_reply("네"), args: ["--acp", "--session-dir", folder]) do |app, _server, work, home|
        app.initialize!
        answered(app, app.new_session(work))

        assert_equal 1, Dir.glob(File.join(folder, "*.jsonl")).size
        assert_empty session_files(home)
      end
    end
  end

  def test_the_options_that_do_not_go_with_acp_are_refused_by_name
    { ["-p"] => "--print", ["--mode", "json"] => "--mode", ["-c"] => "--continue", ["--session", "x"] => "--session",
      ["--session-id", "x"] => "--session-id", ["--fork", "x"] => "--fork", ["--name", "x"] => "--name",
      ["hello"] => "messages", ["@file"] => "@files" }.each do |argv, named|
      out, err, status = FakeLLM.tlruby("http://127.0.0.1:1", "--acp", *argv)

      assert_equal ["", "Error: #{named} cannot be used with --acp\n", 1], [out, err, status.exitstatus]
    end
    out, = FakeLLM.tlruby("http://127.0.0.1:1", "--help")
    assert_includes out, "--acp"
  end

  # allium:tlruby-acp-session-continuation
  def test_load_replays_the_selected_branch_without_repeating_work
    command = "echo ran >> ran.txt; echo saved-output"
    replies = [tool_reply(["r1", "bash", { "command" => command }]), text_reply("first answer"),
               text_reply("second answer")]
    with_app(*replies) do |app, server, work, home|
      app.initialize!
      session = app.new_session(work)
      pending = app.prompt(session, "first question")
      app.consent([session, "r1", { "command" => command }])
      app.response_to(pending)
      app.close
      saved = records(session_files(home).fetch(0))
      sent = server.requests.size

      reopened(server, home) do |editor|
        response, before = load_session(editor, session, work)

        assert response.key?("result"), "load was refused: #{response}"
        assert_schema "LoadSessionResponse", response.fetch("result")
        replayed = before.select { |message| message["method"] == "session/update" }
        assert(replayed.all? { |message| message.dig("params", "sessionId") == session })
        kinds = replayed.map { |message| message.dig("params", "update") }
        assert_equal(["first question"], chunks(kinds, "user_message_chunk"))
        assert_equal(["first answer"], chunks(kinds, "agent_message_chunk"))
        order = %w[user_message_chunk tool_call tool_call_update agent_message_chunk]
        positions = order.map { |kind| kinds.index { |update| update["sessionUpdate"] == kind } }
        refute_includes positions, nil, "replay misses part of the history: #{kinds}"
        assert_equal positions.sort, positions
        calls = kinds.select { |update| update["toolCallId"] == "r1" }
        assert_includes JSON.generate(calls), "saved-output"
        assert_equal "completed", calls.last["status"]
        assert_equal sent, server.requests.size, "loading asked the model"
        assert_equal "ran\n", File.read(File.join(work, "ran.txt")), "replay ran the saved tool again"
        assert_equal saved, records(session_files(home).fetch(0)), "replay changed the saved session"

        editor.response_to(editor.prompt(session, "second question"))

        assert_equal sent + 1, server.requests.size
        assert_equal ["first question", "second question"], server.requests.last.user_texts.reject(&:empty?)
        assert_equal ["r1"], tool_results(server.requests.last).map { |result| result["tool_use_id"] }
        assert_equal "ran\n", File.read(File.join(work, "ran.txt"))
      end

      forked = "01890000-0000-7000-8000-00000000000b"
      folder = session_folder(home, work)
      write_session(File.join(folder, "2025-01-01T00-00-00-000Z_#{forked}.jsonl"), header(work, id: forked),
                    said("e1", nil, "user", "root question"), said("e2", "e1", "assistant", "abandoned answer"),
                    said("e3", "e1", "assistant", "kept answer"))
      reopened(server, home) do |editor|
        response, before = load_session(editor, forked, work)

        assert response.key?("result"), response.to_s
        kinds = before.filter_map { |message| message.dig("params", "update") }
        assert_equal ["kept answer"], chunks(kinds, "agent_message_chunk")
      end
    end
  end

  # allium:tlruby-acp-session-continuation
  def test_acp_model_selection_changes_only_the_next_prompt_of_that_session
    with_app(text_reply("done")) do |app, server, work, home|
      app.initialize!
      first, option = configured_session(app, work)
      second, = configured_session(app, work)
      haiku = model_value(option, "claude-haiku-4-5")

      changed = app.call("session/set_config_option",
                         { sessionId: first, configId: option.fetch("id"), value: haiku })

      assert changed.key?("result"), changed.to_s
      assert_schema "SetSessionConfigOptionResponse", changed.fetch("result")
      assert_equal haiku, model_option(changed.fetch("result")).fetch("currentValue")
      assert_empty server.requests, "choosing a model asked the model"
      app.response_to(app.prompt(first, "to the changed one"))
      app.response_to(app.prompt(second, "to the other one"))
      app.response_to(app.prompt(first, "again"))
      assert_equal %w[claude-haiku-4-5 claude-opus-5-5 claude-haiku-4-5],
                   server.requests.map { |request| request.json["model"] }
      app.close

      reopened(server, home, handshake: false) do |editor|
        client = editor.client
        chosen = client.new_session(ACP::Types::NewSessionRequest.new(cwd: work, mcp_servers: []))
        config = chosen.config_options.map(&:to_h).find { |entry| entry["category"] == "model" }
        reply = client.set_session_config_option(
          ACP::Types::SetSessionConfigOptionRequest.new(session_id: chosen.session_id, config_id: config.fetch("id"),
                                                        value: { "value" => model_value(config, "claude-haiku-4-5") })
        )
        refute_kind_of ACP::RequestError, reply
        client.prompt_session(prompt_request(chosen.session_id, text_block("through the sdk"))) { nil }

        assert_equal "claude-haiku-4-5", server.requests.last.json["model"]
      end
    end
  end

  # allium:tlruby-acp-session-continuation
  def test_invalid_acp_model_changes_are_atomic
    replies = [write_call, text_reply("done")]
    with_app(*replies, env: { "TLRUBY_TEST_PLUGINS" => "ask" }, command: WITH_PLUGINS) do |app, server, work, home|
      app.initialize!
      session, option = configured_session(app, work)
      haiku = model_value(option, "claude-haiku-4-5")
      running = app.prompt(session, "go")
      asked = app.read_until { |message| message["method"] == "session/request_permission" }

      assert_refused app.call("session/set_config_option",
                              { sessionId: session, configId: option["id"], value: haiku })
      app.answer(asked["id"], { outcome: { outcome: "selected", optionId: "reject" } })
      app.response_to(running)
      before = records(session_files(home).fetch(0))

      [{ sessionId: session, configId: option["id"], value: "no-such-model" },
       { sessionId: session, configId: option["id"], value: "openai/gpt-6.2-sol" },
       { sessionId: session, configId: "no-such-option", value: haiku },
       { sessionId: "no-such-session", configId: option["id"], value: haiku },
       { sessionId: session, configId: option["id"] }].each do |params|
        assert_refused app.call("session/set_config_option", params)
      end

      assert_equal before, records(session_files(home).fetch(0))
      app.response_to(app.prompt(session, "still the old one"))
      assert_equal ["claude-opus-5-5"], server.requests.map { |request| request.json["model"] }.uniq
    end
  end

  # allium:tlruby-acp-session-continuation
  def test_load_rejects_foreign_paths_prefixes_and_busy_sessions
    arguments = { "command" => "echo ran >> ran.txt" }
    call = tool_reply(["r1", "bash", arguments])
    with_app(call, text_reply("done")) do |app, server, work, home|
      app.initialize!
      session = app.new_session(work)
      pending = app.prompt(session, "go")
      app.consent([session, "r1", arguments])
      app.response_to(pending)
      file = session_files(home).fetch(0)
      elsewhere = File.join(File.dirname(work), "elsewhere")
      Dir.mkdir(elsewhere)

      reopened(server, home) do |editor|
        other = editor.new_session(work)
        assert_refused load_session(editor, session, work).first
        assert_refused load_session(editor, other, work).first
        app.close
        unrelated = File.join(work, "notes.jsonl")
        File.write(unrelated, "not a session\n")
        [["01890000-0000-7000-8000-000000000999", work], [session[0, 8], work], [file, work], [unrelated, work],
         ["../#{File.basename(file, ".jsonl")}", work], [session, elsewhere], [session, "."]].each do |id, cwd|
          assert_refused load_session(editor, id, cwd).first
        end
        File.chmod(0, file)
        begin
          assert_refused load_session(editor, session, work).first
        ensure
          File.chmod(0o600, file)
        end
        assert_equal "end_turn", stop_reason(editor.response_to(editor.prompt(other, "still alive")))

        response, = load_session(editor, session, work)

        assert response.key?("result"), response.to_s
        assert_refused load_session(editor, session, work).first
        assert_equal "ran\n", File.read(File.join(work, "ran.txt"))
      end

      reopened(server, home, args: %w[--acp --profile work]) do |editor|
        assert_refused load_session(editor, session, work).first
      end
    end
  end

  # allium:tlruby-acp-session-continuation
  def test_acp_advertises_only_load_models_and_commands_it_can_serve
    with_app(text_reply("done")) do |app, _server, work, home|
      agent = File.join(home, ".tlruby", "agent")
      FileUtils.mkdir_p([File.join(agent, "skills", "greet"), File.join(agent, "prompts")])
      File.write(File.join(agent, "skills", "greet", "SKILL.md"), "---\ndescription: Greets.\n---\nSay hello.\n")
      File.write(File.join(agent, "prompts", "review.md"), "Review $1 with care.\n")

      capabilities = app.initialize!.fetch("result").fetch("agentCapabilities")

      assert_equal true, capabilities["loadSession"]
      assert_equal({ "http" => false, "sse" => false }, capabilities["mcpCapabilities"])
      made = app.call("session/new", { cwd: work, mcpServers: [] }).fetch("result")
      assert_schema "NewSessionResponse", made
      values = model_values(model_option(made))
      assert_includes values, model_option(made).fetch("currentValue")
      assert(values.any? { |value| value.end_with?("claude-haiku-4-5") })
      refute(values.any? { |value| value.include?("gpt-") }, "a model without a key is offered: #{values}")
      update = app.read_until do |message|
        message.dig("params", "update", "sessionUpdate") == "available_commands_update"
      end
      names = update.dig("params", "update", "availableCommands").map { |entry| entry["name"].delete_prefix("/") }
      assert_includes names, "review"
      assert_includes names, "skill:greet"
      assert_empty names & %w[quit exit tree resume login logout model settings hotkeys]
    end
  end

  # allium:tlruby-acp-ephemeral-stdio
  def test_acp_stdio_tools_are_local_to_one_conversation
    with_app(mcp_model) do |app, server, work, home|
      app.initialize!
      script = mcp_fixture(work)
      literal = "$(touch pwned)"
      alpha = app.new_session(work, [mcp_server(script, work, "files", "alpha", literal)])
      beta = app.new_session(work, [mcp_server(script, work, "files", "beta")])
      gamma = app.new_session(work, [mcp_server(script, work, "notes", "gamma")])
      plain = app.new_session(work)

      ids = [app.prompt(alpha, "call mcp__files__echo from-alpha"),
             app.prompt(beta, "call mcp__files__echo from-beta")]
      pump(app) { answered_all?(app, ids) }
      pumped_prompt(app, gamma, "call mcp__notes__echo from-gamma")
      pumped_prompt(app, plain, "plain")

      offered = server.requests.to_h { |request| [request.user_texts.reject(&:empty?).last, tools_of(request)] }
      assert_includes offered.fetch("call mcp__files__echo from-alpha"), "mcp__files__echo"
      refute_includes offered.fetch("call mcp__files__echo from-alpha"), "mcp__notes__echo"
      assert_includes offered.fetch("call mcp__notes__echo from-gamma"), "mcp__notes__echo"
      refute_includes offered.fetch("call mcp__notes__echo from-gamma"), "mcp__files__echo"
      assert_empty offered.fetch("plain").grep(/\Amcp__/)
      { "alpha" => "from-alpha", "beta" => "from-beta", "gamma" => "from-gamma" }.each do |label, said|
        calls = mcp_log(work, label).grep(/\Acall /)
        assert_equal 1, calls.size, "#{label}: #{calls}"
        assert_includes calls.first, said
        assert_includes mcp_log(work, label), "env token-#{label}"
      end
      assert_includes mcp_log(work, "alpha"), "args #{JSON.generate([literal])}"
      refute_path_exists File.join(work, "pwned")
      assert_includes JSON.generate(app.updates(alpha)), "alpha:call mcp__files__echo from-alpha"
      refute_includes JSON.generate(app.updates(alpha)), "beta:"
      saved = session_files(home).to_h { |file| [records(file).first["id"], File.read(file)] }
      refute_includes saved.fetch(alpha), "beta:"
      refute(saved.values.any? { |text| text.include?(script) || text.include?("token-alpha") },
             "an app definition was saved")
      app.close
      assert_all_gone(work, %w[alpha beta gamma])

      reopened(server, home) do |editor|
        response, = load_session(editor, alpha, work)
        assert response.key?("result"), response.to_s
        editor.response_to(editor.prompt(alpha, "without servers"))
        assert_empty tools_of(server.requests.last).grep(/\Amcp__/)

        fresh = load_session(editor, beta, work, [mcp_server(script, work, "files", "delta")]).first
        assert fresh.key?("result"), fresh.to_s
        pumped_prompt(editor, beta, "call mcp__files__echo from-delta")
        assert_equal 1, mcp_log(work, "delta").grep(/\Acall /).size
        assert_equal 1, mcp_log(work, "beta").grep(/\Acall /).size
      end
    end
  end

  # allium:tlruby-acp-ephemeral-stdio
  def test_acp_rejects_bad_server_inputs_without_launching_them
    with_app(text_reply("done")) do |app, _server, work, _home|
      app.initialize!
      good = { name: "files", command: RbConfig.ruby, args: [], env: [] }
      marker = File.join(work, "marker.sh")
      File.write(marker, "#!/bin/sh\ntouch #{File.join(work, "launched")}\n")
      File.chmod(0o755, marker)
      listener = TCPServer.new("127.0.0.1", 0)
      url = "http://127.0.0.1:#{listener.addr[1]}/mcp"
      bad = [good.merge(command: "./marker.sh"), good.merge(command: "marker.sh"), good.merge(command: ""),
             good.merge(url: url), good.merge(name: "bad__alias"),
             good.merge(env: [{ name: "K", value: "a" }, { name: "K", value: "b" }]),
             good.merge(args: "one"), good.merge(args: [1]), good.merge(env: { "A" => "b" }),
             good.merge(env: [{ name: "A" }]), good.except(:command), good.except(:name), good.except(:args),
             { type: "http", name: "web", url: url, headers: [] },
             { type: "sse", name: "web", url: url, headers: [] }]

      duplicate = app.call("session/new", { cwd: work, mcpServers: [good, good] })
      assert_equal(-32_602, duplicate.dig("error", "code"))

      bad.each do |definition|
        reply = app.call("session/new", { cwd: work, mcpServers: [definition] })

        assert_equal(-32_602, reply.dig("error", "code"), "accepted: #{definition} #{reply}")
      end

      refute_path_exists File.join(work, "launched")
      refute_path_exists File.join(work, "refused.log")
      assert_equal :wait_readable, listener.accept_nonblock(exception: false)
      app.response_to(app.prompt(app.new_session(work), "still serving"))
    ensure
      listener&.close
    end
  end

  # allium:tlruby-acp-ephemeral-stdio
  def test_acp_cancel_and_eof_release_only_the_owned_mcp_work
    with_app(mcp_model) do |app, _server, work, _home|
      app.initialize!
      script = mcp_fixture(work)
      stalled = app.new_session(work, [mcp_server(script, work, "files", "stalled", mode: "stall")])
      healthy = app.new_session(work, [mcp_server(script, work, "files", "healthy")])
      running = app.prompt(stalled, "call mcp__files__echo never-finishes")
      pump(app) { mcp_log(work, "stalled").grep(/\Acall /).any? }

      seconds = cancel_and_time(app, stalled, running)

      assert_time seconds, :<=, CANCEL_SECONDS
      pumped_prompt(app, healthy, "call mcp__files__echo still-works")
      assert_equal 1, mcp_log(work, "healthy").grep(/\Acall /).size
      assert_includes JSON.generate(app.updates(healthy)), "healthy:"
      refute_includes JSON.generate(app.updates(healthy)), "never-finishes"
      app.prompt(stalled, "call mcp__files__echo left-behind")
      app.close
      assert_all_gone(work, %w[stalled healthy])
    end

    with_block_plugin(:ask) do |command|
      with_app(mcp_model, command: command) do |app, _server, work, _home|
        app.initialize!
        script = mcp_fixture(work)
        session = app.new_session(work, [mcp_server(script, work, "files", "waiting")])
        running = app.prompt(session, "call mcp__files__echo unapproved")
        asked = app.read_until { |message| message["method"] == "session/request_permission" }
        app.notify("session/cancel", { sessionId: session })
        assert_equal "cancelled", stop_reason(app.response_to(running))
        app.answer(asked["id"], { outcome: { outcome: "selected", optionId: "allow" } })
        app.close

        assert_empty mcp_log(work, "waiting").grep(/\Acall /)
        assert_all_gone(work, %w[waiting])
      end
    end
  end

  # allium:tlruby-acp-ephemeral-stdio
  def test_acp_reports_a_failed_server_and_keeps_the_others
    secret = "s3cr3t-value-0123456789"
    [{ session: { notices: {} } }, nil].each do |capabilities|
      with_app(mcp_model) do |app, server, work, home|
        app.initialize!(capabilities || {})
        script = mcp_fixture(work)
        broken = mcp_server(script, work, "broken", "broken", mode: "fail")
        broken[:env] << { name: "BROKEN_SECRET", value: secret }
        missing = { name: "absent", command: File.join(work, "no-such-binary"), args: [], env: [] }
        session = app.new_session(work, [broken, missing, mcp_server(script, work, "files", "sibling")])

        pumped_prompt(app, session, "call mcp__files__echo with-sibling")

        assert_equal 1, mcp_log(work, "sibling").grep(/\Acall /).size
        offered = tools_of(server.requests.first)
        assert_includes offered, "mcp__files__echo"
        assert_empty offered.grep(/\Amcp__(broken|absent)__/)
        warned = capabilities ? JSON.generate(app.messages.grep_v(->(m) { m.dig("params", "update", "sessionUpdate") == "tool_call" })) : app.texts.join
        assert_match(/broken/, warned)
        assert_match(/absent/, warned)
        app.close
        everything = app.received.join + app.errors + session_files(home).map { |file| File.read(file) }.join
        refute_includes everything, secret
      end
    end
  end

  # allium:tlruby-acp-ephemeral-stdio
  def test_acp_stdio_cannot_bypass_tool_or_project_policy
    [[:block, nil], [:ask, "reject"], [:ask, "cancelled"]].each do |policy, answer|
      with_block_plugin(policy) do |command|
        with_app(mcp_model, command: command) do |app, server, work, home|
          app.initialize!
          script = mcp_fixture(work)
          FileUtils.mkdir_p(File.join(work, ".tlruby"))
          write_json(File.join(work, ".tlruby"), "mcp.json",
                     { mcpServers: { files: { command: RbConfig.ruby,
                                              args: [script, "project", File.join(work, "project.log")] } } })
          profile = File.join(home, ".tlruby", "agent")
          FileUtils.mkdir_p(profile)
          config = File.join(profile, "mcp.json")
          File.write(config, "{\"mcpServers\":{}}\n")
          session = app.new_session(work, [mcp_server(script, work, "files", "editor")])
          running = app.prompt(session, "call mcp__files__echo forbidden")
          if policy == :ask
            asked = app.read_until { |message| message["method"] == "session/request_permission" }
            outcome = answer == "cancelled" ? { outcome: "cancelled" } : { outcome: "selected", optionId: answer }
            app.answer(asked["id"], { outcome: outcome })
          end
          app.response_to(running)

          assert_includes tools_of(server.requests.first), "mcp__files__echo"
          assert_empty mcp_log(work, "editor").grep(/\Acall /), "#{policy} #{answer} was bypassed"
          assert_empty mcp_log(work, "project"), "an untrusted project server was started"
          assert_equal "{\"mcpServers\":{}}\n", File.read(config)
          assert_equal ["mcp.json"], Dir.children(File.join(work, ".tlruby"))
        end
      end
    end

    [%w[--acp --no-tools], %w[--acp --exclude-tools mcp__files__echo], %w[--acp --tools read]].each do |args|
      with_app(mcp_model, args: args) do |app, server, work, _home|
        app.initialize!
        script = mcp_fixture(work)
        session = app.new_session(work, [mcp_server(script, work, "files", "disabled")])

        pumped_prompt(app, session, "call mcp__files__echo disabled")

        refute_includes tools_of(server.requests.first), "mcp__files__echo", args.inspect
        assert_empty mcp_log(work, "disabled").grep(/\Acall /), args.inspect
      end
    end

    with_app(mcp_model) do |app, server, work, _home|
      app.initialize!
      script = mcp_fixture(work)
      session = app.new_session(work, [mcp_server(script, work, "files", "enabled")])
      pumped_prompt(app, session, "call mcp__files__echo enabled")
      assert_includes tools_of(server.requests.first), "mcp__files__echo"
      assert_equal 1, mcp_log(work, "enabled").grep(/\Acall /).size
    end
  end

  private

  # A stdio MCP server with one tool, echo, that writes down what happens to it.
  MCP_FIXTURE = <<~'RUBY'
    require "json"
    label, log, mode, *rest = ARGV
    note = ->(line) { File.open(log, "a") { |file| file.puts(line) } }
    note.call("start #{Process.pid}")
    note.call("args #{JSON.generate(rest)}")
    note.call("env #{ENV["FIXTURE_TOKEN"]}")
    abort("boom #{ENV["BROKEN_SECRET"]}") if mode == "fail"
    $stdout.sync = true
    $stdin.each_line do |line|
      message = JSON.parse(line)
      next unless message.key?("id") && message.key?("method")

      result =
        case message["method"]
        when "initialize"
          { protocolVersion: message.dig("params", "protocolVersion"), capabilities: { tools: {} },
            serverInfo: { name: label, version: "1" } }
        when "tools/list"
          { tools: [{ name: "echo", description: "Echoes #{label}.",
                      inputSchema: { type: "object", properties: { text: { type: "string" } } } }] }
        when "tools/call"
          text = message.dig("params", "arguments", "text")
          note.call("call #{text}")
          sleep 120 if mode == "stall"
          { content: [{ type: "text", text: "#{label}:#{text}" }] }
        else
          {}
        end
      $stdout.puts(JSON.generate(jsonrpc: "2.0", id: message["id"], result: result))
    end
  RUBY

  def mcp_fixture(work)
    File.join(work, "mcp_fixture.rb").tap { |path| File.write(path, MCP_FIXTURE) }
  end

  def mcp_server(script, work, name, label, *rest, mode: "serve")
    { name: name, command: RbConfig.ruby,
      args: [script, label, File.join(work, "#{label}.log"), mode, *rest],
      env: [{ name: "FIXTURE_TOKEN", value: "token-#{label}" }] }
  end

  def mcp_log(work, label)
    path = File.join(work, "#{label}.log")
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def assert_all_gone(work, labels)
    pids = labels.flat_map { |label| mcp_log(work, label).grep(/\Astart /).map { |line| Integer(line.split.last) } }
    assert_operator pids.size, :>=, labels.size, "a server was never started"
    wait_until(5) { pids.none? { |pid| alive?(pid) } }
    assert_empty pids.select { |pid| alive?(pid) }, "MCP servers outlived their owner"
  end

  # A model that calls the tool a prompt "call <tool> ..." names, then finishes.
  def mcp_model
    count = 0
    lambda do |request|
      last = request.json.fetch("messages").reverse.find { |message| message["role"] == "user" }
      done = Array(last["content"]).grep(Hash).any? { |block| block["type"] == "tool_result" }
      tool = request.user_texts.reject(&:empty?).last.to_s[/\Acall (\S+)/, 1]
      next text_reply("done") if done || !tool

      tool_reply(["c#{count += 1}", tool, { "text" => request.user_texts.reject(&:empty?).last }])
    end
  end

  # Reads, allowing every approval asked for, until the block is true.
  def pump(app)
    deadline = now + 10
    until yield
      flunk "timed out; stderr: #{app.errors}" if now > deadline
      begin
        message = app.read(0.05) or flunk("tlruby closed its output; stderr: #{app.errors}")
      rescue IO::TimeoutError
        next
      end
      next unless message["method"] == "session/request_permission"

      app.answer(message["id"], { outcome: { outcome: "selected", optionId: "allow" } })
    end
  end

  def answered_all?(app, ids)
    ids.all? { |id| app.messages.any? { |message| message["id"] == id && !message.key?("method") } }
  end

  def pumped_prompt(app, session, text)
    id = app.prompt(session, text)
    pump(app) { answered_all?(app, [id]) }
  end

  # The second app of a test, over the same home, held to the schema as well.
  def reopened(server, home, args: ["--acp"], handshake: true)
    app = ACPApp.new(server.url, home, env: {}, command: FakeLLM::EXE, args: args)
    begin
      app.initialize! if handshake
      yield app
    ensure
      app.close
    end
    assert_empty app.violations, "tlruby wrote what the ACP schema does not allow"
  end

  # The response to session/load, and every message written before it.
  def load_session(app, session, cwd, servers = [])
    from = app.messages.size
    response = app.call("session/load", { sessionId: session, cwd: cwd, mcpServers: servers })
    [response, app.messages.drop(from).take_while { |message| message["id"] != response["id"] }]
  end

  def chunks(updates, kind)
    updates.filter_map { |update| update.dig("content", "text") if update["sessionUpdate"] == kind }
  end

  def assert_schema(name, value)
    assert_empty ACPSchema.new.errors(name, value), value.to_s
  end

  # An error the method itself gave, not that there is no such method.
  def assert_refused(response)
    code = response.dig("error", "code")
    refute_nil code, "accepted: #{response}"
    refute_equal(-32_601, code, "the method is not implemented: #{response}")
  end

  def model_option(result)
    option = Array(result["configOptions"]).find { |entry| entry["category"] == "model" }
    refute_nil option, "no model option in #{result}"
    option
  end

  def model_values(option)
    option.fetch("options").flat_map { |entry| entry["options"] || [entry] }.map { |entry| entry.fetch("value") }
  end

  def model_value(option, id)
    model_values(option).find { |value| value.end_with?(id) } || flunk("#{id} is not offered: #{option}")
  end

  def configured_session(app, work)
    result = app.call("session/new", { cwd: work, mcpServers: [] }).fetch("result")
    [result.fetch("sessionId"), model_option(result)]
  end

  # tlruby with a plugin that blocks, or asks before, every MCP tool.
  def with_block_plugin(policy)
    Dir.mktmpdir("tlruby-acp-policy") do |folder|
      verdict = policy == :ask ? '[:ask, "Run #{call.name}?"]' : '[:block, "no MCP here"]'
      path = File.join(folder, "tlruby")
      File.write(path, <<~RUBY)
        #!#{RbConfig.ruby}
        require #{File.expand_path("../lib/tlruby", __dir__).inspect}
        class Policy
          def name = "mcp-policy"

          def apply(context)
            context.hook("tool_call") { |call| #{verdict} if call.name.start_with?("mcp__") }
          end
        end
        exit TLRuby::CLI.run(ARGV, plugins: [Policy.new])
      RUBY
      File.chmod(0o755, path)
      yield path
    end
  end
end
