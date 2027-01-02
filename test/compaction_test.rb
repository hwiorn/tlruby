# frozen_string_literal: true

# Some cases are adapted from Pi's tests (packages/coding-agent/test/
# compaction.test.ts, compaction-serialization.test.ts and
# compaction-summary-reasoning.test.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "tlruby/compaction"
require "tlruby/agent/compactor"
require "tlruby/todo"
require "tlruby/llm/anthropic"
require "tlruby/session/store"
require "support/fake_llm"
require "support/tui_session"
require "support/acp_app"

class CompactionTest < Minitest::Test
  Compaction = TLRuby::Compaction
  LLM = TLRuby::LLM
  Session = TLRuby::Session

  MODEL = "claude-opus-5-5"
  PI_SESSION = File.expand_path("fixtures/compaction/pi-session.jsonl", __dir__)
  Tool = Struct.new(:name, :description, :parameters)
  TOOLS = [Tool.new("read", "Reads a file", { "type" => "object", "properties" => { "path" => { "type" => "string" } } })].freeze
  SYSTEM_PROMPT = "You are a coding agent. Work in the project."

  # --- building sessions ---

  def user(text) = LLM::UserMessage.new(content: text)

  def said(text = nil, calls: [], stop: nil, input: 0, output: 0, thinking: nil)
    content = []
    content << LLM::Thinking.new(thinking) if thinking
    content << LLM::Text.new(text) if text
    calls.each { |id, name, arguments| content << LLM::ToolCall.new(id: id, name: name, arguments: arguments) }
    reply = LLM::AssistantMessage.new(model: MODEL, content: content, provider: "anthropic", api: "anthropic-messages",
                                      stop_reason: stop || (calls.empty? ? "stop" : "toolUse"))
    reply.usage.input = input
    reply.usage.output = output
    reply
  end

  def result(id, text, name: "read")
    LLM::ToolResultMessage.new(tool_call_id: id, tool_name: name, content: [LLM::Text.new(text)], is_error: false)
  end

  def session(*messages, store: Session::Store.memory(cwd: "/work"))
    messages.each { |message| store.append(Session::Entry.message(message)) }
    store
  end

  # Words of five characters that do not repeat, which would be taken for a
  # reply that runs in circles and left out.
  def self.words(count) = Array.new(count) { |number| format("w%03d ", number) }.join

  # A turn that reads +path+, and one that answers.
  # As long as 200 times "word ", but no answer that says one thing over and
  # over: such an answer is left out of a summary.
  FILLER = Array.new(200) { |number| format("%04d ", number * 7919 % 10_000) }.join

  def turn(number, path: "lib/file#{number}.rb", filler: FILLER)
    [user("request #{number} #{filler}"),
     said(calls: [["c#{number}", "read", { "path" => path }]]),
     result("c#{number}", "content of #{path} #{filler}"),
     said("done #{number} #{filler}")]
  end

  def long_session(turns = 4, **options) = session(*(1..turns).flat_map { |number| turn(number, **options) })

  # Keeps the last turn of +long_session+, which is about 900 tokens.
  def small_settings(keep = 600) = Compaction::Settings.new(keep_recent_tokens: keep)

  def plan(store, keep: 600, **options)
    Compaction.plan(store.branch, settings: small_settings(keep), **options)
  end

  def text_of(entry) = entry["message"] && JSON.generate(entry["message"]["content"])

  def entry(store, id) = store.entries.find { |one| one["id"] == id }

  # --- the fake model ---

  def summary_reply(text = "## Goal\nship it", stop_reason: "end_turn")
    FakeLLM.reply(FakeLLM.text_events(text, stop_reason: stop_reason))
  end

  def error_reply(status, type, message)
    FakeLLM.raw(JSON.generate({ type: "error", error: { type: type, message: message } }), status: status)
  end

  def with_provider(*replies)
    FakeLLM.run(*replies) do |url, server|
      Sync do
        http = LLM::HTTP.new
        begin
          yield LLM::Anthropic.new(api_key: "test-key", base_url: url, http: http), server
        ensure
          http.close
        end
      end
    end
  end

  def compact(plan, provider, **options)
    Compaction.run(plan, provider: provider, model: MODEL, retries: quick_retries, **options)
  end

  def quick_retries
    LLM::Retry.new(LLM::Retry::Settings.new(base_delay_ms: 1))
  end

  # Every text of a payload's messages, joined.
  def sent(payload)
    payload["messages"].flat_map { |message| blocks(message) }.filter_map { |block| block["text"] }.join("\n")
  end

  def blocks(message)
    content = message["content"]
    content.is_a?(String) ? [{ "type" => "text", "text" => content }] : content
  end

  # The role and content of every block, without the cache marks.
  def flat(payload)
    payload["messages"].flat_map do |message|
      blocks(message).map { |block| [message["role"], block.except("cache_control")] }
    end
  end

  def without_marks(value)
    case value
    when Hash then value.except("cache_control").transform_values { |one| without_marks(one) }
    when Array then value.map { |one| without_marks(one) }
    else value
    end
  end

  # --- token counts ---

  def test_estimates_korean_as_about_a_token_each
    korean = "한글로 쓴 문장입니다"
    assert_operator Compaction::Tokens.of_text(korean), :>=, korean.delete(" ").length
    assert_equal 3, Compaction::Tokens.of_text("abcdefghij")
  end

  def test_message_estimate_agrees_with_usage_estimate
    messages = [user("plain words and 한글 と かな 漢字"),
                said("answer", thinking: "생각", calls: [["a", "read", { "path" => "a.rb" }]]),
                result("a", "출력 output" * 50),
                LLM::UserMessage.new(content: [LLM::Image.new(data: "AAAA", mime_type: "image/png")])]
    messages.each do |message|
      request = LLM::Request.new(model: MODEL, messages: [message])
      assert_equal TLRuby::Usage.estimate_request(request), Compaction::Tokens.of(message)
    end
  end

  def test_context_tokens_are_reported_usage_plus_what_came_after
    store = session(user("a"), said("b", input: 1_000, output: 100), user("c" * 350))
    assert_equal 1_200, Compaction.context_tokens(store.branch)
    assert_equal 1_300, Compaction.context_tokens(store.branch, incoming: [user("d" * 350)])
  end

  def test_context_tokens_skip_failed_and_uncounted_replies
    store = session(user("a"), said("b", input: 500), user("c"), said(stop: "aborted", input: 9_000),
                    user("d"), said("e"))
    assert_operator Compaction.context_tokens(store.branch), :<, 600
  end

  def test_context_tokens_without_usage_count_the_system_prompt_and_tools
    store = session(user("a" * 35))
    assert_equal 10, Compaction.context_tokens(store.branch)
    assert_operator Compaction.context_tokens(store.branch, system_prompt: SYSTEM_PROMPT, tools: TOOLS), :>, 30
  end

  def test_usage_from_before_a_compaction_is_not_trusted
    store = session(user("a"), said("b", input: 150_000), user("c"), said("d", input: 160_000))
    kept = store.entries[2]["id"]
    store.append({ "type" => "compaction", "summary" => "short", "firstKeptEntryId" => kept, "tokensBefore" => 160_000 })
    assert_operator Compaction.context_tokens(store.branch), :<, 1_000
  end

  # --- when to compact ---

  def test_compacts_above_the_window_less_the_reserve
    settings = Compaction::Settings.new(reserve_tokens: 10_000)
    assert Compaction.due?(95_000, window: 100_000, settings: settings)
    refute Compaction.due?(90_000, window: 100_000, settings: settings)
  end

  def test_reserve_is_a_part_of_the_window
    settings = Compaction::Settings.new
    assert_equal 25_000, settings.reserve(200_000)
    assert_equal 125_000, settings.reserve(1_000_000)
    assert Compaction.due?(175_001, window: 200_000)
    refute Compaction.due?(175_000, window: 200_000)
    assert Compaction.due?(875_001, window: 1_000_000)
    refute Compaction.due?(875_000, window: 1_000_000)
  end

  def test_small_window
    settings = Compaction::Settings.new
    assert_equal 1_000, settings.reserve(8_000)
    assert_equal 2_000, settings.keep_recent(8_000)
    refute Compaction.due?(7_000, window: 8_000)
    assert Compaction.due?(7_001, window: 8_000)
    # A reserve set for a large window cannot take the whole of a small one.
    big = Compaction::Settings.new(reserve_tokens: 16_384, keep_recent_tokens: 20_000)
    assert_equal 4_000, big.reserve(8_000)
    assert_equal 2_000, big.keep_recent(8_000)

    store = long_session(8, filler: CompactionTest.words(400))
    made = Compaction.plan(store.branch, window: 8_000)
    refute_nil made
    assert_operator made.kept.sum { |message| Compaction::Tokens.of(message) }, :<, 4_000
  end

  def test_unknown_window
    refute Compaction.due?(10_000_000, window: nil)
    refute Compaction.due?(10_000_000, window: 0)
    settings = Compaction::Settings.new
    assert_equal 20_000, settings.keep_recent(nil)
    assert_equal 16_384, settings.reserve(nil)

    policy = Compaction::Policy.new(window: nil)
    assert_equal :none, policy.check(said("ok", input: 10_000_000), tokens: 10_000_000)
    overflow = said(stop: "error")
    overflow.error_message = "prompt is too long: 210000 tokens > 200000 maximum"
    assert_equal :retry, policy.check(overflow, tokens: 0)

    refute_nil plan(long_session, window: nil)
  end

  def test_automatic_compaction_turned_off
    settings = Compaction::Settings.new(enabled: false, keep_recent_tokens: 600)
    refute Compaction.due?(199_999, window: 200_000, settings: settings)
    policy = Compaction::Policy.new(settings: settings, window: 200_000)
    assert_equal :none, policy.check(said("ok"), tokens: 199_999)
    overflow = said(stop: "error")
    overflow.error_message = "prompt is too long"
    assert_equal :none, policy.check(overflow, tokens: 199_999)
    refute_nil Compaction.plan(long_session.branch, settings: settings), "asking by hand still works"
  end

  # --- where to cut ---

  def test_nothing_to_summarize_in_a_short_conversation
    assert_nil Compaction.plan([])
    assert_nil Compaction.plan(session(user("hi"), said("hello", input: 10, output: 5)).branch)
    store = long_session
    store.append({ "type" => "compaction", "summary" => "s", "firstKeptEntryId" => store.entries.last["id"],
                   "tokensBefore" => 1 })
    assert_nil plan(store), "a session that ends with a compaction"
  end

  def test_keeps_the_recent_messages_and_takes_whole_turns_first
    store = long_session
    made = plan(store, keep: 600)
    assert_equal "user", entry(store, made.first_kept_id)["message"]["role"]
    assert_includes text_of(entry(store, made.first_kept_id)), "request 4"
    assert_equal 12, made.history.size
    assert_empty made.turn_prefix
  end

  def test_splits_a_turn_that_is_larger_than_what_is_kept
    store = session(*turn(1), user("request 2"), said(calls: [["a", "read", { "path" => "a.rb" }]]),
                    result("a", "x" * 4_000), said("the end " * 100))
    made = plan(store, keep: 100)
    assert_equal "assistant", entry(store, made.first_kept_id)["message"]["role"]
    assert_equal 4, made.history.size
    assert_equal 3, made.turn_prefix.size
  end

  def test_never_cuts_between_a_tool_call_and_its_result
    calls = [["a", "read", { "path" => "a.rb" }], ["b", "read", { "path" => "b.rb" }]]
    store = session(*turn(1), user("read both"), said(calls: calls), result("a", "x" * 2_000),
                    result("b", "y" * 2_000), said("both read " * 50), *turn(3))
    (1..3_000).step(40) do |keep|
      made = plan(store, keep: keep)
      next unless made

      first = made.kept.first
      refute_instance_of LLM::ToolResultMessage, first, "keep=#{keep}"
      called = made.kept.grep(LLM::AssistantMessage).flat_map(&:content).grep(LLM::ToolCall).map(&:id)
      answered = made.kept.grep(LLM::ToolResultMessage).map(&:tool_call_id)
      assert_empty answered - called, "keep=#{keep}"
    end
  end

  def test_does_not_cut_before_a_message_that_stands_between_a_call_and_its_result
    store = session(*turn(1), user("go"), said(calls: [["a", "read", { "path" => "a.rb" }]]))
    store.append({ "type" => "custom_message", "customType" => "note", "content" => "n" * 400, "display" => true })
    session(result("a", "x" * 400), said("ok"), store: store)
    (1..300).step(10) do |keep|
      made = plan(store, keep: keep)
      next unless made

      called = made.kept.grep(LLM::AssistantMessage).flat_map(&:content).grep(LLM::ToolCall).map(&:id)
      assert_empty made.kept.grep(LLM::ToolResultMessage).map(&:tool_call_id) - called, "keep=#{keep}"
    end
  end

  def test_falls_back_to_the_last_cut_before_oversized_trailing_tool_results
    store = session(*turn(1), user("go"), said(calls: [["a", "read", { "path" => "a.rb" }]]), result("a", "x" * 40_000))
    made = plan(store, keep: 100)
    assert_equal store.entries[-2]["id"], made.first_kept_id
  end

  def test_counts_custom_messages_toward_the_budget
    store = session(*turn(1), user("go"), said("ok"))
    store.append({ "type" => "custom_message", "customType" => "note", "content" => "n" * 4_000, "display" => true })
    assert_equal store.entries.last["id"], plan(store, keep: 500).first_kept_id
  end

  def test_keeps_an_omitted_attempt_out_of_the_summary_and_the_cut_after_it
    store = session(*turn(1), user("go " * 500), said(stop: "error"))
    store.omit_failed_reply
    made = plan(store, keep: 100)
    refute_nil made
    failed = store.entries[-2]["id"]
    assert_equal failed, made.first_kept_id
    assert_empty made.kept
    assert_equal ["UserMessage"], made.turn_prefix.map { |message| message.class.name.split("::").last }
  end

  def test_a_second_compaction_starts_at_what_the_first_kept
    store = long_session
    first = plan(store)
    store.append({ "type" => "compaction", "summary" => "FIRST SUMMARY", "firstKeptEntryId" => first.first_kept_id,
                   "tokensBefore" => first.tokens_before,
                   "details" => { "readFiles" => ["old.rb"], "modifiedFiles" => ["changed.rb"] } })
    assert_nil plan(store, keep: 100_000), "the kept messages still fit"
    session(*turn(5), *turn(6), store: store)
    made = plan(store)
    assert_equal "FIRST SUMMARY", made.previous_summary
    history = made.history.map { |message| message.content.to_s + message.content.inspect }.join
    refute_includes made.history.first.content.to_s, "FIRST SUMMARY"
    assert_includes made.history.first.content.to_s, "request 4"
    refute_includes history, "FIRST SUMMARY"
    assert_includes made.read_files, "old.rb"
    assert_includes made.modified_files, "changed.rb"
  end

  def test_lists_files_read_and_changed_including_nested_calls
    nested = { "calls" => [{ "name" => "write", "arguments" => { "path" => "made.rb" } },
                           { "name" => "read", "arguments" => { "path" => "seen.rb" } }] }
    store = session(user("go"), said(calls: [["a", "read", { "path" => "a.rb" }], ["b", "edit", { "path" => "b.rb" }],
                                              ["c", "read", { "path" => "b.rb" }], ["d", "bash", { "path" => "z" }]]))
    store.append({ "type" => "message", "message" => result("a", "ok").to_h.merge(nestedCalls: nested) })
    session(result("b", "ok"), result("c", "ok"), result("d", "ok"), said("done"), *turn(2), store: store)
    made = plan(store, keep: 800)
    assert_equal ["a.rb", "seen.rb"], made.read_files
    assert_equal ["b.rb", "made.rb"], made.modified_files
  end

  def test_ignores_file_lists_of_a_hook_and_malformed_ones
    [{ "fromHook" => true, "details" => { "readFiles" => ["hook.rb"] } },
     { "details" => { "readFiles" => "hook.rb", "modifiedFiles" => [7] } },
     { "details" => "hook.rb" }].each do |extra|
      store = long_session
      first = plan(store)
      store.append({ "type" => "compaction", "summary" => "s", "firstKeptEntryId" => first.first_kept_id,
                     "tokensBefore" => 1 }.merge(extra))
      session(*turn(5), *turn(6), store: store)
      made = plan(store)
      refute_includes made.read_files, "hook.rb"
      refute_includes made.modified_files, 7
    end
  end

  def test_finds_the_cut_in_2000_messages_within_100ms_of_cpu
    script = File.join(__dir__, "support", "compaction_times.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", script, chdir: File.expand_path("..", __dir__))
    assert_predicate status, :success?, err

    times = JSON.parse(out).fetch("times")
    assert_equal 2, times.size
    times.each { |spent| assert_operator spent, :<=, 100.0 }
  end

  # --- what is sent ---

  def test_writes_the_conversation_as_text_for_the_separate_request
    store = session(user("u" * 3_000), said("a" * 3_000, thinking: "SECRET-THOUGHT",
                                                        calls: [["c", "read", { "path" => "a.rb", "limit" => 2 }]]),
                    result("c", "r" * 5_000), said("short"), *turn(2))
    with_provider(summary_reply) do |provider, server|
      compact(plan(store, keep: 800), provider)
      text = sent(server.requests.first.json)
      assert_includes text, "<conversation>\n[User]: #{"u" * 3_000}\n\n[Assistant]: #{"a" * 3_000}\n\n"
      assert_includes text, "[Assistant tool calls]: read(path=\"a.rb\", limit=2)"
      assert_includes text, "[Tool result]: #{"r" * 2_000}\n\n[... 3000 more characters truncated]"
      refute_includes text, "SECRET-THOUGHT"
      assert_includes text, "Use this EXACT format:\n\n## Goal"
      assert_includes server.requests.first.json["system"].to_s, "context summarization assistant"
      refute server.requests.first.json.key?("tools")
    end
  end

  def test_instructions_are_added_to_the_summary_request
    store = long_session
    with_provider(summary_reply) do |provider, server|
      done = compact(plan(store), provider, instructions: "keep the API names")
      assert_equal :compacted, done.status
      assert_includes sent(server.requests.first.json), "Additional focus: keep the API names"
      done = compact(plan(store), provider, instructions: "keep the API names",
                                            prefix: Compaction::Prefix.new(system_prompt: SYSTEM_PROMPT, tools: TOOLS))
      assert_equal :prefix, done.route
      assert_includes sent(server.requests.last.json), "Additional focus: keep the API names"
    end
  end

  def test_puts_the_remaining_work_into_the_request
    store = long_session
    with_provider(summary_reply) do |provider, server|
      compact(plan(store), provider, queued: ["then run the tests"])
      text = sent(server.requests.first.json)
      assert_includes text, "<remaining-work>"
      assert_includes text, "request 4"
      assert_includes text, "- then run the tests"
    end
  end

  def test_the_prefix_request_repeats_the_start_of_the_running_one
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-proxy-session"
    store = long_session
    with_provider(summary_reply("first"), summary_reply) do |provider, server|
      provider.stream(LLM::Request.new(model: MODEL, system_prompt: SYSTEM_PROMPT, tools: TOOLS,
                                       messages: store.messages, prompt_cache_key: store.id)) { nil }
      done = compact(plan(store), provider,
                     prefix: Compaction::Prefix.new(system_prompt: SYSTEM_PROMPT, tools: TOOLS,
                                                    prompt_cache_key: store.id))
      running, asked = server.requests.map(&:json)
      assert_equal :prefix, done.route
      assert_equal without_marks(running["system"]), without_marks(asked["system"])
      assert_equal without_marks(running["tools"]), without_marks(asked["tools"])
      assert_equal running["model"], asked["model"]
      assert_equal({ "user_id" => store.id }, asked["metadata"])
      assert_equal store.id, server.requests.last.headers["x-proxy-session"]
      assert_equal flat(running), flat(asked).first(flat(running).size)
      added = flat(asked).drop(flat(running).size).map { |_, block| block["text"] }.join
      assert_includes added, "Do not call any tools"
      assert_includes added, "request 4", "it quotes where the kept messages begin"
      refute_includes added, "content of lib/file1.rb"
    end
  ensure
    prev.nil? ? ENV.delete("TLRUBY_PROXY_SESSION_HEADER") : ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev
  end

  def test_compactor_forwards_session_id_as_prompt_cache_key_during_warm_compaction
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-proxy-session"
    store = long_session
    with_provider(summary_reply) do |provider, server|
      last_assistant = store.branch.reverse_each.find { |e| e.dig("message", "role") == "assistant" }
      model = last_assistant.dig("message", "model")
      compactor = TLRuby::Agent::Compactor.new(session: store, now: -> { Time.iso8601(last_assistant["timestamp"]) })
      ctx = TLRuby::Agent::Compactor::Context.new(
        client: provider, model: model, system_prompt: SYSTEM_PROMPT, tools: TOOLS,
        thinking: nil, spec: nil, window: 200_000, retries: LLM::Retry.new, open: ""
      )
      result = compactor.send(:ask, plan(store), ctx, TLRuby::Agent::Cancel.new, nil, []) { |*_retry| nil }

      assert_equal :compacted, result.status
      assert_equal :prefix, result.route
      assert_equal({ "user_id" => store.id }, server.requests.last.json["metadata"])
      assert_equal store.id, server.requests.last.headers["x-proxy-session"]
    end
  ensure
    prev.nil? ? ENV.delete("TLRUBY_PROXY_SESSION_HEADER") : ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev
  end

  def test_asks_separately_when_the_conversation_does_not_fit_the_window
    store = long_session
    prefix = Compaction::Prefix.new(system_prompt: SYSTEM_PROMPT, tools: TOOLS)
    with_provider(summary_reply) do |provider, server|
      done = compact(plan(store, window: 5_000), provider, prefix: prefix)
      assert_equal :transcript, done.route
      assert_equal 1, server.requests.size
      assert_operator server.requests.first.json["max_tokens"], :<=, 5_000
    end
  end

  # A budget of up to 16,384 tokens for thinking must stay below max_tokens.
  def test_leaves_room_for_the_thinking_budget
    prefix = Compaction::Prefix.new(system_prompt: SYSTEM_PROMPT, tools: TOOLS, thinking: "high")
    with_provider(summary_reply) do |provider, server|
      roomy = compact(plan(long_session, window: 100_000), provider, prefix: prefix)
      tight = compact(plan(long_session, window: 16_000), provider, prefix: prefix, thinking: "high")
      small = compact(plan(long_session, window: 100_000), provider, thinking: "high")
      assert_equal %i[prefix transcript transcript], [roomy, tight, small].map(&:route)
      asked, cramped, separate = server.requests.map(&:json)
      assert asked.key?("thinking")
      refute cramped.key?("thinking"), "no room for a budget"
      assert separate.key?("thinking")
      assert_operator asked["max_tokens"], :>, 16_384
    end
  end

  def test_asks_separately_when_the_server_finds_the_prefix_too_long
    store = long_session
    prefix = Compaction::Prefix.new(system_prompt: SYSTEM_PROMPT, tools: TOOLS)
    overflow = error_reply(400, "invalid_request_error", "prompt is too long: 210000 tokens > 200000 maximum")
    with_provider(overflow, summary_reply) do |provider, server|
      done = compact(plan(store), provider, prefix: prefix)
      assert_equal :compacted, done.status
      assert_equal :transcript, done.route
      assert_equal 2, server.requests.size
    end
  end

  def test_summarizes_a_split_turn_with_its_own_request
    store = session(*turn(1), user("request 2"), said(calls: [["a", "read", { "path" => "a.rb" }]]),
                    result("a", "x" * 4_000), said("the end " * 100))
    with_provider(summary_reply("HISTORY"), summary_reply("PREFIX")) do |provider, server|
      done = compact(plan(store, keep: 100), provider, instructions: "focus")
      assert_equal 2, server.requests.size
      second = sent(server.requests.last.json)
      assert_includes second, "# Conversation\n[User]: request 2"
      assert_includes second, "## Original Request"
      assert_includes second, "Additional focus: focus"
      assert done.entry["summary"].start_with?("HISTORY\n\n---\n\n**Turn Context (split turn):**\n\nPREFIX")
      assert_equal 24, done.usage.input
      assert_equal 10, done.usage.output
    end
  end

  def test_keeps_the_previous_summary_when_only_a_split_turn_is_new
    store = long_session(2)
    first = plan(store)
    store.append({ "type" => "compaction", "summary" => "EARLIER", "firstKeptEntryId" => first.first_kept_id,
                   "tokensBefore" => 1 })
    session(said(calls: [["a", "read", { "path" => "a.rb" }]]), result("a", "x" * 4_000), said("end " * 100),
            store: store)
    made = plan(store, keep: 100)
    assert_empty made.history
    refute_empty made.turn_prefix
    with_provider(summary_reply("PREFIX")) do |provider, server|
      done = compact(made, provider)
      assert_equal 1, server.requests.size
      assert done.entry["summary"].start_with?("EARLIER\n\n---\n\n**Turn Context (split turn):**\n\nPREFIX")
    end
  end

  def test_asks_for_the_turn_context_in_the_prefix_request_of_a_split_turn
    store = session(*turn(1), user("request 2"), said(calls: [["a", "read", { "path" => "a.rb" }]]),
                    result("a", "x" * 4_000), said("the end " * 100))
    with_provider(summary_reply) do |provider, server|
      done = compact(plan(store, keep: 100), provider,
                     prefix: Compaction::Prefix.new(system_prompt: SYSTEM_PROMPT, tools: TOOLS))
      assert_equal 1, server.requests.size
      assert_includes sent(server.requests.first.json), "**Turn Context (split turn):**"
      assert_equal :prefix, done.route
    end
  end

  # --- the result ---

  def test_returns_the_entry_in_pi_format_and_writes_nothing_itself
    store = long_session
    before = store.entries.size
    made = plan(store)
    with_provider(summary_reply("## Goal\nship it")) do |provider, _|
      done = compact(made, provider)
      assert_equal before, store.entries.size
      assert_equal "compaction", done.entry["type"]
      assert_equal made.first_kept_id, done.entry["firstKeptEntryId"]
      assert_equal made.tokens_before, done.entry["tokensBefore"]
      assert_equal({ "readFiles" => ["lib/file1.rb", "lib/file2.rb", "lib/file3.rb"], "modifiedFiles" => [] },
                   done.entry["details"])
      assert done.entry["summary"].start_with?("## Goal\nship it\n\n<read-files>\nlib/file1.rb\n")
      assert_operator done.tokens_after, :<, done.tokens_before
      store.append(done.entry)
      assert_equal 12, store.entries.last["usage"]["input"]
      first = store.messages.first.content
      assert_includes first.to_s + first.inspect, "ship it"
      assert_equal 5, store.messages.size
    end
  end

  def test_updates_the_previous_summary_when_compacted_again
    store = long_session
    with_provider(summary_reply("FIRST SUMMARY"), summary_reply("SECOND SUMMARY")) do |provider, server|
      store.append(compact(plan(store), provider).entry)
      session(*turn(5), *turn(6), store: store)
      store.append(compact(plan(store), provider).entry)
      text = sent(server.requests.last.json)
      assert_includes text, "<previous-summary>\nFIRST SUMMARY"
      assert_includes text, "NEW conversation messages to incorporate"
      assert_includes text, "request 5"
      refute_includes text, "request 2 "
      summary = store.entries.last["summary"]
      assert summary.start_with?("SECOND SUMMARY")
      assert_includes store.entries.last["details"]["readFiles"], "lib/file1.rb"
      assert_includes store.entries.last["details"]["readFiles"], "lib/file5.rb"
    end
  end

  def test_points_the_prefix_request_to_the_summary_already_there
    store = long_session
    with_provider(summary_reply("FIRST SUMMARY"), summary_reply("SECOND")) do |provider, server|
      store.append(compact(plan(store), provider).entry)
      session(*turn(5), *turn(6), store: store)
      compact(plan(store), provider, prefix: Compaction::Prefix.new(system_prompt: SYSTEM_PROMPT, tools: TOOLS))
      added = flat(server.requests.last.json).last[1]["text"]
      assert_includes added, "PRESERVE all existing information"
      refute_includes added, "FIRST SUMMARY", "the summary is in the context once"
    end
  end

  def test_continues_from_a_session_pi_compacted
    ScreenFolder.make do |folder|
      path = File.join(folder, "pi.jsonl")
      FileUtils.cp(PI_SESSION, path)
      store = Session::Store.open(path, cwd: "/work/project", warnings: StringIO.new)
      made = plan(store, keep: 8)
      assert made.previous_summary.start_with?("## Goal\nPI-SUMMARY")
      with_provider(summary_reply("NEXT SUMMARY")) do |provider, server|
        done = compact(made, provider)
        assert_equal :compacted, done.status
        text = sent(server.requests.first.json)
        assert_includes text, "PI-SUMMARY"
        assert_includes text, "Now add a test for it"
        refute_includes text, "Fix the parser in lib/parser.rb\n\n[Assistant"
        assert_includes done.entry["details"]["readFiles"], "lib/parser.rb"
        assert_includes done.entry["details"]["modifiedFiles"], "lib/lexer.rb"
        assert_includes done.entry["details"]["modifiedFiles"], "test/parser_test.rb"
        store.append(done.entry)
      end
      store.close
      reopened = Session::Store.open(path, cwd: "/work/project", warnings: StringIO.new)
      assert_equal "compaction", reopened.entries.last["type"]
      assert_includes reopened.messages.first.content.inspect, "NEXT SUMMARY"
    end
  end

  # --- failures and cancellation ---

  def saved_session(folder)
    store = Session::Store.create(folder, cwd: "/work", warnings: StringIO.new)
    session(*(1..4).flat_map { |number| turn(number) }, store: store)
    store
  end

  def file_of(folder) = File.read(Dir[File.join(folder, "*.jsonl")].first)

  def test_a_failed_summary_request_keeps_the_conversation_and_says_why
    failures = {
      error_reply(400, "invalid_request_error", "no such model") => "no such model",
      summary_reply("half a sum", stop_reason: "max_tokens") => "token cap",
      summary_reply("  \n") => "empty",
      FakeLLM.reply(FakeLLM.tool_events(["t", "read", { "path" => "a.rb" }])) => "call a tool",
      FakeLLM.reply([FakeLLM.message_start], finish: :sever) => "Summarization failed"
    }
    ScreenFolder.make do |folder|
      store = saved_session(folder)
      before = file_of(folder)
      failures.each do |reply, reason|
        with_provider(reply) do |provider, _|
          done = compact(plan(store), provider)
          assert_equal :failed, done.status, reason
          assert_includes done.error, reason
          assert_nil done.entry
        end
      end
      assert_equal before, file_of(folder)
    end
  end

  def test_a_failed_turn_prefix_request_fails_the_whole_summary
    store = session(*turn(1), user("request 2"), said(calls: [["a", "read", { "path" => "a.rb" }]]),
                    result("a", "x" * 4_000), said("the end " * 100))
    with_provider(summary_reply, summary_reply("")) do |provider, _|
      done = compact(plan(store, keep: 100), provider)
      assert_equal :failed, done.status
      assert_includes done.error, "Turn prefix summarization failed"
      assert_nil done.entry
    end
  end

  def test_a_provider_that_raises_is_a_failed_summary
    broken = Object.new
    def broken.stream(_request) = raise(IOError, "socket gone")
    def broken.blank(model) = LLM::AssistantMessage.new(model: model)
    done = compact(plan(long_session), broken)
    assert_equal :failed, done.status
    assert_includes done.error, "socket gone"
  end

  def test_retries_a_passing_error
    with_provider(error_reply(529, "overloaded_error", "Overloaded"), summary_reply) do |provider, server|
      done = compact(plan(long_session), provider)
      assert_equal :compacted, done.status
      assert_operator server.requests.size, :>=, 2
    end
  end

  def test_a_cancelled_summary_leaves_the_conversation_as_it_was
    ScreenFolder.make do |folder|
      store = saved_session(folder)
      before = file_of(folder)
      with_provider(FakeLLM.reply([FakeLLM.message_start], finish: :hang)) do |provider, server|
        signal = TLRuby::Agent::Cancel.new
        running = Async { compact(plan(store), provider, signal: signal) }
        sleep(0.01) until server.requests.size == 1
        sleep(patient(0.05))
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        signal.abort!
        done = running.wait
        assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.1)
        assert_equal :cancelled, done.status
        assert_nil done.entry
      end
      assert_equal before, file_of(folder)
    end
  end

  def test_a_summary_cancelled_before_it_starts_sends_nothing
    signal = TLRuby::Agent::Cancel.new
    signal.abort!
    with_provider(summary_reply) do |provider, server|
      assert_equal :cancelled, compact(plan(long_session), provider, signal: signal).status
      assert_empty server.requests
    end
  end

  def test_cancels_the_wait_before_a_retry
    signal = TLRuby::Agent::Cancel.new
    slow = LLM::Retry.new(LLM::Retry::Settings.new(base_delay_ms: 30_000))
    with_provider(error_reply(529, "overloaded_error", "Overloaded")) do |provider, _|
      running = Async { Compaction.run(plan(long_session), provider: provider, model: MODEL, signal: signal, retries: slow) }
      sleep(patient(0.3))
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      signal.abort!
      assert_equal :cancelled, running.wait.status
      assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.1)
    end
  end

  # --- going on after it ---

  def test_compacts_in_the_middle_of_tool_use_and_goes_on
    store = session(*(1..3).flat_map { |number| turn(number) }, user("go on"),
                    said(calls: [["a", "read", { "path" => "a.rb" }]], input: 190_000, output: 100),
                    result("a", "x" * 2_000))
    policy = Compaction::Policy.new(window: 200_000)
    reply = store.messages.grep(LLM::AssistantMessage).last
    assert_equal :compact, policy.check(reply, tokens: Compaction.context_tokens(store.branch))
    with_provider(summary_reply) do |provider, _|
      store.append(compact(plan(store, window: 200_000), provider).entry)
    end
    assert_instance_of LLM::ToolResultMessage, store.messages.last
    assert_equal ["a"], store.messages[-2].content.grep(LLM::ToolCall).map(&:id)
    assert Compaction.work_left?(store.branch)
    refute Compaction.due?(Compaction.context_tokens(store.branch), window: 200_000)
  end

  def test_stops_when_no_work_is_left
    store = long_session
    refute Compaction.work_left?(store.branch)
    assert Compaction.work_left?(store.branch, queued: ["next"])
    with_provider(summary_reply) do |provider, _|
      store.append(compact(plan(store), provider).entry)
    end
    refute Compaction.work_left?(store.branch)
    session(user("one more"), store: store)
    assert Compaction.work_left?(store.branch)
    refute Compaction.work_left?([])
  end

  def test_output_of_a_command_the_user_ran_is_not_work
    store = session(user("hi"), said("hello"))
    store.append({ "type" => "message", "message" => { "role" => "bashExecution", "command" => "ls", "output" => "a",
                                                      "exitCode" => 0 } })
    refute Compaction.work_left?(store.branch)
  end

  def test_an_omitted_overflow_reply_leaves_its_request_to_answer
    store = session(user("go"), said(stop: "error"))
    store.omit_failed_reply
    assert Compaction.work_left?(store.branch)
  end

  def test_an_overflow_is_retried_only_once
    policy = Compaction::Policy.new(window: 200_000)
    overflow = said(stop: "error")
    overflow.error_message = "prompt is too long: 210000 tokens > 200000 maximum"
    assert_equal :retry, policy.check(overflow, tokens: 0)
    assert_equal :give_up, policy.check(overflow, tokens: 0)
    assert_equal :give_up, policy.check(overflow, tokens: 0)
    assert_equal :none, policy.check(said("fine"), tokens: 10)
    assert_equal :retry, policy.check(overflow, tokens: 0), "a reply that went through starts anew"
  end

  def test_recognizes_the_other_ways_a_reply_runs_out_of_room
    policy = Compaction::Policy.new(window: 200_000)
    assert_equal :retry, policy.check(said("half", stop: "length", output: 10), tokens: 0, max_tokens: 64_000)
    policy.reset
    assert_equal :none, policy.check(said("full", stop: "length", output: 64_000), tokens: 0, max_tokens: 64_000)
    # The provider answered although the input was over the window.
    assert_equal :compact, policy.check(said("ok", input: 200_001), tokens: 200_001)
    assert_equal :none, policy.check(said(stop: "aborted"), tokens: 199_999)
    throttled = said(stop: "error")
    throttled.error_message = "rate limit: too many tokens"
    assert_equal :none, policy.check(throttled, tokens: 0)
  end

  def test_a_session_still_opens_after_automatic_compaction_fails
    ScreenFolder.make do |folder|
      store = saved_session(folder)
      overflow = said(stop: "error")
      overflow.error_message = "prompt is too long"
      session(user("one more"), overflow, store: store)
      store.omit_failed_reply
      messages = store.messages.map(&:to_h)
      with_provider(error_reply(500, "api_error", "boom")) do |provider, _|
        done = compact(plan(store), provider)
        assert_equal :failed, done.status
        assert_nil done.entry
      end
      store.close
      reopened = Session::Store.open(Dir[File.join(folder, "*.jsonl")].first, cwd: "/work", warnings: StringIO.new)
      assert_equal JSON.parse(JSON.generate(messages.map { |one| one.except(:timestamp) })),
                   JSON.parse(JSON.generate(reopened.messages.map { |one| one.to_h.except(:timestamp) }))
      assert(reopened.entries.none? { |one| one["type"] == "compaction" })
    end
  end
end

# The summaries in the running program, against the fake server.
class CompactionWiringTest < Minitest::Test
  include TUISession

  # A window small enough for a few long messages to fill it.
  WINDOW = { "providers" => { "anthropic" => { "modelOverrides" => {
    "claude-opus-5-5" => { "contextWindow" => 40_000 }
  } } } }.freeze
  # A kept part of a few tokens, so that short conversations can be summarized.
  KEEP_LITTLE = { "compaction" => { "keepRecentTokens" => 5 } }.freeze
  LONG = ("word " * 4_000).freeze
  OVERFLOW = '{"type":"error","error":{"message":"prompt is too long: 213462 tokens > 200000 maximum"}}'
  SUMMARY_HEAD = "compacted into the following summary"

  # Yields a home with these settings and, with +window+, a small window.
  def in_home(settings = {}, window: false)
    ScreenFolder.make do |home|
      agent = File.join(home, ".tlruby/agent")
      FileUtils.mkdir_p(agent)
      File.write(File.join(agent, "settings.json"), JSON.generate(settings))
      File.write(File.join(agent, "models.json"), JSON.generate(WINDOW)) if window
      yield home
    end
  end

  # A reply that says +text+ after +tokens+ of input.
  def counted(text, tokens)
    FakeLLM.reply([FakeLLM.message_start({ input_tokens: tokens, output_tokens: 1 }), *FakeLLM.text_block(0, text),
                   *FakeLLM.message_end])
  end

  # A call of a tool after +tokens+ of input.
  def called(tokens, name, arguments)
    FakeLLM.reply([FakeLLM.message_start({ input_tokens: tokens, output_tokens: 1 }),
                   *FakeLLM.tool_block(0, "toolu_1", name, arguments), *FakeLLM.message_end("tool_use")])
  end

  def summary(text = "the summary", finish: :keep) = FakeLLM.reply(FakeLLM.text_events(text), finish: finish)

  def prompts(*names) = names.map { |name| "#{name} #{LONG}" }

  def told(request) = JSON.generate(request.json.fetch("messages"))

  # Said briefly: a whole request would fill the screen of a failed test.
  def assert_summary_sent(request)
    assert told(request).include?(SUMMARY_HEAD), "the request does not carry the summary"
  end

  def records(home)
    File.readlines(Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].first).map { |line| JSON.parse(line) }
  end

  def compactions(home) = records(home).select { |record| record["type"] == "compaction" }

  def print_run(replies, *args, home:, stdin: "")
    FakeLLM.run(*replies) do |url, server|
      out, err, status = FakeLLM.tlruby(url, "-p", *args, stdin: stdin, home: home, chdir: home)
      yield out, err, status.exitstatus, server
    end
  end

  def reopened_todos(home)
    path = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].fetch(0)
    store = TLRuby::Session::Store.open(path, cwd: home, warnings: StringIO.new)
    board = TLRuby::Todo::Board.new
    board.attach(store)
    board.list
  ensure
    store&.close
  end

  def test_committed_summary_preserves_every_open_item_beyond_the_display_cap
    [false, true].each { |mixed| check_all_summary_items(mixed) }
  end

  def check_all_summary_items(mixed)
    in_home(KEEP_LITTLE, window: true) do |home|
      items = Array.new(TLRuby::Todo::MAX_ITEMS) { |i| { text: "step-#{i + 1}-keep", status: "pending" } }
      if mixed
        items[94][:status] = "completed"
        items[95][:status] = "cancelled"
      end
      replies = [called(37_000, "todo", { items: items }), summary("All tasks are done."), says("Continue?")]
      print_run(replies, *prompts("work"), home: home) do |_out, err, status, server|
        assert_equal [0, 3], [status, server.requests.size], err
        list = reopened_todos(home)
        assert_equal items.map { |item| item.values_at(:text, :status) }, list.items.map { |item| [item.text, item.status] }
        expected = items.select { |item| item[:status] == "pending" }.map { |item| item[:text] }
        kept = compactions(home).fetch(0).fetch("summary")
        assert_equal expected, kept.scan(/step-\d+-keep/)
        complete = items.each_with_index.filter_map do |item, index|
          "- ##{index + 1} [pending] #{item[:text]}" if item[:status] == "pending"
        end
        assert_equal complete, kept.lines(chomp: true).grep(/^- #/)
        assert_equal (1..100).to_a, list.items.map(&:id)
        assert_includes told(server.requests.fetch(1)), "step-100-keep"
        assert_includes told(server.requests.fetch(2)), "step-31-keep"
        after = err[/→ (\d+) tokens/, 1]
        refute_nil after, err
        assert_operator after.to_i, :>=, TLRuby::Usage.estimate_text(kept)
      end
    end
  end

  def test_compaction_respects_pauses_and_coalesces_ready_work
    [true, false].each do |paused|
      in_home(KEEP_LITTLE, window: true) do |home|
        arguments = { items: [{ text: "check task", status: "pending" }] }
        arguments[:paused] = "wait for the user" if paused
        replies = [called(37_000, "todo", arguments), summary("Resume immediately; a timer is due."), says("Stopped.")]
        unless paused
          replies << called(400, "todo", { items: [{ text: "check task", status: "completed" }] })
          replies << says("Finished.")
        end
        print_run(replies, *prompts("work"), home: home) do |_out, err, status, server|
          assert_equal [0, replies.size], [status, server.requests.size], err
          assert_equal 1, compactions(home).size
          assert_summary_sent server.requests.fetch(2)
          list = reopened_todos(home)
          if paused
            assert_equal "wait for the user", list.paused
            assert_includes compactions(home).first.fetch("summary"), "The list is paused"
          else
            assert_empty list.open
            assert_equal 1, told(server.requests.fetch(3)).scan("The to-do list is not finished").size
          end
        end
      end
    end
  end

  def test_failed_compaction_preserves_the_new_session_state
    in_home(KEEP_LITTLE, window: true) do |home|
      cut = FakeLLM.reply(FakeLLM.text_events("do not save this", stop_reason: "max_tokens"))
      items = [{ text: "check after failure", status: "pending" }]
      replies = [called(37_000, "todo", { items: items }), cut, says("Shall I continue?")]
      print_run(replies, *prompts("work"), home: home) do |_out, err, status, server|
        assert_equal [0, 3], [status, server.requests.size], err
        assert_includes err, "Auto-compaction failed"
        assert_empty compactions(home)
        assert_equal ["check after failure"], reopened_todos(home).open.map(&:text)
        paid = records(home).select { |entry| entry["customType"] == TLRuby::Usage::SUMMARY_KIND }
        assert_equal 1, paid.size
        assert_equal [12, 5], paid.first.dig("data", "usage").values_at("input", "output")
        refute_includes told(server.requests.last), "do not save this"
      end
    end
  end

  def test_a_conversation_that_filled_the_window_is_summarized
    in_home(window: true) do |home|
      replies = [counted("one", 8_000), counted("two", 16_000), counted("three", 37_000), summary]
      print_run(replies, *prompts("first", "second", "third"), home: home) do |out, err, status, server|
        assert_equal 4, server.requests.size, "the conversation was not compacted: #{out}#{err}"
        assert_equal ["three\n", 0], [out, status], err
        assert_match(/^Summarized the conversation automatically: about \d+ → \d+ tokens$/, err)
        assert_includes compactions(home).fetch(0)["summary"], "the summary"
        assert_equal "claude-opus-5-5", compactions(home).fetch(0).dig("details", "model")
      end
    end
  end

  def test_json_mode_tells_the_summary_with_pi_s_events
    in_home(KEEP_LITTLE, window: true) do |home|
      replies = [counted("one", 8_000), counted("two", 37_000), summary]
      FakeLLM.run(*replies) do |url, _server|
        out, err, status = FakeLLM.tlruby(url, "--mode", "json", *prompts("first", "second"), home: home, chdir: home)
        events = out.lines.map { |line| JSON.parse(line) }
        start = events.find { |event| event["type"] == "compaction_start" }
        ended = events.find { |event| event["type"] == "compaction_end" }

        assert_equal 0, status.exitstatus, err
        assert_equal({ "type" => "compaction_start", "reason" => "threshold" }, start)
        assert_equal ["threshold", false, false], ended.values_at("reason", "aborted", "willRetry")
        assert_equal %w[summary firstKeptEntryId tokensBefore estimatedTokensAfter usage details],
                     ended["result"].keys
      end
    end
  end

  def test_no_summary_is_made_on_its_own_when_the_setting_is_off
    in_home({ "compaction" => { "enabled" => false } }, window: true) do |home|
      replies = [counted("one", 37_000), counted("two", 38_000)]
      print_run(replies, *prompts("first", "second"), home: home) do |out, err, status, server|
        assert_equal [2, "two\n", 0], [server.requests.size, out, status], err
        assert_empty compactions(home)
      end
    end
  end

  def test_an_overflow_is_summarized_and_asked_again
    in_home(KEEP_LITTLE) do |home|
      replies = [counted("one", 100), counted("two", 200), FakeLLM.raw(OVERFLOW, status: 400), summary,
                 counted("three", 300)]
      print_run(replies, *prompts("first", "second", "third"), home: home) do |out, err, status, server|
        assert_equal [5, "three\n", 0], [server.requests.size, out, status], err
        assert_summary_sent server.requests.last
        assert_match(/→ \d+ tokens, asking again$/, err)
        assert_equal(1, records(home).count { |record| record["type"] == "context_edit" })
      end
    end
  end

  def test_a_reply_cut_off_in_a_call_does_not_use_up_the_one_retry_after_an_overflow
    cut = FakeLLM.reply([FakeLLM.message_start, *FakeLLM.tool_block(0, "toolu_1", "bash", { command: "echo ran" }),
                         *FakeLLM.message_end("max_tokens")])
    in_home(KEEP_LITTLE) do |home|
      replies = [counted("one", 100), cut, FakeLLM.raw(OVERFLOW, status: 400), summary, counted("done", 300)]
      print_run(replies, *prompts("first", "second"), home: home) do |out, err, status, server|
        assert_equal [5, "done\n", 0], [server.requests.size, out, status], err
        assert_summary_sent server.requests.last
      end
    end
  end

  def test_a_second_overflow_stops_the_run
    in_home(KEEP_LITTLE) do |home|
      replies = [counted("one", 100), counted("two", 200), FakeLLM.raw(OVERFLOW, status: 400), summary,
                 FakeLLM.raw(OVERFLOW, status: 400)]
      print_run(replies, *prompts("first", "second", "third"), home: home) do |_out, err, status, server|
        assert_equal [5, 1], [server.requests.size, status], err
        assert_includes err, "also after a summary"
      end
    end
  end

  def test_a_summary_that_frees_too_little_stops_the_run_and_says_so
    # The kept part starts with the second prompt.
    in_home({ "compaction" => { "keepRecentTokens" => 100 } }, window: true) do |home|
      replies = [counted("one", 8_000), called(37_000, "bash", { command: "echo ran" }),
                 summary("kept " * 40_000), counted("never", 100)]
      print_run(replies, *prompts("first", "second"), home: home) do |_out, err, status, server|
        assert_equal [3, 1], [server.requests.size, status], err
        assert_includes err, "summarizing freed too little"
        assert_includes err, "will not summarize it on its own again"
      end
    end
  end

  def test_after_a_summary_that_freed_too_little_no_turn_is_summarized_again
    in_home({ "compaction" => { "keepRecentTokens" => 100 } }, window: true) do |home|
      replies = [counted("one", 8_000), counted("two", 37_000), summary("kept " * 40_000),
                 counted("three", 38_000)]
      print_run(replies, *prompts("first", "second", "third"), home: home) do |out, err, status, server|
        assert_equal [4, "three\n", 0], [server.requests.size, out, status], err[0, 2_000]
        assert_equal 1, compactions(home).size
      end
    end
  end

  def test_a_summary_request_that_fails_for_a_moment_is_asked_again_and_says_so
    busy = FakeLLM.raw('{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}', status: 529)
    in_home(KEEP_LITTLE.merge("retry" => { "baseDelayMs" => 10 }), window: true) do |home|
      replies = [counted("one", 8_000), counted("two", 37_000), busy, summary]
      FakeLLM.run(*replies) do |url, server|
        out, err, status = FakeLLM.tlruby(url, "--mode", "json", *prompts("first", "second"), home: home, chdir: home)
        types = out.lines.map { |line| JSON.parse(line)["type"] }.grep(/compaction|summarization/)

        assert_equal [4, 0], [server.requests.size, status.exitstatus], err
        assert_equal %w[compaction_start summarization_retry_scheduled summarization_retry_attempt_start
                        summarization_retry_finished compaction_end], types
      end
    end
  end

  def test_a_message_too_large_to_summarize_is_still_sent
    in_home(window: true) do |home|
      print_run([counted("one", 39_000)], home: home, stdin: "huge #{"word " * 30_000}") do |out, err, status, server|
        assert_equal [1, "one\n", 0], [server.requests.size, out, status], err
        assert_includes err, "there is nothing left to summarize"
      end
    end
  end

  def test_a_summary_asked_for_during_a_run_is_made_after_it
    in_home(KEEP_LITTLE) do |home|
      slow = FakeLLM.reply(FakeLLM.text_events("two ", "words ", "more"), pause: 0.4)
      with_screen(says("one"), slow, summary, home: home) do |screen, server, _project|
        ready(screen)
        ask(screen, "first #{"word " * 20}")
        answered(screen, "one")
        ask(screen, "second question")
        screen.wait_for("two")
        ask(screen, "/compact keep the names")
        screen.wait_for("The conversation will be summarized after this run")
        screen.wait_for("Summarized the conversation: about")

        assert_equal 3, server.requests.size
        assert_includes told(server.requests.last), "Additional focus: keep the names"
        assert_equal 1, compactions(home).size
      end
    end
  end

  def test_the_screen_shows_a_summary_being_made_and_esc_leaves_the_conversation_as_it_was
    in_home(KEEP_LITTLE) do |home|
      with_screen(says("one"), says("two"), summary(finish: :silent), says("three"), home: home) do |screen, server, _|
        ready(screen)
        ask(screen, "first #{"word " * 20}")
        answered(screen, "one")
        ask(screen, "second question")
        answered(screen, "two")
        ask(screen, "/compact")
        screen.wait_for("Compacting context")
        screen.key(:esc)
        screen.wait_for("Summary cancelled: the conversation is as it was")
        ask(screen, "third question")
        answered(screen, "three")

        assert_empty compactions(home)
        # The facts of the session, then both exchanges and the third question.
        assert_equal 6, server.requests.last.json["messages"].size
        refute_includes told(server.requests.last), SUMMARY_HEAD
      end
    end
  end

  def test_what_was_typed_during_a_summary_is_sent_after_it
    in_home(KEEP_LITTLE) do |home|
      held = FakeLLM.reply(FakeLLM.text_events("the ", "summary"), pause: 0.3)
      with_screen(says("one"), says("two"), held, says("three"), home: home) do |screen, server, _|
        ready(screen)
        ask(screen, "first #{"word " * 20}")
        answered(screen, "one")
        ask(screen, "second question")
        answered(screen, "two")
        ask(screen, "/compact")
        screen.wait_for("Compacting context")
        ask(screen, "third question")
        answered(screen, "three")

        assert_equal 4, server.requests.size
        assert told(server.requests.last).include?("third question"), "what was typed was not sent"
        assert_summary_sent server.requests.last
      end
    end
  end

  def test_the_screen_says_that_it_summarized_on_its_own_and_keeps_what_it_showed
    in_home({}, window: true) do |home|
      replies = [counted("alpha-answer", 8_000), counted("beta-answer", 16_000), counted("gamma-answer", 37_000),
                 summary]
      with_screen(*replies, home: home, rows: 40) do |screen, _server, _|
        ready(screen)
        %w[alpha beta gamma].each do |name|
          screen.type("\e[200~#{name} #{LONG}\e[201~")
          screen.key(:enter)
          screen.wait_for("#{name}-answer")
        end
        screen.wait_for("Summarized the conversation automatically: about")
        assert_includes screen.text, "gamma-answer"
      end
    end
  end

  def test_a_run_that_uses_tools_goes_on_after_a_summary
    in_home({ "compaction" => { "keepRecentTokens" => 100 } }, window: true) do |home|
      replies = [counted("one", 8_000), called(37_000, "bash", { command: "echo ran" }), summary,
                 counted("done", 9_000)]
      print_run(replies, *prompts("first", "second"), home: home) do |out, err, status, server|
        assert_equal [4, "done\n", 0], [server.requests.size, out, status], err
        assert_summary_sent server.requests.last
        assert told(server.requests.last).include?("tool_result"), "the result of the tool was not sent"
      end
    end
  end

  def test_a_failed_summary_says_why_and_the_context_is_unknown_after_one_that_worked
    in_home(KEEP_LITTLE) do |home|
      failed = FakeLLM.raw('{"type":"error","error":{"message":"the summary was refused"}}', status: 400)
      with_screen(says("one"), says("two"), failed, summary, home: home) do |screen, _server, _|
        ready(screen)
        ask(screen, "first #{"word " * 20}")
        answered(screen, "one")
        ask(screen, "second question")
        answered(screen, "two")
        ask(screen, "/compact")
        screen.wait_for("Compaction failed: Summarization failed")

        assert_empty compactions(home)
        ask(screen, "/compact")
        screen.wait_for("Summarized the conversation: about")
        ask(screen, "/usage")
        screen.wait_for("not counted before a reply")
      end
    end
  end

  def test_an_editor_is_told_of_a_summary_made_on_its_own
    in_home({ "compaction" => { "keepRecentTokens" => 100 } }, window: true) do |home|
      replies = [counted("one", 8_000), counted("two", 37_000), summary]
      FakeLLM.run(*replies) do |url, server|
        app = ACPApp.new(url, home)
        begin
          app.call("initialize", { protocolVersion: 1 })
          session = app.new_session(home)
          prompts("first", "second").each { |text| app.response_to(app.prompt(session, text)) }

          assert_equal 3, server.requests.size, app.errors
          assert(app.texts.any? { |text| text.include?("Summarized the conversation automatically") }, app.texts.to_s)
          assert_empty app.violations
        ensure
          app.close
        end
      end
    end
  end

  def test_rewind_offers_only_what_is_left_after_a_summary_and_a_reopened_screen_shows_all
    in_home(KEEP_LITTLE) do |home|
      project = File.join(home, "project")
      with_screen(says("alpha-answer"), says("beta-answer"), summary, home: home, project: project) do |screen, _, _|
        ready(screen)
        ask(screen, "alpha question #{"word " * 20}")
        answered(screen, "alpha-answer")
        ask(screen, "beta question")
        answered(screen, "beta-answer")
        ask(screen, "/compact")
        screen.wait_for("Summarized the conversation: about")
        ask(screen, "/rewind")
        screen.wait_for("→ beta question")

        refute_includes screen.text[/Rewind turn.*/m], "alpha question"
        screen.key(:esc)
      end
      with_screen(says("unused"), args: ["--continue"], home: home, project: project) do |screen, _, _|
        ready(screen)
        screen.wait_for("beta-answer")

        assert_includes screen.text, "alpha-answer"
        assert_includes screen.text, "Context distilled"
      end
    end
  end

  def test_transcript_summarization_preserves_prompt_cache_key_for_launch_proxy
    seen_keys = []
    client = TLRuby::LLM::Anthropic.allocate
    client.define_singleton_method(:stream) do |request, &emit|
      seen_keys << request.prompt_cache_key
      msg = TLRuby::LLM::AssistantMessage.new(
        content: [TLRuby::LLM::Text.new("summary text")],
        model: "deepseek-v4.1-flash-1214",
        provider: "openai",
        stop_reason: "stop"
      )
      emit&.call(TLRuby::LLM::Event.new(type: "done", message: msg))
      msg
    end
    branch = [
      { "type" => "message", "id" => "m1", "parentId" => nil,
        "message" => { "role" => "user", "content" => [{ "type" => "text", "text" => "first prompt " * 20 }] } },
      { "type" => "message", "id" => "m2", "parentId" => "m1",
        "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "first reply " * 20 }] } },
      { "type" => "message", "id" => "m3", "parentId" => "m2",
        "message" => { "role" => "user", "content" => [{ "type" => "text", "text" => "latest" }] } }
    ]
    settings = TLRuby::Compaction::Settings.new(keep_recent_tokens: 10, reserve_tokens: 10)
    plan = TLRuby::Compaction.plan(branch, window: 200, settings: settings)
    result = TLRuby::Compaction.run(plan, provider: client, model: "deepseek-v4.1-flash-1214",
                                          prefix: nil, prompt_cache_key: "sess-greenpt-1")

    assert_equal :compacted, result.status, result.error
    assert_equal ["sess-greenpt-1"], seen_keys
  end
end
