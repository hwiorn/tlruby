# frozen_string_literal: true

require "test_helper"
require "support/fake_llm"
require "tlruby/kernel"
require "tlruby/agent/loop"
require "tlruby/llm/anthropic"

# The one test of this protocol that goes through the real command.
class OpenAICompletionsCommandTest < Minitest::Test
  def test_a_call_whose_arguments_arrive_in_pieces_runs_the_real_tool
    piece = lambda do |arguments, **fields|
      FakeLLM.chunk({ tool_calls: [{ index: 0, function: { arguments: arguments }.merge(fields.slice(:name)),
                                     **fields.slice(:id) }] })
    end
    asked = FakeLLM.completion([piece.call("", id: "call_1", name: "read"), piece.call('{"pa'),
                                piece.call('th":"a'), piece.call('.txt"}'), FakeLLM.chunk({}, finish: "tool_calls")])
    Dir.mktmpdir("tlruby-openai") do |dir|
      File.write(File.join(dir, "a.txt"), "파일 내용")
      FakeLLM.run(asked, FakeLLM.completion(FakeLLM.completion_text("ok"))) do |url, server|
        env = { "OPENAI_API_KEY" => "test-key", "OPENAI_BASE_URL" => url, "OPENAI_API" => "openai-completions" }
        _, err, = FakeLLM.tlruby(url, "-p", "읽어", "--model", "openai/gpt-test", env: env, chdir: dir)

        assert_equal "파일 내용", server.requests.last.json["messages"].last["content"],
                     "tool arguments were not joined; stderr: #{err}"
      end
    end
  end
end

class OpenAICompletionsTest < Minitest::Test
  include ClientDriver

  LLM = TLRuby::LLM
  SCHEMA = { "type" => "object", "properties" => { "path" => { "type" => "string" } } }.freeze
  ZERO_COST = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 }.freeze

  def client_class
    require "tlruby/llm/openai_completions"
    LLM::OpenAICompletions
  end

  def said(*content, stop_reason: "toolUse", model: "gpt-test", provider: "openai", api: "openai-completions")
    LLM::AssistantMessage.new(model: model, content: content, stop_reason: stop_reason, provider: provider, api: api)
  end

  def reply(*chunks, **options) = FakeLLM.completion(chunks, **options)

  def answer(*pieces) = FakeLLM.completion(FakeLLM.completion_text(*pieces))

  def piece(index, arguments, id: nil, name: nil)
    function = { name: name, arguments: arguments }.compact
    FakeLLM.chunk({ tool_calls: [{ index: index, id: id, function: function }.compact] })
  end

  def done(finish = "stop", **extra) = FakeLLM.chunk({}, finish: finish, **extra)

  # The body of the request that carries +messages+.
  def sent(messages, **options)
    _, _, requests = stream(answer("ok"), messages: messages, **options)
    requests.first.json
  end

  def test_a_text_only_answer_streams_as_pi_events_and_a_session_message
    message, events, requests = stream(answer("안녕", "하세요"))

    assert_equal ["start", "text_start", "text_delta", "text_delta", "text_end", "done"], types(events)
    assert_equal ["안녕", "하세요"], events.filter_map { |event| event[:delta] }
    assert_equal "안녕하세요", events[4][:content]
    saved = message.to_h
    assert_equal ["assistant", [{ type: "text", text: "안녕하세요" }], "openai-completions", "openai", "gpt-test",
                  "stop", "stop", "chatcmpl-test"],
                 saved.values_at(:role, :content, :api, :provider, :model, :stopReason, :rawStopReason, :responseId)
    refute saved.key?(:responseModel)
    assert_equal ["POST /v1/chat/completions HTTP/1.1", "Bearer #{KEY}"],
                 [requests[0].request_line, requests[0].headers["authorization"]]
    assert_equal({ "model" => "gpt-test", "stream" => true, "store" => false, "max_completion_tokens" => 16_384,
                   "stream_options" => { "include_usage" => true },
                   "messages" => [{ "role" => "user", "content" => "hi" }] }, requests[0].json)
  end

  def test_the_body_is_handed_over_just_before_it_is_sent
    seen = [] #: Array[Hash[Symbol, untyped]]
    _, _, requests = stream(answer("ok"), on_payload: ->(payload) { seen << payload })

    assert_equal [requests[0].json], seen.map { |payload| JSON.parse(JSON.generate(payload)) }
    assert_equal "gpt-test", seen[0][:model]
  end

  def test_tool_arguments_that_arrive_in_pieces_are_joined
    chunks = [piece(0, "", id: "call_1", name: "read"), piece(0, '{"pa'), piece(0, 'th":"a'), piece(0, '.txt"}'),
              done("tool_calls")]
    message, events, = stream(reply(*chunks))

    assert_equal [{ "path" => "a.txt" }], message.content.map(&:arguments), "tool arguments were not joined"
    assert_equal ["start", "toolcall_start", *["toolcall_delta"] * 4, "toolcall_end", "done"], types(events)
    assert_equal({ type: "toolCall", id: "call_1", name: "read", arguments: { "path" => "a.txt" } },
                 events[-2][:toolCall].to_h)
    assert_equal "toolUse", message.stop_reason
  end

  def test_pieces_are_joined_by_index_when_the_server_changes_the_id
    chunks = [piece(0, '{"a":', id: "call_1", name: "read"), piece(0, "1}", id: "call_other"), done("tool_calls")]
    message, = stream(reply(*chunks))

    assert_equal [{ type: "toolCall", id: "call_1", name: "read", arguments: { "a" => 1 } }], content(message)
  end

  def test_thinking_text_and_parallel_calls_are_kept_apart
    chunks = [FakeLLM.chunk({ reasoning_content: "음 ", content: "봅시다 " }),
              piece(0, '{"path":', id: "c1", name: "read"), piece(1, '{"path":', id: "c2", name: "read"),
              FakeLLM.chunk({ reasoning_content: "그래", content: "두 개" }),
              piece(1, '"b"}'), piece(0, '"a"}'), done("tool_calls")]
    message, events, = stream(reply(*chunks))

    assert_equal [{ type: "thinking", thinking: "음 그래", thinkingSignature: "reasoning_content" },
                  { type: "text", text: "봅시다 두 개" },
                  { type: "toolCall", id: "c1", name: "read", arguments: { "path" => "a" } },
                  { type: "toolCall", id: "c2", name: "read", arguments: { "path" => "b" } }], content(message)
    assert_equal ["thinking_end", "text_end", "toolcall_end", "toolcall_end"], types(events).grep(/_end/)
    assert_equal [0, 1, 2, 3], events.filter_map { |event| event[:contentIndex] if event[:type].end_with?("_end") }
  end

  def test_whole_calls_without_ids_get_ids_of_their_own
    calls = [{ function: { name: "read", arguments: '{"path":"a"}' } },
             { function: { name: "read", arguments: '{"path":"b"}' } }]
    message, = stream(reply(FakeLLM.chunk({ tool_calls: calls }), done("stop")))

    ids = message.content.map(&:id)
    assert_equal [{ "path" => "a" }, { "path" => "b" }], message.content.map(&:arguments)
    assert_equal 2, ids.uniq.size
    ids.each { |id| assert_match(/\Acall_[0-9a-f]{24}\z/, id) }
    assert_equal "stop", message.stop_reason
  end

  def test_each_reasoning_field_pi_reads_becomes_thinking_named_after_it
    ["reasoning_content", "reasoning", "reasoning_text"].each do |field|
      message, = stream(reply(FakeLLM.chunk({ field => "속생각" }), done))

      assert_equal [{ type: "thinking", thinking: "속생각", thinkingSignature: field }], content(message)
    end
    both = FakeLLM.chunk({ reasoning_content: "", reasoning: "한 번", reasoning_text: "한 번" })
    message, = stream(reply(both, done))

    assert_equal [{ type: "thinking", thinking: "한 번", thinkingSignature: "reasoning" }], content(message)
  end

  def test_thinking_is_sent_back_in_the_field_it_came_in_and_only_to_its_model
    thinking = LLM::Thinking.new("속생각", signature: "reasoning")
    history = [user("hi"), said(thinking, text("답"), stop_reason: "stop")]

    assert_equal({ "role" => "assistant", "content" => "답", "reasoning" => "속생각" }, sent(history)["messages"][1])
    assert_equal({ "role" => "assistant", "content" => "답" }, sent(history, model: "other")["messages"][1])
  end

  def test_reasoning_details_are_merged_kept_and_sent_back
    details = [{ type: "reasoning.text", index: 0, text: "음", format: "f" },
               { type: "reasoning.text", index: 0, text: "... ", signature: "SIG" },
               { type: "reasoning.encrypted", index: 1, id: "c1", data: "ENC" }]
    chunks = details.map { |detail| FakeLLM.chunk({ reasoning_details: [detail] }) }
    message, = stream(reply(*chunks, piece(0, "{}", id: "c1", name: "read"), done("tool_calls")))

    merged = [{ "type" => "reasoning.text", "index" => 0, "text" => "음... ", "format" => "f",
                "signature" => "SIG" },
              { "type" => "reasoning.encrypted", "index" => 1, "id" => "c1", "data" => "ENC" }]
    assert_equal merged, JSON.parse(message.content[0].signature)

    again = sent([user("hi"), message, result("c1", text("x"))])["messages"][1]
    assert_equal merged, again["reasoning_details"]
    refute again.key?("reasoning_content")
  end

  def test_an_image_in_the_input_is_sent_as_a_data_url
    body = sent([user([text("무엇?"), image, text("")])])

    assert_equal [{ "type" => "text", "text" => "무엇?" },
                  { "type" => "image_url", "image_url" => { "url" => "data:image/png;base64,aGk=" } }],
                 body["messages"][0]["content"]
  end

  def test_images_of_tool_results_follow_all_the_results
    history = [user("hi"), said(call("c1"), call("c2")), result("c1", text("one"), image), result("c2", image)]
    messages = sent(history)["messages"].drop(2)

    assert_equal [["tool", "one", "c1"], ["tool", "(see attached image)", "c2"]],
                 messages.first(2).map { |message| message.values_at("role", "content", "tool_call_id") }
    url = { "type" => "image_url", "image_url" => { "url" => "data:image/png;base64,aGk=" } }
    assert_equal({ "role" => "user", "content" => [{ "type" => "text",
                                                    "text" => "Attached image(s) from tool result:" }, url, url] },
                 messages[2])
  end

  def test_a_model_that_cannot_read_images_is_told_they_were_left_out
    history = [user([image, image]), said(call("c1")), result("c1", image)]
    messages = sent(history, client: { images: false })["messages"]

    assert_equal [{ "type" => "text", "text" => "(image omitted: model does not support images)" }],
                 messages[0]["content"]
    assert_equal "(tool image omitted: model does not support images)", messages[2]["content"]
    assert_equal 3, messages.size
  end

  def test_an_empty_answer_is_a_finished_message_with_no_content
    message, events, = stream(reply(done))

    assert_equal [[], "stop", ["start", "done"]], [message.content, message.stop_reason, types(events)]
    history = [user("hi"), message, user("again")]
    assert_equal ["user", "user"], sent(history)["messages"].map { |said| said["role"] }
  end

  def test_a_tool_call_left_without_a_result_is_answered_before_the_next_turn
    history = [user("hi"), said(call("c1"), call("c2")), result("c2", text("b")), user("next"),
               said(call("c3"))]
    messages = sent(history)["messages"]

    assert_equal ["user", "assistant", "tool", "tool", "user", "assistant", "tool"],
                 messages.map { |message| message["role"] }
    assert_equal [["c2", "b"], ["c1", "No result provided"], ["c3", "No result provided"]],
                 messages.filter_map { |message| message.values_at("tool_call_id", "content") if message["tool_call_id"] }
  end

  def test_a_failed_turn_is_not_sent_again
    history = [user("hi"), said(text("half"), call("c1"), stop_reason: "error"), user("again")]

    assert_equal [["user", "hi"], ["user", "again"]],
                 sent(history)["messages"].map { |message| message.values_at("role", "content") }
  end

  def test_history_from_another_provider_is_converted
    long = "call_abc|fc_1234567890abcdefghijklmnopqrstuvwxyz+/="
    foreign = said(LLM::Thinking.new("남의 생각", signature: "SIG"), call(long), call("x" * 50),
                   model: "gpt-test", api: "openai-responses")
    messages = sent([user("hi"), foreign, result(long, text("  \n")), result("x" * 50, text("b"))])["messages"]

    assert_equal ["call_abc_evp1kq8n", "x" * 40], messages[1]["tool_calls"].map { |each| each["id"] }
    assert_equal({ "role" => "assistant", "content" => nil, "tool_calls" => messages[1]["tool_calls"] },
                 messages[1])
    assert_equal [["(no tool output)", "call_abc_evp1kq8n"], ["b", "x" * 40]],
                 messages.drop(2).map { |message| message.values_at("content", "tool_call_id") }
    assert_equal({ "id" => "call_abc_evp1kq8n", "type" => "function",
                   "function" => { "name" => "read", "arguments" => '{"path":"a"}' } },
                 messages[1]["tool_calls"][0])
  end

  def test_the_system_prompt_and_tools_are_sent
    body = sent([user("hi")], system_prompt: "규칙",
                              tools: [Tool.new(name: "read", description: "Reads", parameters: SCHEMA)])

    assert_equal({ "role" => "system", "content" => "규칙" }, body["messages"][0])
    assert_equal [{ "type" => "function",
                    "function" => { "name" => "read", "description" => "Reads", "parameters" => SCHEMA } }],
                 body["tools"]
  end

  def test_the_instruction_role_and_token_field_follow_the_server_as_in_pi
    openai = sent([user("hi")], system_prompt: "s", model: "gpt-6.2-sol", path: "/api.openai.com/v1")
    proxy = sent([user("hi")], system_prompt: "s", model: "gpt-6.2-sol")
    plain = sent([user("hi")], system_prompt: "s", model: "llama3", path: "/api.openai.com/v1")

    assert_equal ["developer", "system", "system"], [openai, proxy, plain].map { |body| body["messages"][0]["role"] }
    assert_equal [64_000, 64_000, 16_384], [openai, proxy, plain].map { |body| body["max_completion_tokens"] }

    ["/deepseek.com", "/chutes.ai"].each do |path|
      body = sent([user("hi")], path: path, max_tokens: 100)

      assert_equal [100, false, false],
                   [body["max_tokens"], body.key?("max_completion_tokens"), body.key?("store")], path
    end
    assert_equal false, sent([user("hi")], path: "/openrouter.ai/api/v1")["store"]
  end

  def test_deepseek_is_given_reasoning_content_on_every_answer
    history = [user("hi"), said(text("답"), stop_reason: "stop")]

    assert_equal "", sent(history, path: "/deepseek.com")["messages"][1]["reasoning_content"]
    refute sent(history)["messages"][1].key?("reasoning_content")
  end

  def test_usage_is_counted_from_the_last_chunk_as_pi_counts_it
    usage = { prompt_tokens: 100, completion_tokens: 30, prompt_tokens_details: { cached_tokens: 60,
                                                                                  cache_write_tokens: 10 },
              completion_tokens_details: { reasoning_tokens: 7 } }
    message, = stream(reply(done, { id: "chatcmpl-test", model: "gpt-test-0613", choices: [], usage: usage }))

    assert_equal({ input: 30, output: 30, cacheRead: 60, cacheWrite: 10, reasoning: 7, totalTokens: 130,
                   cost: ZERO_COST }, message.usage.to_h)
    assert_equal "gpt-test-0613", message.to_h[:responseModel]
  end

  def test_usage_inside_the_choice_and_top_level_counts_are_read_too
    choice = { index: 0, delta: {}, finish_reason: "stop",
               usage: { prompt_tokens: 10, completion_tokens: 4, prompt_cache_hit_tokens: 3, reasoning_tokens: 2 } }
    message, = stream(reply({ choices: [choice] }))

    assert_equal [7, 4, 3, 2, 14], message.usage.to_h.values_at(:input, :output, :cacheRead, :reasoning, :totalTokens)
  end

  def test_a_server_that_sends_no_usage_and_no_done_marker_still_finishes
    message, = stream(FakeLLM.completion(FakeLLM.completion_text("a", finish: "length"), done: false))

    assert_equal ["length", 0, nil], [message.stop_reason, message.usage.to_h[:totalTokens], message.error_message]
  end

  def test_null_chunks_are_ignored
    message, = stream(FakeLLM.completion([nil, *FakeLLM.completion_text("a")]))

    assert_equal ["stop", [{ type: "text", text: "a" }]], [message.stop_reason, content(message)]
  end

  def test_finish_reasons_that_report_a_failure_are_errors
    ["content_filter", "network_error", "weird"].each do |reason|
      message, events, = stream(reply(FakeLLM.chunk({ content: "a" }), done(reason)))

      assert_failed message, events, "Provider finish_reason: #{reason}"
      assert_equal reason, message.raw_stop_reason
    end
    ["end", "function_call"].zip(["stop", "toolUse"]).each do |reason, stop|
      message, = stream(reply(done(reason)))

      assert_equal stop, message.stop_reason
    end
  end

  def test_a_stream_cut_in_the_middle_is_an_error_that_keeps_what_arrived
    cut, cut_events, = stream(FakeLLM.completion([FakeLLM.chunk({ content: "half" })], done: false,
                                                                                       finish: :truncate))
    ended, ended_events, = stream(FakeLLM.completion([FakeLLM.chunk({ content: "half" })], done: false))

    assert_failed cut, cut_events, "end of file reached"
    assert_failed ended, ended_events, "Stream ended without finish_reason"
    assert_equal [[{ type: "text", text: "half" }]] * 2, [content(cut), content(ended)]
  end

  def test_http_401_is_an_error_with_the_status_and_the_body
    body = JSON.generate(error: { message: "Incorrect API key provided", code: "invalid_api_key" })
    message, events, requests = stream(FakeLLM.raw(body, status: 401))

    assert_failed message, events, "401: #{body}"
    assert_equal [["error"], 1], [types(events), requests.size]
  end

  def test_an_error_event_inside_the_stream_stops_it
    failure = { error: { message: "upstream overloaded", code: 502, metadata: { raw: "details" } } }
    message, events, = stream(reply(FakeLLM.chunk({ content: "a" }), failure, done))

    assert_failed message, events, "upstream overloaded\ndetails"
    assert_equal [{ type: "text", text: "a" }], content(message)
  end

  def test_broken_json_fragments_end_in_an_error_or_a_marked_argument
    message, events, = stream(FakeLLM.raw("data: {\"choices\":\n\n"))

    assert_equal "error", message.stop_reason
    assert_match(/\AThe server sent an event that is not JSON: /, message.error_message)
    assert_equal ["start", "error"], types(events)

    message, = stream(reply(piece(0, '{"path": "a', id: "c1", name: "read"), done("tool_calls")))

    assert_equal "toolUse", message.stop_reason
    assert message.content[0].arguments_error
  end

  def test_hangul_cut_between_network_pieces_arrives_whole
    body = [*FakeLLM.completion_text("안녕하세요, 한글", "입니다").map { |chunk| FakeLLM.data(chunk) },
            "data: [DONE]\n\n"].join
    message, events, = stream(FakeLLM.raw(*body.bytes.map(&:chr)))

    assert_equal [{ type: "text", text: "안녕하세요, 한글입니다" }], content(message)
    assert_equal ["안녕하세요, 한글", "입니다"], events.filter_map { |event| event[:delta] }
    assert_equal Encoding::UTF_8, message.content[0].text.encoding
  end

  def test_twenty_thousand_pieces_are_processed_within_a_second
    reply = FakeLLM.raw(FakeLLM.completion_text(*Array.new(20_000, "word ")).map { |chunk| FakeLLM.data(chunk) }.join)

    assert_time(seconds_to_stream("tlruby/llm/openai_completions", "OpenAICompletions", reply), :<, 1.0)
  end

  def test_the_servers_error_text_is_shown_and_the_key_is_not
    body = JSON.generate(error: { message: "Incorrect API key provided: #{KEY}." })
    refused, = stream(FakeLLM.raw(body, status: 401))
    inside, = stream(reply({ error: { message: "bad key #{KEY}" } }))
    padded, = stream(FakeLLM.raw("#{"x" * 3990}#{KEY}", status: 500))

    assert_equal "401: #{body.sub(KEY, "[redacted]")}", refused.error_message
    assert_equal "bad key [redacted]", inside.error_message
    refute_includes padded.error_message, KEY[0, 8]
  end

  def test_a_missing_or_broken_key_asks_nothing
    { nil => "No API key for provider: openai", "a\nb" => "OPENAI_API_KEY must be a single line" }.each do |key, error|
      message, events, requests = stream(answer("x"), client: { api_key: key })

      assert_failed message, events, error
      assert_empty requests
    end
  end

  def test_an_aborted_turn_is_recorded_as_this_providers
    signal = Struct.new(:aborted?).new(true)
    kernel = TLRuby::Kernel.new
    kernel.load(TLRuby::Tools::Pipeline::Plugin.new)
    with_client("http://127.0.0.1:1") do |client|
      agent = TLRuby::Agent::Loop.new(client: client, pipeline: kernel.service("tools"), model: "gpt-test")
      agent.run([user("hi")], signal: signal)

      assert_equal ["openai", "openai-completions", "gpt-test", "aborted"],
                   agent.messages.last.to_h.values_at(:provider, :api, :model, :stopReason)
    end
  end

  def test_the_model_name_rule_says_which_ids_reason_and_how_much_they_may_write
    require "tlruby/llm/openai_completions"
    ids = { "gpt-6.2-sol" => true, "gpt-5" => true, "gpt-5-mini" => true, "gpt-10" => true, "o1" => true,
            "o3-mini" => true, "o4-mini" => true, "gpt-4o" => false, "gpt-4.1" => false, "gpt-5-chat-latest" => false,
            "gpt-oss:20b" => false, "llama3" => false, "qwen/qwen3" => false, "ollama" => false }

    assert_equal ids, ids.to_h { |id, _| [id, LLM::OpenAIModels.reasoning?(id)] }
    assert_equal [64_000, 16_384, 100],
                 [["o3", 64_000], ["gpt-4o", 64_000], ["gpt-4o", 100]]
                   .map { |id, asked| LLM::OpenAIModels.output_limit(id, asked) }
  end

  def test_arguments_that_are_not_an_object_are_marked
    ["[1,2]", '"a.txt"'].each do |arguments|
      message, = stream(reply(piece(0, arguments, id: "c1", name: "read"), done("tool_calls")))

      assert_equal({}, message.content[0].arguments, arguments)
      assert_equal "Tool arguments must be a JSON object\n\nReceived arguments:\n#{arguments}",
                   message.content[0].arguments_error
    end
  end

  def test_a_key_in_data_that_is_not_json_is_not_shown
    message, = stream(FakeLLM.raw("data: #{KEY} is not allowed\n\n"))

    assert_equal "The server sent an event that is not JSON: [redacted] is not allowed", message.error_message
  end

  def test_a_server_without_this_path_gets_no_hint_about_another_protocol
    message, events, = stream(FakeLLM.raw("Not Found", status: 404))

    assert_failed message, events, "404: Not Found"
  end

  # One conversation in each protocol: thinking, text and a call, its result,
  # and an answer.
  def test_the_same_conversation_becomes_the_same_kind_of_messages_in_all_three_protocols
    require "tlruby/llm/openai_completions"
    require "tlruby/llm/openai_responses"
    expected = [
      { role: "user", content: "a를 읽어" },
      { role: "assistant", stopReason: "toolUse",
        content: [{ type: "thinking", thinking: "생각" }, { type: "text", text: "볼게요" },
                  { type: "toolCall", name: "read", arguments: { "path" => "a" } }] },
      { role: "toolResult", toolName: "read", isError: false, content: [{ type: "text", text: "내용" }] },
      { role: "assistant", stopReason: "stop", content: [{ type: "text", text: "끝" }] }
    ]

    protocols.each do |klass, first, second|
      history = [user("a를 읽어")]
      FakeLLM.run(first, second) do |url, server|
        with_client("#{url}/v1", klass: klass) do |client|
          ask = -> { client.stream(LLM::Request.new(model: "gpt-test", messages: history.dup)) }
          history << ask.call
          made = history.last.content.grep(LLM::ToolCall).fetch(0)
          history << result(made.id, text("내용"))
          history << ask.call
        end
        assert_includes server.requests.last.body, "내용", klass.name
        assert_includes server.requests.last.body, "c1", klass.name
      end

      assert_equal expected, history.map { |message| shape(message) }, klass.name
    end
  end

  # What a message says, without what only its protocol has.
  def shape(message)
    hash = message.to_h.slice(:role, :content, :stopReason, :toolName, :isError)
    content = hash[:content]
    return hash unless content.is_a?(Array)

    hash.merge(content: content.map { |block| block.to_h.except(:id, :thinkingSignature, :textSignature) })
  end

  def protocols
    [[LLM::Anthropic,
      FakeLLM.reply([FakeLLM.message_start,
                     *FakeLLM.block(0, { type: "thinking", thinking: "", signature: "" },
                                    { type: "thinking_delta", thinking: "생각" },
                                    { type: "signature_delta", signature: "sig" }),
                     *FakeLLM.text_block(1, "볼", "게요"), *FakeLLM.tool_block(2, "c1", "read", { path: "a" }),
                     *FakeLLM.message_end("tool_use")]),
      FakeLLM.reply(FakeLLM.text_events("끝"))],
     [LLM::OpenAICompletions,
      reply(FakeLLM.chunk({ reasoning_content: "생각" }), FakeLLM.chunk({ content: "볼" }),
            FakeLLM.chunk({ content: "게요" }), piece(0, '{"path":"a"}', id: "c1", name: "read"), done("tool_calls")),
      answer("끝")],
     [LLM::OpenAIResponses, responses_turn, FakeLLM.response(FakeLLM.message_item(0, "끝"))]]
  end

  def responses_turn
    reasoning = { type: "reasoning", id: "rs_1", summary: [] }
    FakeLLM.response(
      [{ type: "response.output_item.added", output_index: 0, item: reasoning },
       { type: "response.reasoning_summary_text.delta", output_index: 0, delta: "생각" },
       { type: "response.output_item.done", output_index: 0,
         item: reasoning.merge(summary: [{ type: "summary_text", text: "생각" }]) }],
      FakeLLM.message_item(1, "볼", "게요"), FakeLLM.call_item(2, "c1", "read", '{"path":"a"}')
    )
  end

  def test_prompt_cache_key_is_sent_to_openai_and_loopback_proxy
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-proxy-session"
    _, _, requests = stream(answer("ok"), prompt_cache_key: "sess-oai-1")
    req = requests.first

    assert_equal "sess-oai-1", req.json["prompt_cache_key"]
    assert_equal "sess-oai-1", req.headers["x-proxy-session"]

    _, _, blank_requests = stream(answer("ok"), prompt_cache_key: "  ")
    refute blank_requests.first.json.key?("prompt_cache_key")
    assert_nil blank_requests.first.headers["x-proxy-session"]
  ensure
    prev.nil? ? ENV.delete("TLRUBY_PROXY_SESSION_HEADER") : ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev
  end

  def test_prompt_cache_key_host_allowlist_supports_ipv6_mistral_and_crlf_guard
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-proxy-session"
    req = LLM::Request.new(model: "gpt-test", messages: [LLM::UserMessage.new(content: "hi")],
                           prompt_cache_key: "sess-v6")
    ipv6 = client_class.new(api_key: "k", http: TLRuby::LLM::HTTP.allocate, base_url: "http://[::1]:4000/v1")
    mistral = client_class.new(api_key: "k", http: TLRuby::LLM::HTTP.allocate, base_url: "https://api.mistral.ai/v1")
    openrouter = client_class.new(api_key: "k", http: TLRuby::LLM::HTTP.allocate, base_url: "https://openrouter.ai/api/v1")
    crlf_req = LLM::Request.new(model: "gpt-test", messages: [LLM::UserMessage.new(content: "hi")],
                                prompt_cache_key: "sess\r\nx-bad: 1")

    assert_equal "sess-v6", ipv6.send(:payload, req)[:prompt_cache_key]
    assert_equal "sess-v6", ipv6.send(:headers, req)["x-proxy-session"]
    assert_equal "sess-v6", mistral.send(:payload, req)[:prompt_cache_key]
    assert_nil mistral.send(:headers, req)["x-proxy-session"]
    refute openrouter.send(:payload, req).key?(:prompt_cache_key)
    assert_nil openrouter.send(:headers, req)["x-proxy-session"]
    assert_nil ipv6.send(:headers, crlf_req)["x-proxy-session"]
  ensure
    prev.nil? ? ENV.delete("TLRUBY_PROXY_SESSION_HEADER") : ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev
  end
end
