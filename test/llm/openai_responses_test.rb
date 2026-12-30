# frozen_string_literal: true

require "test_helper"
require "support/fake_llm"
require "tlruby/llm/http"
require "tlruby/llm/message"

# The one test of this protocol that goes through the real command.
class OpenAIResponsesCommandTest < Minitest::Test
  def test_a_call_whose_arguments_arrive_in_pieces_runs_the_real_tool
    item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "read" }
    pieces = ['{"pa', 'th":"a', '.txt"}'].map do |piece|
      { type: "response.function_call_arguments.delta", output_index: 0, delta: piece }
    end
    asked = FakeLLM.response(
      [{ type: "response.output_item.added", output_index: 0, item: item.merge(arguments: "") }, *pieces,
       { type: "response.output_item.done", output_index: 0, item: item.merge(arguments: '{"path":"a.txt"}') }]
    )
    Dir.mktmpdir("tlruby-openai") do |dir|
      File.write(File.join(dir, "a.txt"), "파일 내용")
      FakeLLM.run(asked, FakeLLM.response(FakeLLM.message_item(0, "ok"))) do |url, server|
        env = { "OPENAI_API_KEY" => "test-key", "OPENAI_BASE_URL" => url }
        _, err, = FakeLLM.tlruby(url, "-p", "읽어", "--model", "openai/gpt-test", env: env, chdir: dir)

        sent = server.requests.last.json["input"]&.last
        assert_equal "파일 내용", sent && sent["output"], "tool arguments were not joined; stderr: #{err}"
        keys = server.requests.map { |req| req.json["prompt_cache_key"] }
        assert_equal 2, keys.size
        refute_empty keys.first.to_s, "expected non-empty prompt_cache_key on Responses requests"
        assert_equal keys.first, keys.last, "expected prompt_cache_key to stay stable across turns"
      end
    end
  end
end

class OpenAIResponsesTest < Minitest::Test
  include ClientDriver

  LLM = TLRuby::LLM
  SCHEMA = { "type" => "object", "properties" => { "path" => { "type" => "string" } } }.freeze
  ZERO_COST = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 }.freeze
  REASONING = { "type" => "reasoning", "id" => "rs_1", "summary" => [{ "type" => "summary_text", "text" => "첫째" },
                                                                     { "type" => "summary_text", "text" => "둘째" }],
                "encrypted_content" => "ENC" }.freeze

  def client_class
    require "tlruby/llm/openai_responses"
    LLM::OpenAIResponses
  end

  def said(*content, stop_reason: "toolUse", model: "gpt-test", provider: "openai", api: "openai-responses")
    LLM::AssistantMessage.new(model: model, content: content, stop_reason: stop_reason, provider: provider, api: api)
  end

  def answer(*pieces) = FakeLLM.response(FakeLLM.message_item(0, *pieces))

  def added(index, item) = { type: "response.output_item.added", output_index: index, item: item }

  def finished(index, item) = { type: "response.output_item.done", output_index: index, item: item }

  def delta(kind, index, delta) = { type: "response.#{kind}.delta", output_index: index, delta: delta }

  def reasoning_events(index = 0)
    [added(index, { type: "reasoning", id: "rs_1", summary: [] }),
     delta("reasoning_summary_text", index, "첫째"),
     { type: "response.reasoning_summary_part.done", output_index: index },
     delta("reasoning_summary_text", index, "둘째"),
     finished(index, REASONING)]
  end

  # The body of the request that carries +messages+.
  def sent(messages, **options)
    _, _, requests = stream(answer("ok"), messages: messages, **options)
    requests.first.json
  end

  def test_a_text_only_answer_streams_as_pi_events_and_a_session_message
    item = FakeLLM.message_item(0, "안녕", "하세요", id: "msg_1", phase: "final_answer")
    message, events, requests = stream(FakeLLM.response(item))

    assert_equal ["start", "text_start", "text_delta", "text_delta", "text_end", "done"], types(events)
    assert_equal "안녕하세요", events[4][:content]
    saved = message.to_h
    signature = JSON.generate(v: 1, id: "msg_1", phase: "final_answer")
    assert_equal [[{ type: "text", text: "안녕하세요", textSignature: signature }], "openai-responses", "openai",
                  "stop", "completed", "resp_test"],
                 saved.values_at(:content, :api, :provider, :stopReason, :rawStopReason, :responseId)
    assert_equal ["POST /v1/responses HTTP/1.1", "Bearer #{KEY}"],
                 [requests[0].request_line, requests[0].headers["authorization"]]
    assert_equal({ "model" => "gpt-test", "stream" => true, "store" => false, "max_output_tokens" => 16_384,
                   "input" => [{ "role" => "user", "content" => [{ "type" => "input_text", "text" => "hi" }] }] },
                 requests[0].json)
  end

  def test_the_body_is_handed_over_just_before_it_is_sent
    seen = [] #: Array[Hash[Symbol, untyped]]
    _, _, requests = stream(answer("ok"), on_payload: ->(payload) { seen << payload })

    assert_equal [requests[0].json], seen.map { |payload| JSON.parse(JSON.generate(payload)) }
    assert_equal "gpt-test", seen[0][:model]
  end

  def test_tool_arguments_that_arrive_in_pieces_are_joined
    item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "read" }
    pieces = ['{"pa', 'th":"a', '.txt"}'].map { |piece| delta("function_call_arguments", 0, piece) }
    message, events, = stream(FakeLLM.response([added(0, item.merge(arguments: "")), *pieces,
                                                finished(0, item.merge(arguments: '{"path":"a.txt"}'))]))

    assert_equal [{ "path" => "a.txt" }], message.content.map(&:arguments), "tool arguments were not joined"
    assert_equal ["start", "toolcall_start", *["toolcall_delta"] * 3, "toolcall_end", "done"], types(events)
    assert_equal({ type: "toolCall", id: "call_1|fc_1", name: "read", arguments: { "path" => "a.txt" } },
                 events[-2][:toolCall].to_h)
    assert_equal "toolUse", message.stop_reason
  end

  def test_the_final_arguments_complete_what_the_pieces_left_out
    item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "read" }
    events = [added(0, item.merge(arguments: "")), delta("function_call_arguments", 0, '{"path":'),
              { type: "response.function_call_arguments.done", output_index: 0, arguments: '{"path":"b"}' },
              finished(0, item.merge(arguments: '{"path":"b"}'))]
    message, seen, = stream(FakeLLM.response(events))

    assert_equal ['{"path":', '"b"}'], seen.filter_map { |event| event[:delta] }
    assert_equal [{ "path" => "b" }], message.content.map(&:arguments)
  end

  def test_reasoning_and_item_ids_go_back_as_they_came
    events = [reasoning_events, FakeLLM.message_item(1, "답", id: "msg_1", phase: "commentary"),
              FakeLLM.call_item(2, "call_1", "read", '{"path":"a"}', id: "fc_1")]
    message, seen, = stream(FakeLLM.response(*events), model: "gpt-6.2-sol")

    assert_equal "첫째\n\n둘째", message.content[0].thinking
    assert_equal REASONING, JSON.parse(message.content[0].signature)
    assert_equal ["첫째", "\n\n", "둘째"], seen.filter_map { |event| event[:delta] if event[:type] == "thinking_delta" }

    body = sent([user("hi"), message, result("call_1|fc_1", text("내용"))], model: "gpt-6.2-sol")
    assert_equal [REASONING,
                  { "type" => "message", "role" => "assistant", "status" => "completed", "id" => "msg_1",
                    "phase" => "commentary",
                    "content" => [{ "type" => "output_text", "text" => "답", "annotations" => [] }] },
                  { "type" => "function_call", "id" => "fc_1", "call_id" => "call_1", "name" => "read",
                    "status" => "completed", "arguments" => '{"path":"a"}' },
                  { "type" => "function_call_output", "call_id" => "call_1", "output" => "내용" }],
                 body["input"].drop(1)
  end

  def test_reasoning_models_ask_for_encrypted_reasoning_and_get_the_developer_role
    reasoning = sent([user("hi")], model: "gpt-6.2-sol", system_prompt: "규칙")
    plain = sent([user("hi")], model: "gpt-4o", system_prompt: "규칙")

    assert_equal [["reasoning.encrypted_content"], "developer", 64_000],
                 [reasoning["include"], reasoning["input"][0]["role"], reasoning["max_output_tokens"]]
    assert_equal [false, "system", 16_384],
                 [plain.key?("include"), plain["input"][0]["role"], plain["max_output_tokens"]]
    assert_equal 16, sent([user("hi")], max_tokens: 1)["max_output_tokens"]
  end

  def test_encrypted_reasoning_missing_from_an_item_is_taken_from_the_final_response
    bare = REASONING.except("encrypted_content")
    final = FakeLLM.response_end(output: [REASONING])
    message, = stream(FakeLLM.response([added(0, bare), finished(0, bare)], final: final))

    assert_equal "ENC", JSON.parse(message.content[0].signature)["encrypted_content"]
  end

  def test_tools_are_sent_as_functions
    body = sent([user("hi")], tools: [Tool.new(name: "read", description: "Reads", parameters: SCHEMA)])

    assert_equal [{ "type" => "function", "name" => "read", "description" => "Reads", "parameters" => SCHEMA,
                    "strict" => false }], body["tools"]
  end

  def test_an_image_in_the_input_is_sent_as_a_data_url
    body = sent([user([text("무엇?"), image])])

    assert_equal [{ "type" => "input_text", "text" => "무엇?" },
                  { "type" => "input_image", "detail" => "auto", "image_url" => "data:image/png;base64,aGk=" }],
                 body["input"][0]["content"]
  end

  def test_a_tool_result_with_an_image_keeps_it_in_the_output
    history = [user("hi"), said(call("c1"), call("c2")), result("c1", text("본문"), image), result("c2", text(" \n"))]
    outputs = sent(history)["input"].last(2).map { |item| item["output"] }

    assert_equal [[{ "type" => "input_text", "text" => "본문" },
                   { "type" => "input_image", "detail" => "auto", "image_url" => "data:image/png;base64,aGk=" }],
                  "(no tool output)"], outputs
    alone = sent([user("hi"), said(call("c1")), result("c1", image)])["input"].last["output"]
    assert_equal ["input_image"], alone.map { |part| part["type"] }
    blind = sent([user("hi"), said(call("c1")), result("c1", image)], client: { images: false })
    assert_equal "(tool image omitted: model does not support images)", blind["input"].last["output"]
  end

  def test_an_empty_answer_is_a_finished_message_with_no_content
    message, events, = stream(FakeLLM.response)

    assert_equal [[], "stop", ["start", "done"]], [message.content, message.stop_reason, types(events)]
    assert_equal ["user", "user"], sent([user("hi"), message, user("again")])["input"].map { |item| item["role"] }
  end

  def test_a_tool_call_left_without_a_result_is_answered_before_the_next_turn
    history = [user("hi"), said(call("c1|fc_1"), call("c2|fc_2")), result("c2|fc_2", text("b")), user("next"),
               said(call("c3|fc_3"))]
    input = sent(history)["input"]

    assert_equal [["c2", "b"], ["c1", "No result provided"], ["c3", "No result provided"]],
                 input.filter_map { |item| item.values_at("call_id", "output") if item["output"] }
    assert_equal [nil, "function_call", "function_call", "function_call_output", "function_call_output", nil,
                  "function_call", "function_call_output"], input.map { |item| item["type"] }
  end

  def test_history_from_another_provider_drops_thinking_and_item_ids
    claude = said(LLM::Thinking.new("남의 생각", signature: "SIG"), text("답"), LLM::Text.new("둘"), call("toolu_1"),
                  provider: "anthropic", api: "anthropic-messages", model: "claude-opus-5-5")
    input = sent([user("hi"), claude, result("toolu_1", text("x"))])["input"].drop(1)

    assert_equal [["message", "msg_pi_1"], ["message", "msg_pi_1_1"], ["function_call", nil],
                  ["function_call_output", nil]], input.map { |item| item.values_at("type", "id") }
    assert_equal ["toolu_1", "toolu_1"], input.last(2).map { |item| item["call_id"] }
  end

  def test_ids_from_another_api_are_hashed_into_item_ids
    foreign = said(call("call_x|item+/=xyz"), api: "openai-completions", model: "llama")
    input = sent([user("hi"), foreign, result("call_x|item+/=xyz", text("x"))])["input"]

    assert_equal ["fc_lhglftsmda5j", "call_x"], input[1].values_at("id", "call_id")
    assert_equal "call_x", input[2]["call_id"]
  end

  def test_another_model_of_the_same_provider_gets_no_item_id
    history = [user("hi"), said(call("call_1|fc_1"), model: "gpt-other"), result("call_1|fc_1", text("x"))]

    refute sent(history)["input"][1].key?("id")
  end

  def test_a_long_or_missing_message_id_is_replaced
    long = LLM::Text.new("a", signature: JSON.generate(v: 1, id: "m" * 70))
    legacy = LLM::Text.new("b", signature: "msg_legacy")
    ids = sent([user("hi"), said(long, legacy, stop_reason: "stop")])["input"].drop(1).map { |item| item["id"] }

    assert_match(/\Amsg_[0-9a-z]+\z/, ids[0])
    assert_operator ids[0].length, :<=, 64
    assert_equal "msg_legacy", ids[1]
  end

  def test_usage_is_counted_as_pi_counts_it
    usage = { input_tokens: 100, output_tokens: 30, total_tokens: 130,
              input_tokens_details: { cached_tokens: 60, cache_write_tokens: 10 },
              output_tokens_details: { reasoning_tokens: 7 } }
    message, = stream(FakeLLM.response(final: FakeLLM.response_end(usage: usage)))

    assert_equal({ input: 30, output: 30, cacheRead: 60, cacheWrite: 10, reasoning: 7, totalTokens: 130,
                   cost: ZERO_COST }, message.usage.to_h)
  end

  def test_a_refusal_is_shown_as_text
    item = { type: "message", id: "msg_1", role: "assistant" }
    events = [added(0, item.merge(content: [])), delta("refusal", 0, "안 됩니다"),
              finished(0, item.merge(content: [{ type: "refusal", refusal: "안 됩니다" }]))]
    message, = stream(FakeLLM.response(events))

    assert_equal ["안 됩니다"], message.content.map(&:text)
  end

  def test_an_item_finished_without_being_added_still_starts_first
    _, events, = stream(FakeLLM.response(FakeLLM.message_item(0, "a").last(1)))

    assert_equal ["start", "text_start", "text_delta", "text_end", "done"], types(events)
  end

  def test_an_incomplete_response_says_why
    { "max_output_tokens" => ["length", nil],
      "content_filter" => ["error", "Response incomplete: content_filter"],
      nil => ["error", "Response incomplete without a provider reason"] }.each do |reason, (stop, error)|
      details = reason ? { incomplete_details: { reason: reason } } : {}
      final = FakeLLM.response_end("incomplete", **details)
      message, = stream(FakeLLM.response(FakeLLM.message_item(0, "a"), final: final))

      assert_equal [stop, error], [message.stop_reason, message.error_message]
      assert_equal ["incomplete", reason].compact.join("."), message.raw_stop_reason
    end
  end

  def test_a_failed_response_shows_the_providers_error
    { { error: { code: "server_error", message: "boom" } } => "server_error: boom",
      { incomplete_details: { reason: "max" } } => "incomplete: max",
      {} => "Unknown error (no error details in response)" }.each do |fields, error|
      final = FakeLLM.response_end("failed", **fields)
      message, events, = stream(FakeLLM.response(final: final))

      assert_failed message, events, error
      assert_equal "failed", message.raw_stop_reason
    end
  end

  def test_a_tool_call_that_never_finished_is_an_error
    item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "read", arguments: "{}" }
    done = { type: "function_call", id: "fc_2", call_id: "call_2", name: "read", arguments: "{}" }
    { [added(0, item)] => "call_1|fc_1",
      [added(0, item).except(:output_index), added(1, done).except(:output_index),
       finished(1, done).except(:output_index)] => "call_1|fc_1" }.each do |events, id|
      message, seen, = stream(FakeLLM.response(events))

      assert_failed message, seen, "OpenAI Responses stream completed with an unfinished tool call: read (#{id})"
    end
  end

  def test_a_stream_cut_in_the_middle_is_an_error_that_keeps_what_arrived
    half = FakeLLM.message_item(0, "half").first(2).map { |event| FakeLLM.sse(event) }
    cut, cut_events, = stream(FakeLLM.raw(*half, finish: :truncate))
    ended, ended_events, = stream(FakeLLM.raw(*half))

    assert_failed cut, cut_events, "end of file reached"
    assert_failed ended, ended_events, "OpenAI Responses stream ended before a terminal response event"
    assert_equal [["half"], ["half"]], [cut, ended].map { |message| message.content.map(&:text) }
  end

  def test_http_401_is_an_error_with_the_status_and_the_body
    body = JSON.generate(error: { message: "Incorrect API key provided" })
    message, events, requests = stream(FakeLLM.raw(body, status: 401))

    assert_failed message, events, "OpenAI API error (401): #{body}"
    assert_equal [["error"], 1], [types(events), requests.size]
  end

  def test_an_error_event_inside_the_stream_stops_it
    failure = { type: "error", code: "rate_limit_exceeded", message: "slow down" }
    message, events, = stream(FakeLLM.reply([*FakeLLM.message_item(0, "a"), failure]))

    assert_failed message, events, "Error Code rate_limit_exceeded: slow down"
    assert_equal ["a"], message.content.map(&:text)
  end

  def test_broken_json_fragments_end_in_an_error_or_a_marked_argument
    message, events, = stream(FakeLLM.raw("event: response.created\ndata: {\"type\":\n\n"))

    assert_equal ["error", ["start", "error"]], [message.stop_reason, types(events)]
    assert_match(/\AThe server sent an event that is not JSON: /, message.error_message)

    message, = stream(FakeLLM.response(FakeLLM.call_item(0, "c1", "read", '{"path": "a')))

    assert_equal "toolUse", message.stop_reason
    assert message.content[0].arguments_error
  end

  def test_hangul_cut_between_network_pieces_arrives_whole
    events = [*FakeLLM.message_item(0, "안녕하세요, 한글", "입니다"), FakeLLM.response_end]
    body = events.map { |event| FakeLLM.sse(event) }.join
    message, seen, = stream(FakeLLM.raw(*body.bytes.map(&:chr)))

    assert_equal ["안녕하세요, 한글입니다"], message.content.map(&:text)
    assert_equal ["안녕하세요, 한글", "입니다"], seen.filter_map { |event| event[:delta] }
    assert_equal Encoding::UTF_8, message.content[0].text.encoding
  end

  def test_twenty_thousand_pieces_are_processed_within_a_second
    events = [*FakeLLM.message_item(0, *Array.new(20_000, "word ")), FakeLLM.response_end]
    reply = FakeLLM.raw(events.map { |event| FakeLLM.sse(event) }.join)

    assert_time(seconds_to_stream("tlruby/llm/openai_responses", "OpenAIResponses", reply), :<, 1.0)
  end

  def test_the_servers_error_text_is_shown_and_the_key_is_not
    body = JSON.generate(error: { message: "Incorrect API key provided: #{KEY}." })
    refused, = stream(FakeLLM.raw(body, status: 401))
    inside, = stream(FakeLLM.reply([{ type: "error", code: "x", message: "bad key #{KEY}" }]))
    failed, = stream(FakeLLM.response(final: FakeLLM.response_end("failed", error: { code: "x", message: KEY })))

    assert_equal "OpenAI API error (401): #{body.sub(KEY, "[redacted]")}", refused.error_message
    assert_equal ["Error Code x: bad key [redacted]", "x: [redacted]"],
                 [inside, failed].map(&:error_message)
  end

  def test_arguments_that_are_not_an_object_are_marked
    ["[1,2]", '"a.txt"'].each do |arguments|
      message, = stream(FakeLLM.response(FakeLLM.call_item(0, "c1", "read", arguments)))

      assert_equal({}, message.content[0].arguments, arguments)
      assert_equal "Tool arguments must be a JSON object\n\nReceived arguments:\n#{arguments}",
                   message.content[0].arguments_error
    end
  end

  def test_a_key_in_data_that_is_not_json_is_not_shown
    message, = stream(FakeLLM.raw("data: #{KEY} is not allowed\n\n"))

    assert_equal "The server sent an event that is not JSON: [redacted] is not allowed", message.error_message
  end

  def test_a_custom_server_without_the_responses_path_is_pointed_to_chat_completions
    hint = "\nThe server at OPENAI_BASE_URL may only speak Chat Completions. " \
           "If it does, set OPENAI_API=openai-completions."
    [404, 405].each do |status|
      message, events, requests = stream(FakeLLM.raw("Not Found", status: status))

      assert_failed message, events, "OpenAI API error (#{status}): Not Found#{hint}"
      assert_equal ["POST /v1/responses HTTP/1.1"], requests.map(&:request_line)
    end
    message, events, = stream(FakeLLM.raw("no", status: 400))

    assert_failed message, events, "OpenAI API error (400): no"
  end

  # Stands for OpenAI's own server, which a test cannot reach.
  class NotFound < TLRuby::LLM::HTTP
    def post(*)
      response = Net::HTTPNotFound.new("1.1", "404", "Not Found")
      def response.read_body = "no such model"
      yield response
    end
  end

  def test_openais_own_server_gets_no_hint_about_the_protocol
    client = client_class.new(api_key: KEY, http: NotFound.new)
    message = client.stream(LLM::Request.new(model: "gpt-test", messages: [user("hi")])) { nil }

    assert_equal "OpenAI API error (404): no such model", message.error_message
  end

  def test_prompt_cache_key_is_sent_only_when_non_empty
    body_with_key = sent([user("hi")], prompt_cache_key: "sess-123")
    assert_equal "sess-123", body_with_key["prompt_cache_key"]

    body_blank = sent([user("hi")], prompt_cache_key: "   ")
    refute body_blank.key?("prompt_cache_key")

    body_nil = sent([user("hi")])
    refute body_nil.key?("prompt_cache_key")
  end
end
