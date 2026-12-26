# frozen_string_literal: true

require "test_helper"
require "support/session_files"
require "tlruby/llm/message"
require "tlruby/session/store"

# The original Pi and the real exe/tlruby take turns on one session file. Pi
# runs with a temporary HOME and config folder, offline, against the fake
# server, so it cannot reach the user's own data.
class SessionInteropTest < Minitest::Test
  include SessionFiles

  # The script an installed `pi` command leads to, past version manager shims.
  # Only the program is looked for in the folder mise installs into.
  def self.pi_script
    found = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |folder| File.join(folder, "pi") }
    found += Dir.glob(File.join(ENV.fetch(CleanEnvironment::PROGRAMS), "node", "*", "bin/pi"))
    found.select { |path| File.exist?(path) }
         .map { |path| File.realpath(path) }
         .find { |path| path.include?("pi-coding-agent/") && path.end_with?(".js") }
  end

  SCRIPT = pi_script
  # A global npm package sits in <prefix>/lib/node_modules, beside <prefix>/bin.
  NODE = SCRIPT && File.join(SCRIPT.split("/lib/node_modules/").first, "bin/node")
  VERSION = SCRIPT && JSON.parse(File.read("#{SCRIPT[%r{\A.*pi-coding-agent/}]}package.json"))["version"]
  SKIP = "SKIPPED session interop: the original Pi was not found on PATH or in mise, so opening " \
         "each other's sessions was NOT tested"
  # A 1x1 PNG.
  PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"

  puts(SCRIPT ? "session interop: original Pi #{VERSION} (#{SCRIPT})" : SKIP)

  def setup
    skip SKIP unless SCRIPT && File.executable?(NODE)

    @root = Dir.mktmpdir("tlruby-interop")
    @home = File.join(@root, "home")
    @project = File.join(@root, "project")
    @agent = File.join(@home, ".pi", "agent")
    FileUtils.mkdir_p([@project, @agent])
    File.binwrite(File.join(@project, "dot.png"), PNG.unpack1("m0"))
  end

  def teardown
    FileUtils.rm_rf(@root) if @root
  end

  # Runs the original Pi and returns what it printed.
  def pi(url, *args, model: "anthropic/claude-opus-5-5")
    providers = { anthropic: { baseUrl: url },
                  openai: { baseUrl: url, api: "openai-responses", models: [{ id: "gpt-test", reasoning: true }] } }
    File.write(File.join(@agent, "models.json"), JSON.generate(providers: providers))
    env = { "HOME" => @home, "PI_CODING_AGENT_DIR" => @agent, "PI_OFFLINE" => "1", "ANTHROPIC_API_KEY" => "test-key",
            "OPENAI_API_KEY" => "test-openai-key", "PATH" => "#{File.dirname(NODE)}:/usr/bin:/bin" }
    out = File.join(@root, "pi.out")
    err = File.join(@root, "pi.err")
    pid = Process.spawn(env, NODE, SCRIPT, "--offline", "--model", model, *args,
                        unsetenv_others: true, chdir: @project, in: File::NULL, out: out, err: err)
    status = nil
    wait_until(60) { (status = Process.wait2(pid, Process::WNOHANG)&.last) }
    assert_equal [0, ""], [status.exitstatus, File.read(err)]
    File.read(out)
  ensure
    finish(pid) if pid && !status
  end

  def continue_with_tlruby(url, path, prompt)
    out, err, status = tlruby(url, @home, "-p", prompt, "--session", path, chdir: @project)
    assert_equal ["", 0], [err, status.exitstatus]
    out
  end

  # A turn that thinks, reads the image, and answers.
  def first_turn(word)
    looking = [FakeLLM.message_start,
               *FakeLLM.block(0, { type: "thinking", thinking: "", signature: "" },
                              { type: "thinking_delta", thinking: "I will look." },
                              { type: "signature_delta", signature: "sig-1" }),
               *FakeLLM.tool_block(1, "toolu_1", "read", { path: "dot.png" }),
               *FakeLLM.message_end("tool_use")]
    [FakeLLM.reply(looking), FakeLLM.reply(FakeLLM.text_events(word))]
  end

  # The blocks of one kind in what the model was sent.
  def sent(request, type)
    request.json.fetch("messages").flat_map { |message| Array(message["content"]).grep(Hash) }
           .flat_map { |block| [block, *Array(block["content"]).grep(Hash)] }
           .select { |block| block["type"] == type }
  end

  def said(request)
    sent(request, "text").map { |block| block["text"] }
  end

  def assert_history(request)
    assert_equal [["toolu_1", "read", { "path" => "dot.png" }]],
                 sent(request, "tool_use").map { |block| block.values_at("id", "name", "input") }
    assert_equal ["toolu_1"], sent(request, "tool_result").map { |block| block["tool_use_id"] }
    assert_equal [["I will look.", "sig-1"]], sent(request, "thinking").map { |b| b.values_at("thinking", "signature") }
    assert_equal [PNG], sent(request, "image").map { |block| block.dig("source", "data") }
  end

  def assert_one_chain(path)
    entries = records(path).drop(1)
    assert_equal entries.size, File.readlines(path).size - 1, "every line should be an entry"
    assert_equal [nil, *entries.map { |entry| entry["id"] }[0...-1]], entries.map { |entry| entry["parentId"] }
  end

  # A session file as a kill leaves it while the second of two calls runs.
  def killed_in_a_turn(path)
    store = TLRuby::Session::Store.open(path, cwd: @project, warnings: StringIO.new)
    calls = %w[toolu_1 toolu_2].map { |id| TLRuby::LLM::ToolCall.new(id: id, name: "read", arguments: {}) }
    store.start(provider: "anthropic", model: "claude-opus-5-5")
    store.record(TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new("read both")]))
    store.record(TLRuby::LLM::AssistantMessage.new(model: "claude-opus-5-5", content: calls, stop_reason: "toolUse",
                                                   provider: "anthropic", api: "anthropic-messages"))
    calls.each { |call| store.tool_started(call) }
    store.keep_result(TLRuby::LLM::ToolResultMessage.new(tool_call_id: "toolu_1", tool_name: "read",
                                                         content: [TLRuby::LLM::Text.new("kept as it ended")]))
    store.close
  end

  def answered_ids(request) = sent(request, "tool_result").map { |block| block["tool_use_id"] }

  def test_pi_opens_a_session_with_results_tlruby_saved_early
    path = File.join(@project, "killed.jsonl")
    untouched = File.join(@project, "untouched.jsonl")
    killed_in_a_turn(path)
    FileUtils.cp(path, untouched)
    replies = %w[pi tlruby again].map { |word| FakeLLM.reply(FakeLLM.text_events(word)) }
    FakeLLM.run(*replies) do |url, server|
      assert_equal "pi\n", pi(url, "--session", untouched, "-p", "go on")
      assert_equal %w[toolu_1 toolu_2], answered_ids(server.requests.last)

      out, _, status = tlruby(url, @home, "-p", "go on", "--session", path, chdir: @project)

      assert_equal ["tlruby\n", 0], [out, status.exitstatus]
      assert_equal "again\n", pi(url, "--session", path, "-p", "and now?")
      assert_equal %w[toolu_1 toolu_2], answered_ids(server.requests.last)
      assert_includes sent(server.requests.last, "tool_result").first.to_s, "kept as it ended"
    end
  end

  def test_pi_continues_a_session_tlruby_wrote
    path = File.join(@project, "talk.jsonl")
    # The header then records a branch, which Pi does not know of.
    FileUtils.mkdir_p(File.join(@project, ".git"))
    File.write(File.join(@project, ".git", "HEAD"), "ref: refs/heads/feature/interop\n")
    FakeLLM.run(*first_turn("tlruby saw it"), FakeLLM.reply(FakeLLM.text_events("pi goes on")),
                FakeLLM.reply(FakeLLM.text_events("back again"))) do |url, server|
      continue_with_tlruby(url, path, "look at dot.png")
      header = File.readlines(path).first

      assert_equal "feature/interop", JSON.parse(header)["gitBranch"]
      assert_equal "pi goes on\n", pi(url, "--session", path, "-p", "what did you see?")
      assert_equal header, File.readlines(path).first, "Pi did not keep the header as it was"
      assert_history(server.requests.last)
      assert_includes said(server.requests.last), "tlruby saw it"

      assert_equal "back again\n", continue_with_tlruby(url, path, "and now?")
      assert_history(server.requests.last)
      assert_includes said(server.requests.last), "pi goes on"
      assert_one_chain(path)
    end
  end

  def test_pi_continues_a_session_tlruby_exported
    path = File.join(@project, "talk.jsonl")
    exported = File.join(@project, "exported.jsonl")
    FakeLLM.run(*first_turn("tlruby saw it"), FakeLLM.reply(FakeLLM.text_events("pi goes on"))) do |url, server|
      continue_with_tlruby(url, path, "look at dot.png")
      _, err, status = tlruby(url, @home, "--export", path, exported, chdir: @project)

      assert_equal ["", 0], [err, status.exitstatus], "the session was not exported"
      assert_equal "pi goes on\n", pi(url, "--session", exported, "-p", "what did you see?")
      assert_history(server.requests.last)
      assert_includes said(server.requests.last), "tlruby saw it"
      assert_one_chain(exported)
    end
  end

  def test_tlruby_continues_a_session_pi_wrote
    FakeLLM.run(*first_turn("pi saw it"), FakeLLM.reply(FakeLLM.text_events("tlruby goes on")),
                FakeLLM.reply(FakeLLM.text_events("pi again"))) do |url, server|
      pi(url, "-p", "look at dot.png")
      path, = Dir.glob(File.join(@agent, "sessions", "*", "*.jsonl"))
      written = File.binread(path)

      assert_equal "tlruby goes on\n", continue_with_tlruby(url, path, "what did you see?")
      assert_history(server.requests.last)
      assert_includes said(server.requests.last), "pi saw it"
      assert File.binread(path).start_with?(written), "tlruby rewrote what Pi had written"

      assert_equal "pi again\n", pi(url, "--session", path, "-p", "and now?")
      assert_history(server.requests.last)
      assert_includes said(server.requests.last), "tlruby goes on"
      assert_one_chain(path)
    end
  end

  # A Responses answer of encrypted reasoning and one message.
  def responses_turn(reasoning_id, message_id, word)
    item = { type: "reasoning", id: reasoning_id, summary: [] }
    done = item.merge(summary: [{ type: "summary_text", text: "생각" }], encrypted_content: "ENC-#{reasoning_id}")
    FakeLLM.response([{ type: "response.output_item.added", output_index: 0, item: item },
                      { type: "response.output_item.done", output_index: 0, item: done }],
                     FakeLLM.message_item(1, word, id: message_id, phase: "final_answer"))
  end

  def assert_carried(request, reasoning_id, message_id)
    input = request.json.fetch("input")
    assert_includes input.map { |item| item.values_at("type", "id", "encrypted_content") },
                    ["reasoning", reasoning_id, "ENC-#{reasoning_id}"]
    assert_includes input.map { |item| item.values_at("type", "id", "phase") },
                    ["message", message_id, "final_answer"]
  end

  def test_pi_and_tlruby_carry_each_others_responses_signatures
    path = File.join(@project, "talk.jsonl")
    model = "openai/gpt-test"
    turns = [responses_turn("rs_one", "msg_one", "첫째"), responses_turn("rs_two", "msg_two", "둘째"),
             responses_turn("rs_three", "msg_three", "셋째")]
    FakeLLM.run(*turns) do |url, server|
      env = { "OPENAI_API_KEY" => "test-openai-key", "OPENAI_BASE_URL" => url }
      tlruby_says = lambda do |*args|
        out, err, status = FakeLLM.tlruby(url, *args, "--session", path, env: env, home: @home, chdir: @project)
        assert_equal ["", 0], [FakeLLM.but_unlisted(err), status.exitstatus]
        out
      end
      assert_equal "첫째\n", tlruby_says.call("-p", "하나", "--model", model)

      assert_equal "둘째\n", pi(url, "--session", path, "-p", "둘", model: model)
      assert_carried(server.requests.last, "rs_one", "msg_one")

      assert_equal "셋째\n", tlruby_says.call("-p", "셋")
      assert_carried(server.requests.last, "rs_one", "msg_one")
      assert_carried(server.requests.last, "rs_two", "msg_two")
      assert_one_chain(path)
    end
  end
end
