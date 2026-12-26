# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tlruby"
require "tlruby/llm/plugin"
require "tlruby/agent/loop"
require "tlruby/session/store"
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

  private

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
