# frozen_string_literal: true

require "test_helper"
require "openssl"
require "stringio"
require "tlruby"
require "tlruby/llm/plugin"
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

  # The fingerprint is kept in the session: it is of the start as written, less
  # the cache marks, wherever they stand.
  def test_cache_marks_that_move_are_no_change_however_deep
    mark = { cache_control: { type: "ephemeral" } }
    asked = lambda do |marks|
      result = { type: "tool_result", tool_use_id: "t", content: [{ type: "text", text: "x" }.merge(marks)] }
      { role: "user", content: [result] }
    end
    guard = guard()

    guard.sent(payload(tools: [], system: [{ type: "text", text: "rules" }.merge(mark)], messages: [asked.call(mark)]))
    first = guard.fingerprint
    written = JSON.generate(asked.call({}))

    assert_equal OpenSSL::Digest::SHA256.hexdigest(written), first.fetch("messages")
    assert_nil guard.sent(payload(tools: [], system: [{ type: "text", text: "rules" }],
                                  messages: [asked.call({}), said("more")]))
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
    [TLRuby::LLM::ClientPlugin.new(env),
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

# The cases every protocol must meet, the first request sent being what a
# server's prompt cache is keyed on.
class CacheStabilityProtocolsTest < Minitest::Test
  include SessionFiles

  SEARCH_TOOLS = File.expand_path("support/tlruby_with_search_tools", __dir__)
  ARGUMENTS = '{"path":"없는 파일","limit":2.0,"offset":1}'
  Tool = Data.define(:name, :description, :parameters)

  def test_a_request_after_the_date_changed_starts_with_the_same_bytes_in_every_protocol
    require "tlruby/agent/loop"
    protocols.each do |api, protocol|
      FakeLLM.run(protocol[:says].call("하나"), protocol[:says].call("둘")) do |url, server|
        with_client(api, url) do |kernel|
          agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"),
                                          model: protocol[:models].first)
          agent.run([user("첫 질문")])
          tomorrow { agent.run([user("다음 날 질문")]) }
        end

        assert_same_start(*server.requests, api)
        refute_includes server.requests.last.body, (Time.now + 86_400).strftime("%Y-%m-%d"), api
      end
    end
  end

  def test_a_session_loaded_from_disk_sends_the_same_bytes_in_every_protocol
    protocols.each do |api, protocol|
      says = protocol[:says]
      with_home(protocol[:thinks], says.call("끝"), says.call("또 끝")) do |url, home, server|
        run = ->(*args) { tlruby_in(api, url, home, *args) }
        assert_equal "", run.call("-p", "읽어 줘", "--model", protocol[:references].first)[1], api
        out, err, status = run.call("-p", "다시", "--session", session_files(home).fetch(0))

        assert_equal ["또 끝\n", "", 0], [out, err, status.exitstatus], "#{api}: nothing changed, so nothing is told"
        assert_same_start(server.requests[1], server.requests[2], api)
      end
    end
  end

  def test_every_protocol_sends_a_stable_session_cache_key_across_turns_and_resume
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-proxy-session"
    protocols.each do |api, protocol|
      says = protocol[:says]
      with_home(protocol[:thinks], says.call("끝"), says.call("또 끝")) do |url, home, server|
        run = ->(*args) { tlruby_in(api, url, home, *args) }
        assert_equal "", run.call("-p", "읽어 줘", "--model", protocol[:references].first)[1], api
        _, err, status = run.call("-p", "다시", "--session", session_files(home).fetch(0))
        assert_equal ["", 0], [err, status.exitstatus], api
        assert_equal 3, server.requests.size, api

        session_headers = server.requests.map { |req| req.headers["x-proxy-session"] }
        refute_empty session_headers.first.to_s, "#{api}: expected x-proxy-session on loopback"
        assert_equal [session_headers.first] * 3, session_headers, "#{api}: session header must stay stable across turns and resume"

        if api == "anthropic-messages"
          keys = server.requests.map { |req| req.json.dig("metadata", "user_id") }
          assert_equal [session_headers.first] * 3, keys, "#{api}: metadata.user_id must stay stable"
          server.requests.each do |req|
            refute req.json.key?("prompt_cache_key"), "#{api}: Anthropic must not send top-level prompt_cache_key"
          end
        else
          keys = server.requests.map { |req| req.json["prompt_cache_key"] }
          assert_equal [session_headers.first] * 3, keys, "#{api}: prompt_cache_key must stay stable across turns and resume"
        end
      end
    end
  ensure
    prev.nil? ? ENV.delete("TLRUBY_PROXY_SESSION_HEADER") : ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev
  end

  def test_the_first_request_after_a_model_change_says_why_in_every_protocol
    protocols.each do |api, protocol|
      says = protocol[:says]
      before, after = protocol[:models]
      with_home(says.call("하나"), says.call("둘"), says.call("셋")) do |url, home, _server|
        tlruby_in(api, url, home, "-p", "go", "--model", protocol[:references].first)
        again = ["--model", protocol[:references].last, "--session", session_files(home).fetch(0)]

        out, err, = tlruby_in(api, url, home, "-p", "바꿔", *again)
        assert_equal ["둘\n", "Prompt cache: the model changed from #{before} to #{after}, so this request cannot " \
                              "reuse the cache.\n"], [out, err], api
        out, err, = tlruby_in(api, url, home, "-p", "계속", *again)
        assert_equal ["셋\n", ""], [out, err], "#{api}: it is told once"
      end
    end
  end

  def test_a_changed_tool_list_is_named_in_every_protocol
    protocols.each do |api, protocol|
      says = protocol[:says]
      with_home(says.call("하나"), says.call("둘")) do |url, home, _server|
        tlruby_in(api, url, home, "-p", "go", "--model", protocol[:references].first)
        out, err, = tlruby_in(api, url, home, "-p", "바꿔", "--session", session_files(home).fetch(0),
                              command: SEARCH_TOOLS)

        assert_equal ["둘\n", "Prompt cache: the tool list changed (added find, grep, ls; removed ask, bash, edit, " \
                              "ptc, read, subagent, timer, todo, write), so this request cannot reuse the cache.\n"], [out, err], api
      end
    end
  end

  # What the guard reads of the body a client hands it just before sending.
  def test_the_guard_finds_the_system_part_the_tools_and_the_messages_of_every_protocol
    require "tlruby/llm/prefix_guard"
    read, bash = %w[read bash].map { |name| Tool.new(name: name, description: name, parameters: {}) }
    asked = [["rules", [read], "hi"], ["rules", [read], "hi"], ["rules", [read, bash], "hi"],
             ["new rules", [read, bash], "hi"], ["new rules", [read, bash], "HI"]]
    protocols.each do |api, protocol|
      FakeLLM.run(protocol[:says].call("ok")) do |url, _server|
        with_client(api, url) do |kernel|
          guard = TLRuby::LLM::PrefixGuard.new
          told = asked.map do |system, tools, text|
            notice = nil #: String?
            kernel.service("llm").stream(TLRuby::LLM::Request.new(
              model: protocol[:models].first, messages: [user(text)], system_prompt: system, tools: tools,
              on_payload: ->(payload) { notice = guard.sent(payload) }
            ))
            notice&.delete_prefix("Prompt cache: ")&.delete_suffix(", so this request cannot reuse the cache.")
          end

          assert_equal [nil, nil, "the tool list changed (added bash)", "the system prompt changed",
                        "earlier messages changed"], told, api
        end
      end
    end
  end

  private

  def protocols
    anthropic = { references: ["anthropic/claude-opus-5-5", "anthropic/claude-sonnet-5-5"],
                  models: ["claude-opus-5-5", "claude-sonnet-5-5"],
                  says: ->(text) { FakeLLM.reply(FakeLLM.text_events(text)) }, thinks: anthropic_thinks }
    openai = { references: ["openai/gpt-test", "openai/gpt-other"], models: ["gpt-test", "gpt-other"] }
    { "anthropic-messages" => anthropic,
      "openai-responses" => openai.merge(
        says: ->(text) { FakeLLM.response(FakeLLM.message_item(0, text)) }, thinks: responses_thinks
      ),
      "openai-completions" => openai.merge(
        says: ->(text) { FakeLLM.completion(FakeLLM.completion_text(text)) }, thinks: completions_thinks
      ) }
  end

  def anthropic_thinks
    FakeLLM.reply([FakeLLM.message_start,
                   *FakeLLM.block(0, { type: "thinking", thinking: "", signature: "" },
                                  { type: "thinking_delta", thinking: "생각 중" },
                                  { type: "signature_delta", signature: "sig==" }),
                   *FakeLLM.text_block(1, "살펴보겠습니다"),
                   *FakeLLM.block(2, { type: "tool_use", id: "t1", name: "read", input: {} },
                                  { type: "input_json_delta", partial_json: ARGUMENTS }),
                   *FakeLLM.message_end("tool_use")])
  end

  def responses_thinks
    reasoning = { type: "reasoning", id: "rs_1", summary: [{ type: "summary_text", text: "생각 중" }],
                  encrypted_content: "ENC" }
    FakeLLM.response([{ type: "response.output_item.added", output_index: 0, item: reasoning },
                      { type: "response.output_item.done", output_index: 0, item: reasoning }],
                     FakeLLM.message_item(1, "살펴보겠습니다", phase: "commentary"),
                     FakeLLM.call_item(2, "t1", "read", ARGUMENTS))
  end

  def completions_thinks
    call = { index: 0, id: "t1", function: { name: "read", arguments: ARGUMENTS } }
    FakeLLM.completion([FakeLLM.chunk({ reasoning_content: "생각 중" }), FakeLLM.chunk({ content: "살펴보겠습니다" }),
                        FakeLLM.chunk({ tool_calls: [call] }), FakeLLM.chunk({}, finish: "tool_calls")])
  end

  def settings(api, url)
    return {} if api == "anthropic-messages"

    { "OPENAI_API_KEY" => "test-openai-key", "OPENAI_BASE_URL" => url, "OPENAI_API" => api }
  end

  def with_client(api, url)
    require "tlruby/tools/pipeline"
    require "tlruby/llm/plugin"
    env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }.merge(settings(api, url))
    provider = api == "anthropic-messages" ? "anthropic" : "openai"
    kernel = TLRuby::Kernel.new
    [TLRuby::LLM::ClientPlugin.new(env, provider: provider), TLRuby::Tools::Pipeline::Plugin.new].each { |each| kernel.load(each) }
    yield kernel
  ensure
    kernel&.plugins&.reverse_each { |name| kernel.unload(name) }
  end

  def with_home(*replies)
    FakeLLM.run(*replies) do |url, server|
      Dir.mktmpdir { |home| yield url, home, server }
    end
  end

  def tlruby_in(api, url, home, *args, command: FakeLLM::EXE)
    out, err, status = FakeLLM.tlruby(url, *args, env: settings(api, url), home: home, command: command, chdir: home)
    [out, FakeLLM.but_unlisted(err), status]
  end

  # Everything but the conversation is the same byte for byte, and so is every
  # message sent before, the moving cache marker aside.
  def assert_same_start(before, after, api)
    first = before.json
    second = after.json
    key = first.key?("input") ? "input" : "messages"
    assert_equal JSON.generate(first.except(key)), JSON.generate(second.except(key)), api
    sent = unmarked(first[key])
    assert_equal JSON.generate(sent), JSON.generate(unmarked(second[key]).first(sent.size)), api
    assert_operator second[key].size, :>, sent.size, api
  end

  def unmarked(messages)
    messages.map do |message|
      content = message["content"]
      content = [{ "type" => "text", "text" => content }] if content.is_a?(String)
      content ? message.merge("content" => content.map { |block| block.except("cache_control") }) : message
    end
  end

  def tomorrow
    real = Time.method(:now)
    Time.singleton_class.send(:define_method, :now) { |*| real.call + 86_400 }
    yield
  ensure
    Time.singleton_class.send(:define_method, :now, real)
  end

  def user(text) = TLRuby::LLM::UserMessage.new(content: text)
end
