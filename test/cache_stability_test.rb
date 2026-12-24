# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tlruby"
require "tlruby/llm/anthropic"
require "tlruby/session/store"
require "support/fake_llm"
require "support/session_files"

class CacheStabilityTest < Minitest::Test
  include SessionFiles

  def test_a_request_after_the_date_changed_starts_with_the_same_bytes
    require "tlruby/agent/loop"
    FakeLLM.run(says("하나"), says("둘")) do |url, server|
      with_loop(url) do |agent|
        agent.run([user("첫 질문")])
        tomorrow { agent.run([user("다음 날 질문")]) }
      end

      before, after = server.requests
      assert_same_start(before, after)
      refute_includes after.body, (Time.now + 86_400).strftime("%Y-%m-%d")
    end
  end

  def test_a_resumed_session_sends_the_same_bytes_as_before
    thinking = FakeLLM.reply([FakeLLM.message_start,
                              *FakeLLM.block(0, { type: "thinking", thinking: "", signature: "" },
                                             { type: "thinking_delta", thinking: "생각 중" },
                                             { type: "signature_delta", signature: "sig==" }),
                              *FakeLLM.text_block(1, "살펴보겠습니다"),
                              *FakeLLM.block(2, { type: "tool_use", id: "t1", name: "read", input: {} },
                                             { type: "input_json_delta",
                                               partial_json: '{"path":"없는 파일","limit":2.0,"offset":1}' }),
                              *FakeLLM.message_end("tool_use")])
    with_home(thinking, says("끝"), says("또 끝")) do |url, home, server|
      assert_equal "", tlruby(url, home, "-p", "읽어 줘", chdir: home)[1]
      out, err, status = tlruby(url, home, "-p", "다시", "--session", session_files(home).fetch(0), chdir: home)

      assert_equal ["또 끝\n", "", 0], [out, err, status.exitstatus], "nothing changed, so nothing is told"
      assert_same_start(server.requests[1], server.requests[2])
    end
  end

  def test_the_first_request_after_a_model_change_says_why
    with_home(says("하나"), says("둘"), says("셋")) do |url, home, _server|
      tlruby(url, home, "-p", "go", chdir: home)
      path = session_files(home).fetch(0)
      again = ["--model", "claude-sonnet-5-5", "--session", path]

      out, err, = tlruby(url, home, "-p", "바꿔", *again, chdir: home)
      assert_equal ["둘\n", "Prompt cache: the model changed from claude-opus-5-5 to claude-sonnet-5-5, so this " \
                            "request cannot reuse the cache.\n"], [out, err]
      out, err, = tlruby(url, home, "-p", "계속", *again, chdir: home)
      assert_equal ["셋\n", ""], [out, err], "it is told once"
    end
  end

  def test_from_the_second_request_the_start_is_reused
    replies = [calls(["t1", "ls", {}]), calls(["t2", "ls", { path: "." }]), says("끝")]
    with_home(*replies) do |url, home, server|
      assert tlruby(url, home, "-p", "go", chdir: home).last.success?

      assert_equal 3, server.requests.size
      server.requests.each_cons(2) do |before, after|
        assert_same_start(before, after)
        # What was marked for the cache is sent again, so it can be read back.
        marked = plain(before.json["messages"]).last
        assert_equal marked, plain(after.json["messages"])[before.json["messages"].size - 1]
        assert_equal({ "type" => "ephemeral" }, after.json["messages"].last["content"].last["cache_control"])
      end
    end
  end

  def test_a_broken_cache_is_explained
    guard = guard()
    base = payload(tools: [tool("read")], system: "rules", messages: [said("hi")])

    assert_nil guard.sent(base)
    assert_nil guard.sent(base.merge(messages: [said("hi"), said("more")]))
    assert_equal "Prompt cache: the tool list changed (added bash), so this request cannot reuse the cache.",
                 guard.sent(base.merge(tools: [tool("read"), tool("bash")]))
    assert_equal "Prompt cache: the system prompt changed, so this request cannot reuse the cache.",
                 guard.sent(base.merge(tools: [tool("read"), tool("bash")], system: [{ type: "text", text: "new" }]))
    changed = guard.sent(base.merge(tools: [tool("read"), tool("bash")], system: [{ type: "text", text: "new" }],
                                    messages: [said("HI")]))
    assert_equal "Prompt cache: earlier messages changed, so this request cannot reuse the cache.", changed
  end

  def test_an_unexpected_cache_miss_is_told_once
    now = 0.0
    guard = guard(clock: -> { now })
    base = payload(tools: [], system: "rules", messages: [said("hi")])

    guard.sent(base)
    assert_nil guard.answered(usage(input: 100, cache_write: 5000)), "the first answer has nothing to compare with"
    guard.sent(base)
    assert_nil guard.answered(usage(input: 100, cache_read: 5000))
    guard.sent(base)
    assert_nil guard.answered(usage(input: 1000, cache_read: 4100)), "a miss this small is noise"
    guard.sent(base)
    assert_equal "Prompt cache: the provider read 0 of about 5100 cached tokens although the start of the " \
                 "request did not change.", guard.answered(usage(input: 5100))
    guard.sent(base)
    guard.answered(usage(input: 100, cache_read: 5000))
    guard.sent(base)
    assert_nil guard.answered(usage(input: 5100)), "it is told once"
  end

  def test_a_miss_after_a_long_pause_is_explained_by_the_pause
    now = 0.0
    guard = guard(clock: -> { now })
    base = payload(tools: [], system: "rules", messages: [said("hi")])

    guard.sent(base)
    guard.answered(usage(input: 100, cache_read: 5000))
    now = 600.0
    guard.sent(base)
    assert_equal "Prompt cache: the provider read 0 of about 5100 cached tokens; it had been idle for 10 minutes, " \
                 "longer than the cache lasts.", guard.answered(usage(input: 5100))
  end

  def test_a_provider_that_never_reports_a_cache_is_not_nagged_about
    guard = guard()
    base = payload(tools: [], system: nil, messages: [said("hi")])

    3.times do
      guard.sent(base)
      assert_nil guard.answered(usage(input: 9000))
    end
  end

  private

  def assert_same_start(before, after)
    first = before.json
    second = after.json
    # The model, the tools and the system prompt, byte for byte.
    %w[model tools system].each do |part|
      assert_equal JSON.generate(first[part]), JSON.generate(second[part]), part
    end
    # Every message sent before, the moving cache marker aside.
    sent = plain(first["messages"])
    assert_equal JSON.generate(sent), JSON.generate(plain(second["messages"]).first(sent.size))
    assert_operator second["messages"].size, :>, sent.size
  end

  # Messages without the cache markers, a text written as one string or one block alike.
  def plain(messages)
    messages.map do |message|
      content = message["content"]
      content = [{ "type" => "text", "text" => content }] if content.is_a?(String)
      message.merge("content" => content.map { |block| block.except("cache_control") })
    end
  end

  # Moves the clock a day on while the block runs.
  def tomorrow
    real = Time.method(:now)
    Time.singleton_class.send(:define_method, :now) { |*| real.call + 86_400 }
    yield
  ensure
    Time.singleton_class.send(:define_method, :now, real)
  end

  def with_loop(url)
    kernel = TLRuby::Kernel.new
    env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
    [TLRuby::LLM::Anthropic::Plugin.new(env),
     TLRuby::Tools::Pipeline::Plugin.new].each { |plugin| kernel.load(plugin) }
    yield TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"),
                                  model: "claude-opus-5-5")
  ensure
    kernel&.plugins&.reverse_each { |name| kernel.unload(name) }
  end

  def with_home(*replies)
    FakeLLM.run(*replies) do |url, server|
      Dir.mktmpdir { |home| yield url, home, server }
    end
  end

  def guard(**settings)
    require "tlruby/llm/prefix_guard"
    TLRuby::LLM::PrefixGuard.new(**settings)
  end

  def payload(tools:, system:, messages:) = { model: "m", tools: tools, system: system, messages: messages }

  def tool(name) = { name: name, description: name, input_schema: {} }

  def said(text) = { role: "user", content: text }

  def usage(input: 0, cache_read: 0, cache_write: 0)
    TLRuby::LLM::Usage.new.tap do |usage|
      usage.input = input
      usage.cache_read = cache_read
      usage.cache_write = cache_write
    end
  end

  def calls(*calls) = FakeLLM.reply(FakeLLM.tool_events(*calls))

  def says(text) = FakeLLM.reply(FakeLLM.text_events(text))

  def user(text) = TLRuby::LLM::UserMessage.new(content: text)
end
