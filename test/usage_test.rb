# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tlruby"
require "tlruby/llm/plugin"
require "tlruby/agent/loop"
require "tlruby/agent/judge"
require "tlruby/tools/policy"
require "tlruby/tools/bash"
require "tlruby/session/store"
require "support/acp_app"
require "support/fake_llm"
require "support/session_files"

class UsageTest < Minitest::Test
  include SessionFiles

  MODEL = "claude-opus-5-5"

  def test_the_last_reply_of_a_branch_is_told_until_a_summary_follows_it
    said = lambda do |reason, input, cache_read|
      usage = { "input" => input, "output" => 1, "cacheRead" => cache_read, "cacheWrite" => 0 }
      { "type" => "message", "message" => { "role" => "assistant", "stopReason" => reason, "usage" => usage } }
    end
    branch = [said.call("stop", 10, 90), said.call("error", 7, 0)]

    assert_equal [10, 90], TLRuby::Usage.last_reply(branch).then { [_1.input, _1.cache_read] }
    assert_equal 101, TLRuby::Usage.in_context(branch)
    assert_nil TLRuby::Usage.last_reply(branch + [{ "type" => "compaction" }])
  end

  def test_a_reply_without_usage_is_estimated
    silent = FakeLLM.reply([FakeLLM.message_start({}), *FakeLLM.text_block(0, "a" * 35),
                            *FakeLLM.message_end("end_turn", {})])
    with_loop(silent) do |agent, _server|
      agent.run([user("b" * 70)])

      usage = agent.messages.last.usage
      assert_equal [true, 20, 10], [usage.estimated, usage.input, usage.output]
      assert agent.spent.estimated?
      assert_equal 30, agent.spent.total
    end
  end

  def test_a_reply_without_usage_from_an_openai_compatible_server_is_estimated
    silent = { "openai-completions" => FakeLLM.completion(FakeLLM.completion_text("a" * 35)),
               "openai-responses" => FakeLLM.response(
                 FakeLLM.message_item(0, "a" * 35),
                 final: { type: "response.completed", response: { id: "resp_test", status: "completed" } }
               ) }
    silent.each do |api, reply|
      FakeLLM.run(reply) do |url, _server|
        env = { "OPENAI_API_KEY" => "test-openai-key", "OPENAI_BASE_URL" => url, "OPENAI_API" => api }
        kernel = TLRuby::Kernel.new
        [TLRuby::LLM::ClientPlugin.new(env, provider: "openai"),
         TLRuby::Tools::Pipeline::Plugin.new].each { |plugin| kernel.load(plugin) }
        agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"),
                                        model: "gpt-test")
        agent.run([user("b" * 70)])

        usage = agent.messages.last.usage
        assert_equal [true, 20, 10], [usage.estimated, usage.input, usage.output], api
        assert agent.spent.estimated?, api
        kernel.plugins.reverse_each { |name| kernel.unload(name) }
      end
    end
  end

  def test_reported_usage_is_kept_as_it_is
    reported = { input_tokens: 7, output_tokens: 1, cache_read_input_tokens: 100, cache_creation_input_tokens: 3 }
    reply = FakeLLM.reply([FakeLLM.message_start(reported), *FakeLLM.text_block(0, "a" * 350),
                           *FakeLLM.message_end])
    with_loop(reply, reply) do |agent, _server|
      agent.run([user("go")])
      agent.run([user("again")])

      spent = agent.spent
      assert_equal [14, 10, 200, 6, 230], [spent.input, spent.output, spent.cache_read, spent.cache_write, spent.total]
      refute spent.estimated?
      refute agent.messages.last.usage.estimated
    end
  end

  def test_a_korean_only_text_counts_each_syllable
    # Nine syllables and two spaces.
    assert_equal 10, estimate("오늘 날씨가 좋습니다")
    assert_equal 100, estimate("한" * 100)
    # Kana and Han characters are counted the same way.
    assert_equal 12, estimate("ひらがなカタカナ漢字中文")
  end

  def test_an_english_only_text_counts_three_and_a_half_characters_a_token
    assert_equal 10, estimate("x" * 35)
    assert_equal 13, estimate("The quick brown fox jumps over the dog.....")
    assert_equal 0, estimate("")
  end

  def test_a_request_counts_the_system_prompt_the_tools_and_every_kind_of_content
    require "tlruby/usage"
    call = TLRuby::LLM::ToolCall.new(id: "t1", name: "ls", arguments: { "path" => "." })
    asked = TLRuby::LLM::AssistantMessage.new(model: MODEL, content: [TLRuby::LLM::Thinking.new("t" * 7), call])
    image = TLRuby::LLM::Image.new(data: "AAAA", mime_type: "image/png")
    result = TLRuby::LLM::ToolResultMessage.new(tool_call_id: "t1", tool_name: "ls", content: [image])
    request = TLRuby::LLM::Request.new(model: MODEL, messages: [user("u" * 70), asked, result],
                                       system_prompt: "s" * 35, tools: [])

    # 70 + 35 characters, "ls" + {"path":"."} + 7 thinking, and 4,800 for the image.
    assert_equal ((70 + 35 + 2 + 12 + 7 + 4800) / 3.5).ceil, TLRuby::Usage.estimate_request(request)
  end

  def test_an_estimate_is_marked_wherever_it_shows
    silent = FakeLLM.reply([FakeLLM.message_start({}), *FakeLLM.text_block(0, "끝"),
                            *FakeLLM.message_end("end_turn", {})])
    FakeLLM.run(silent) do |url, _server|
      Dir.mktmpdir do |home|
        out = StringIO.new
        err = StringIO.new
        limits = TLRuby::Agent::Limits.new(tokens: 1_000_000)
        Dir.chdir(home) do
          TLRuby::CLI.run(["-p", "go"], out: out, err: err, input: StringIO.new,
                                        env: FakeLLM.environment(url, home), limits: limits)
        end

        entries = records(session_files(home).fetch(0))
        said = entries.filter_map { |entry| entry["message"] }.last
        assert_equal true, said.dig("usage", "estimated"), "the message in the session file"
        verdict = entries.find { |entry| entry["customType"] == "tlruby.verdict" }.fetch("data")
        assert_equal true, verdict.dig("usage", "estimated"), "the usage of the run"
        assert_equal true, verdict.dig("sessionUsage", "estimated"), "the usage of the session"
      end
    end
    tally = TLRuby::Usage::Tally.new
    usage = TLRuby::LLM::Usage.new
    usage.input = 5
    usage.estimated = true
    tally.add(usage)
    assert_equal "about 5 tokens used, partly estimated (input 5, output 0, cache read 0, cache write 0)", tally.to_s
  end

  def test_the_session_total_is_restored_from_the_file
    first = { input_tokens: 10, cache_read_input_tokens: 1000, cache_creation_input_tokens: 20 }
    replies = [FakeLLM.reply([FakeLLM.message_start(first), *FakeLLM.text_block(0, "하나"),
                              *FakeLLM.message_end]),
               FakeLLM.reply([FakeLLM.message_start({}), *FakeLLM.text_block(0, "x" * 35),
                              *FakeLLM.message_end("end_turn", {})])]
    FakeLLM.run(*replies) do |url, _server|
      Dir.mktmpdir do |home|
        assert tlruby(url, home, "-p", "go", chdir: home).last.success?
        path = session_files(home).fetch(0)
        assert tlruby(url, home, "-p", "more", "--session", path, chdir: home).last.success?

        require "tlruby/usage"
        store = TLRuby::Session::Store.open(path, cwd: home, warnings: StringIO.new)
        total = TLRuby::Usage.of_entries(store.entries)
        store.close
        assert total.estimated?, "the second reply had no usage"
        assert_equal [1000, 20], [total.cache_read, total.cache_write]
        assert_operator total.input, :>, 10
        assert_equal 5 + 10, total.output
        # What the last verdict of the second run says of the session.
        saved = records(path).reverse.find { |entry| entry["customType"] == "tlruby.verdict" }.fetch("data")
        assert_equal total.to_h, saved.fetch("sessionUsage")
        assert_operator saved.dig("usage", "totalTokens"), :<, total.total, "the run alone is less than the session"
      end
    end
  end

  def test_a_judgment_of_a_declined_call_counts_against_the_token_limit_once_and_across_resume
    asked = FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: "touch ran" }]))
    unwanted = FakeLLM.reply(FakeLLM.text_events("UNEXPECTED"))
    with_lab(asked, judgment("confirm", usage: [1000, 500]), unwanted, unwanted) do |home, project, url, server|
      run_cli(url, home, project, "-p", "go", limits: TLRuby::Agent::Limits.new(tokens: 100))

      path = session_files(home).fetch(0)
      entries = records(path)
      assert_equal 2, server.requests.size, "the primary request and the judge's, and no further primary one"
      refute File.exist?(File.join(project, "ran")), "a declined call writes nothing"
      assert_equal 1, entries.count { |entry| entry["customType"] == "tlruby.judge_usage" }
      verdict = last_verdict(entries)
      assert_equal "limit", verdict["verdict"]
      assert_match(/token limit of 100 reached/, verdict["reason"])
      # 12 + 5 tokens of the primary reply and 1000 + 500 of the judgment.
      assert_equal 1517, verdict.dig("usage", "totalTokens")
      assert_equal 1517, verdict.dig("sessionUsage", "totalTokens")

      run_cli(url, home, project, "-p", "more", "--session", path,
              limits: TLRuby::Agent::Limits.new(tokens: 100))

      resumed = last_verdict(records(path))
      assert_equal 3, server.requests.size
      assert_equal 17, resumed.dig("usage", "totalTokens"), "the limit and the usage of a run are its own"
      assert_equal 1534, resumed.dig("sessionUsage", "totalTokens")
    end
  end

  def test_a_judgment_that_reaches_the_token_limit_stops_the_next_call_of_the_same_reply_from_being_judged
    calls = [["w", "write", { path: "note.txt", content: "first overwrite" }],
             ["w2", "write", { path: "note.txt", content: "second overwrite" }]]
    confirm = judgment("confirm", usage: [1000, 500])
    unwanted = FakeLLM.reply(FakeLLM.text_events("UNEXPECTED"))
    with_lab(FakeLLM.reply(FakeLLM.tool_events(*calls)), confirm, confirm, unwanted) do |home, project, url, server|
      File.write(File.join(home, ".tlruby", "agent", "settings.json"),
                 JSON.generate("judgeModel" => "lab/local", "limits" => { "tokens" => 100 }))
      note = File.join(project, "note.txt")
      File.write(note, "disposable")

      app = ACPApp.new(url, home)
      begin
        app.initialize!
        id = app.prompt(app.new_session(File.realpath(project)), "go")
        asked = []
        response = loop do
          message = app.read_until do |said|
            said["method"] == "session/request_permission" || (said["id"] == id && !said.key?("method"))
          end
          break message unless message["method"]

          asked << message.dig("params", "toolCall", "toolCallId")
          app.answer(message.fetch("id"), { outcome: { outcome: "selected", optionId: "reject" } })
        end

        entries = records(session_files(home).fetch(0))
        results = entries.filter_map { |entry| entry["message"] }.select { |said| said["role"] == "toolResult" }
        verdict = last_verdict(entries)
        observed = { requests: server.requests.size, prompts: asked,
                     judgments: entries.count { |entry| entry["customType"] == "tlruby.judge_usage" },
                     tokens: verdict.dig("usage", "totalTokens"),
                     session_tokens: verdict.dig("sessionUsage", "totalTokens") }
        assert_equal({ requests: 2, prompts: ["w"], judgments: 1, tokens: 1517, session_tokens: 1517 }, observed)
        assert_equal "disposable", File.read(note), "a declined or unjudged call writes nothing"
        assert_equal %w[w w2], results.map { |said| said["toolCallId"] }, "every call has its one result"
        assert(results.all? { |said| said["isError"] })
        refute_match(/cancel|abort|permission was refused/i, results.last.dig("content", 0, "text"))
        assert_equal "limit", verdict["verdict"]
        assert_match(/token limit of 100 reached/, verdict["reason"])
        assert_equal "max_tokens", response.fetch("result").fetch("stopReason")
      ensure
        app.close
      end
      assert_empty app.violations, "tlruby wrote what the ACP schema does not allow"
    end
  end

  def test_a_judgment_of_steering_counts_against_the_token_limit
    command = "touch started; sleep 2"
    asked = FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: command }]))
    unwanted = FakeLLM.reply(FakeLLM.text_events("UNEXPECTED"))
    replies = [asked, judgment("safe", usage: [10, 5]), judgment("add", usage: [1000, 500]), unwanted]
    with_judge(*replies, limits: TLRuby::Agent::Limits.new(tokens: 100)) do |agent, session, project, server|
      teller = Thread.new do
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
        sleep 0.02 until File.exist?(File.join(project, "started")) ||
                         Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        agent.steer(user("also note this"))
      end
      agent.run([user("go")])
      teller.join

      assert_equal 3, server.requests.size, "primary, action judge and steering judge, and no further primary one"
      # The session of this loop holds only what the judge recorded: 15 and 1500 tokens.
      assert_equal 1515, TLRuby::Usage.of_entries(session.entries).total
      assert_equal :limit, agent.verdict.kind
      # 17 of the primary reply, 15 of the action judgment, 1500 of the steering one.
      assert_equal 1532, agent.spent.total
    end
  end

  def test_a_judgment_with_a_reason_that_shows_as_blank_never_runs_the_call
    authorized = []
    ["", "  \n\t ", "\e[2K\a"].each do |reason|
      with_lab(judgment("safe", usage: [10, 5], reason: reason)) do |home, project, url, _server|
        lab_judge(url, home, project) do |judge|
          authorized << reason if judge.action(marker_call).verdict == "safe"
        end
      end
    end
    assert_empty authorized, "blank reasons that were judged safe"
  end

  def test_a_judgment_cut_off_before_its_finish_reason_never_runs_the_call
    said = judgment_text("safe", "it only makes a marker")
    [:keep, :hang].each do |finish|
      partial = FakeLLM.completion([FakeLLM.chunk({ content: said })], done: false, finish: finish)
      with_lab(partial) do |home, project, url, _server|
        lab_judge(url, home, project, seconds: 1) do |judge|
          refute_equal "safe", judge.action(marker_call).verdict, "finish #{finish}"
        end
      end
    end
  end

  def test_a_judgment_that_times_out_after_a_partial_response_never_runs_the_call
    said = judgment_text("safe", "it only makes a marker")
    hung = FakeLLM.completion([FakeLLM.chunk({ content: said }), FakeLLM.chunk(finish: "stop")],
                              done: false, finish: :hang)
    with_lab(hung) do |home, project, url, _server|
      lab_judge(url, home, project, seconds: 1) do |judge|
        refute_equal "safe", judge.action(marker_call).verdict
      end
    end
  end

  private

  def judgment_text(verdict, reason) = JSON.generate(verdict: verdict, confidence: 0.95, reason: reason)

  def judgment(verdict, usage:, reason: "it only makes a marker")
    prompt, completion = usage
    FakeLLM.completion([FakeLLM.chunk({ content: judgment_text(verdict, reason) }),
                        FakeLLM.chunk(finish: "stop", usage: { prompt_tokens: prompt, completion_tokens: completion })])
  end

  def marker_call = TLRuby::LLM::ToolCall.new(id: "t1", name: "bash", arguments: { "command" => "sh ./mark.sh" })

  # A home whose user settings select the judge of the fake provider +lab+.
  def with_lab(*replies)
    FakeLLM.run(*replies) do |url, server|
      Dir.mktmpdir do |base|
        home = File.join(base, "home")
        project = File.join(base, "project")
        agent = File.join(home, ".tlruby", "agent")
        FileUtils.mkdir_p([agent, project])
        lab = { "baseUrl" => "#{url}/v1", "api" => "openai-completions", "apiKey" => "judge-test-key",
                "models" => [{ "id" => "local" }] }
        File.write(File.join(agent, "models.json"), JSON.generate("providers" => { "lab" => lab }))
        File.write(File.join(agent, "settings.json"), JSON.generate("judgeModel" => "lab/local"))
        yield home, project, url, server
      end
    end
  end

  def run_cli(url, home, project, *args, limits:)
    Dir.chdir(project) do
      TLRuby::CLI.run(args, out: StringIO.new, err: StringIO.new, input: StringIO.new,
                            env: FakeLLM.environment(url, home), limits: limits)
    end
  end

  def last_verdict(entries)
    entries.reverse.find { |entry| entry["customType"] == "tlruby.verdict" }.fetch("data")
  end

  def lab_judge(url, home, project, seconds: TLRuby::Agent::Judge::SECONDS)
    kernel = TLRuby::Kernel.new
    begin
      kernel.load(TLRuby::LLM::ClientPlugin.new({ "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }))
      session = TLRuby::Session::Store.memory(cwd: project)
      config = TLRuby::Config.load(home: home, cwd: project, env: {}, project: false)
      judge = TLRuby::Agent::Judge.new(config: config, kernel: kernel, session: session, model: "lab/local",
                                       notice: ->(_text) {}, seconds: seconds)
      yield judge, kernel, session, config
    ensure
      kernel.plugins.reverse_each { |name| kernel.unload(name) }
    end
  end

  # The native loop with the bash tool behind a policy that asks the judge.
  def with_judge(*replies, limits:)
    with_lab(*replies) do |home, project, url, server|
      lab_judge(url, home, project) do |judge, kernel, session, config|
        policy = TLRuby::Tools::Policy.new(cwd: project, folder: config.folder, session_id: session.id, judge: judge)
        kernel.load(TLRuby::CLI::ChosenTools.new(["bash"], policy: policy))
        kernel.load(TLRuby::Tools::Bash::Plugin.new(cwd: project))
        agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"),
                                        model: MODEL, controller: TLRuby::Agent::Controller.new(limits: limits))
        yield agent, session, project, server
      end
    end
  end

  def estimate(text)
    require "tlruby/usage"
    TLRuby::Usage.estimate_text(text)
  end

  def with_loop(*replies)
    FakeLLM.run(*replies) do |url, server|
      kernel = TLRuby::Kernel.new
      begin
        env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
        [TLRuby::LLM::ClientPlugin.new(env),
         TLRuby::Tools::Pipeline::Plugin.new].each { |plugin| kernel.load(plugin) }
        yield TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"), model: MODEL),
              server
      ensure
        kernel.plugins.reverse_each { |name| kernel.unload(name) }
      end
    end
  end

  def user(text) = TLRuby::LLM::UserMessage.new(content: text)
end
