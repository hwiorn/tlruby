# frozen_string_literal: true

require "test_helper"
require "support/fake_llm"
require "tlruby/kernel"
require "tlruby/llm/plugin"

# The one test that goes through the real command.
class AnthropicCommandTest < Minitest::Test
  def test_prints_only_the_answer
    FakeLLM.run(text: "안녕하세요") do |url|
      out, err, status = FakeLLM.tlruby(url, "-p", "인사해 줘")

      assert_equal "안녕하세요\n", out, "expected stdout to be the answer; stderr: #{err}"
      assert status.success?, err
    end
  end
end

# Cases ported from Pi's ai/test/sse.test.ts.
class SSEDecoderTest < Minitest::Test
  def decode(bytes, chunk_size)
    decoder = TLRuby::LLM::SSEDecoder.new
    events = bytes.bytes.each_slice(chunk_size).flat_map { |slice| decoder.push(slice.pack("C*")) }
    (events + decoder.finish).map(&:to_h)
  end

  def test_every_chunking_and_line_ending_gives_the_same_events
    ["\n", "\r\n", "\r"].each do |separator|
      text = [": keepalive", "event: delta", 'data: {"a":', 'data:  "é"}', "", "data: tail"].join(separator)
      (1..text.bytesize).each do |size|
        expected = [
          { event: "delta", data: "{\"a\":\n \"é\"}",
            raw: [": keepalive", "event: delta", 'data: {"a":', 'data:  "é"}'] },
          { event: nil, data: "tail", raw: ["data: tail"] }
        ]

        assert_equal expected, decode(text, size), "#{separator.inspect} in pieces of #{size}"
      end
    end
  end

  def test_a_crlf_split_across_chunks_does_not_end_an_event
    decoder = TLRuby::LLM::SSEDecoder.new

    assert_empty decoder.push("data: a\r")
    assert_equal ["a\nb"], decoder.push("\ndata: b\r\n\r\n").map(&:data)
  end

  def test_an_empty_event_name_is_not_carried_into_the_next_event
    assert_equal [{ event: nil, data: "x", raw: ["data: x"] }], decode("event:\n\ndata: x\n\n", 64)
  end

  def test_comment_lines_of_events_without_data_are_dropped
    assert_equal [{ event: nil, data: "x", raw: ["data: x"] }], decode(": ping\n\ndata: x\n\n", 64)
  end
end

class AnthropicTest < Minitest::Test
  LLM = TLRuby::LLM
  Tool = Data.define(:name, :description, :parameters)
  THINKING = [{ type: "thinking", thinking: "", signature: "" },
              { type: "thinking_delta", thinking: "음..." },
              { type: "signature_delta", signature: "SIG123" }].freeze
  OVERLOADED = { type: "error", error: { type: "overloaded_error", message: "Overloaded" } }.freeze

  def user(content) = LLM::UserMessage.new(content: content)

  def assistant(*content, stop_reason: "toolUse", model: "claude-opus-5-5")
    LLM::AssistantMessage.new(model: model, content: content, stop_reason: stop_reason)
  end

  def result(id, content, is_error: false)
    LLM::ToolResultMessage.new(tool_call_id: id, tool_name: "read", content: content, is_error: is_error)
  end

  def call(id) = LLM::ToolCall.new(id: id, name: "read", arguments: { "path" => "a" })

  def with_client(url, api_key: "test-key")
    http = LLM::HTTP.new
    begin
      yield LLM::Anthropic.new(api_key: api_key, base_url: url, http: http)
    ensure
      http.close
    end
  end

  # Streams one request against scripted replies.
  # Returns the final message, the events and the requests the server got.
  def stream(*replies, messages: [user("hi")], api_key: "test-key", **options)
    events = []
    FakeLLM.run(*replies) do |url, server|
      with_client(url, api_key: api_key) do |client|
        request = LLM::Request.new(model: "claude-opus-5-5", messages: messages, **options)
        message = client.stream(request) { |event| events << event.to_h }
        return [message, events, server.requests]
      end
    end
  end

  def types(events) = events.map { |event| event[:type] }

  def content(message) = message.to_h[:content]

  # The messages of the request the server got for a conversation.
  def sent(messages)
    _, _, requests = stream(FakeLLM.reply(FakeLLM.text_events("ok")), messages: messages)
    requests.first.json.fetch("messages")
  end

  def assert_failed(message, events, text)
    assert_equal "error", message.stop_reason
    assert_equal text, message.error_message
    assert_equal "error", events.last[:type]
    assert_equal "error", events.last[:reason]
    assert_equal text, events.last[:error][:errorMessage]
  end

  def test_a_text_only_answer_gives_pi_events_and_a_session_message
    message, events, requests = stream(FakeLLM.reply(FakeLLM.text_events("Hel", "lo")))

    assert_equal %w[start text_start text_delta text_delta text_end done], types(events)
    assert_equal({ type: "text_delta", contentIndex: 0, delta: "Hel" }, events[2].except(:partial))
    assert_equal "Hello", events[4][:content]
    assert_equal "stop", events.last[:reason]
    assert_equal message.to_h, events.last[:message]

    saved = message.to_h
    assert_operator saved.delete(:timestamp), :>, 1_700_000_000_000
    assert_operator saved.delete(:durationMs), :>=, 0
    assert_equal({ role: "assistant", content: [{ type: "text", text: "Hello" }], api: "anthropic-messages",
                   provider: "anthropic", model: "claude-opus-5-5", responseId: "msg_test",
                   usage: { input: 12, output: 5, cacheRead: 0, cacheWrite: 0, cacheWrite1h: 0, totalTokens: 17,
                            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
                   stopReason: "stop", rawStopReason: "end_turn" }, saved)
    assert_equal 1, requests.size
  end

  def test_the_request_is_the_one_pi_sends
    tool = Tool.new(name: "read", description: "Reads a file",
                    parameters: { "type" => "object", "properties" => { "path" => { "type" => "string" } },
                                  "required" => ["path"] })
    _, _, requests = stream(FakeLLM.reply(FakeLLM.text_events("ok")), system_prompt: "Be brief.", tools: [tool])
    request = requests.first
    cache = { "type" => "ephemeral" }

    assert_equal "POST /v1/messages HTTP/1.1", request.request_line
    assert_equal "test-key", request.headers["x-api-key"]
    assert_equal "2023-06-01", request.headers["anthropic-version"]
    assert_equal "application/json", request.headers["content-type"]
    assert_equal({ "model" => "claude-opus-5-5", "max_tokens" => 64_000, "stream" => true,
                   "system" => [{ "type" => "text", "text" => "Be brief.", "cache_control" => cache }],
                   "messages" => [{ "role" => "user",
                                    "content" => [{ "type" => "text", "text" => "hi", "cache_control" => cache }] }],
                   "tools" => [{ "name" => "read", "description" => "Reads a file", "eager_input_streaming" => true,
                                 "input_schema" => tool.parameters, "cache_control" => cache }] }, request.json)
  end

  def test_a_base_url_with_a_path_keeps_it
    FakeLLM.run(text: "ok") do |url, server|
      with_client("#{url}/proxy/") do |client|
        client.stream(LLM::Request.new(model: "m", messages: [user("hi")]))
      end

      assert_equal "POST /proxy/v1/messages HTTP/1.1", server.requests.first.request_line
    end
  end

  def test_tool_arguments_that_arrive_in_pieces_are_assembled
    pieces = ['{"pa', 'th": "/tm', 'p/a", "limit": 2', "0}"]
    deltas = pieces.map { |piece| { type: "input_json_delta", partial_json: piece } }
    events = [FakeLLM.message_start,
              *FakeLLM.block(0, { type: "tool_use", id: "toolu_01", name: "read", input: {} }, *deltas),
              *FakeLLM.message_end("tool_use")]
    message, seen, = stream(FakeLLM.reply(events))

    assert_equal %w[start toolcall_start toolcall_delta toolcall_delta toolcall_delta toolcall_delta
                    toolcall_end done], types(seen)
    assert_equal(pieces, seen[2..5].map { |event| event[:delta] })
    partials = seen[2..5].map { |event| event[:partial][:content][0][:arguments] }
    assert_equal [{}, { "path" => "/tm" }, { "path" => "/tmp/a", "limit" => 2 }, { "path" => "/tmp/a", "limit" => 20 }],
                 partials
    expected = { type: "toolCall", id: "toolu_01", name: "read", arguments: { "path" => "/tmp/a", "limit" => 20 } }
    assert_equal expected, seen[6][:toolCall]
    assert_equal [expected], content(message)
    assert_equal "toolUse", message.stop_reason
    assert_equal "toolUse", seen.last[:reason]
  end

  def test_signatures_and_call_ids_are_sent_back_with_the_next_request
    events = [FakeLLM.message_start,
              *FakeLLM.block(0, *THINKING),
              *FakeLLM.block(1, { type: "redacted_thinking", data: "SECRET" }),
              *FakeLLM.block(2, { type: "tool_use", id: "toolu_01", name: "read", input: {} },
                             { type: "input_json_delta", partial_json: '{"path":"a"}' }),
              *FakeLLM.message_end("tool_use")]
    message, seen, = stream(FakeLLM.reply(events))

    assert_equal %w[start thinking_start thinking_delta thinking_end thinking_start thinking_end
                    toolcall_start toolcall_delta toolcall_end done], types(seen)
    assert_equal "음...", seen[3][:content]
    assert_equal [{ type: "thinking", thinking: "음...", thinkingSignature: "SIG123" },
                  { type: "thinking", thinking: "[Reasoning redacted]", thinkingSignature: "SECRET", redacted: true },
                  { type: "toolCall", id: "toolu_01", name: "read", arguments: { "path" => "a" } }], content(message)

    messages = sent([user("hi"), message, result("toolu_01", [LLM::Text.new("done")])])

    assert_equal({ "role" => "assistant", "content" => [
                   { "type" => "thinking", "thinking" => "음...", "signature" => "SIG123" },
                   { "type" => "redacted_thinking", "data" => "SECRET" },
                   { "type" => "tool_use", "id" => "toolu_01", "name" => "read", "input" => { "path" => "a" } }
                 ] }, messages[1])
    assert_equal "toolu_01", messages[2]["content"][0]["tool_use_id"]
  end

  def test_a_signed_thinking_block_survives_a_relabelled_response_model
    events = [FakeLLM.message_start(model: "proxy/other"), *FakeLLM.block(0, *THINKING), *FakeLLM.message_end]
    message, = stream(FakeLLM.reply(events))

    assert_equal "claude-opus-5-5", message.model
    assert_equal "proxy/other", message.to_h[:responseModel]
    assert_equal "thinking", sent([user("hi"), message, user("more")])[1]["content"][0]["type"]
  end

  def test_thinking_from_another_model_is_left_out_and_long_call_ids_are_cleaned
    old = assistant(LLM::Thinking.new("secret", signature: "OLD"), LLM::Text.new("said"), call("call|1:#{"x" * 80}"),
                    model: "claude-haiku-4-5")
    messages = sent([user("hi"), old, user("more")])
    cleaned = "call_1_#{"x" * 57}"

    assert_equal(%w[text tool_use], messages[1]["content"].map { |block| block["type"] })
    assert_equal cleaned, messages[1]["content"][1]["id"]
    assert_equal cleaned, messages[2]["content"][0]["tool_use_id"]
  end

  def test_images_in_the_input_are_sent_as_base64_blocks
    image = LLM::Image.new(data: "aGVsbG8=", mime_type: "image/png")
    source = { "type" => "base64", "media_type" => "image/png", "data" => "aGVsbG8=" }
    messages = sent([user([LLM::Text.new("what is this"), image]), assistant(call("t1"), call("t2")),
                     result("t1", [image]), result("t2", [image, LLM::Text.new("boom")], is_error: true)])

    assert_equal [{ "type" => "text", "text" => "what is this" }, { "type" => "image", "source" => source }],
                 messages[0]["content"]
    first, second, label, attached = messages[2]["content"]
    assert_equal [{ "type" => "text", "text" => "(see attached image)" }, { "type" => "image", "source" => source }],
                 first["content"]
    assert_equal "(image attached after the tool results)\nboom", second["content"]
    assert second["is_error"]
    assert_equal "Images from the error result of tool call t2 (read):", label["text"]
    assert_equal({ "type" => "image", "source" => source, "cache_control" => { "type" => "ephemeral" } }, attached)
  end

  def test_an_empty_answer_is_an_empty_message
    message, events, = stream(FakeLLM.reply([FakeLLM.message_start, *FakeLLM.message_end]))

    assert_equal %w[start done], types(events)
    assert_empty content(message)
    assert_equal "stop", message.stop_reason
    assert_nil message.error_message
  end

  def test_a_response_with_no_events_is_an_error
    message, events, = stream(FakeLLM.raw)

    assert_failed message, events, "Anthropic stream ended without a stop reason"
  end

  def test_a_tool_call_without_a_result_gets_pi_s_synthetic_result
    missing = lambda do |id|
      { "type" => "tool_result", "tool_use_id" => id, "content" => "No result provided", "is_error" => true }
    end
    interrupted = sent([user("hi"), assistant(call("t1"), call("t2")), result("t2", [LLM::Text.new("done")]),
                        user("go on")])

    assert_equal(%w[t2 t1], interrupted[2]["content"].map { |block| block["tool_use_id"] })
    assert_equal missing.call("t1"), interrupted[2]["content"][1]

    at_the_end = sent([user("hi"), assistant(call("t3"))])

    assert_equal missing.call("t3").merge("cache_control" => { "type" => "ephemeral" }), at_the_end[2]["content"][0]
  end

  def test_failed_and_aborted_turns_are_not_replayed
    messages = sent([user("hi"), assistant(call("t1"), stop_reason: "error"),
                     assistant(LLM::Text.new("half"), stop_reason: "aborted"), user("again")])

    assert_equal(%w[user user], messages.map { |message| message["role"] })
  end

  def test_a_stream_that_stops_before_message_stop_is_an_error
    events = [FakeLLM.message_start, *FakeLLM.text_block(0, "half")].first(3)
    message, seen, = stream(FakeLLM.reply(events))

    assert_failed message, seen, "Anthropic stream ended before message_stop"
    assert_equal [{ type: "text", text: "half" }], content(message)
  end

  def test_a_connection_cut_mid_stream_is_an_error_that_keeps_what_arrived
    events = [FakeLLM.message_start, *FakeLLM.text_block(0, "half")].first(3)
    message, seen, requests = stream(FakeLLM.reply(events, finish: :truncate))

    assert_failed message, seen, "end of file reached"
    assert_equal [{ type: "text", text: "half" }], content(message)
    assert_equal 1, requests.size
  end

  def test_http_401_is_an_error_with_the_status_and_the_body
    body = JSON.generate(type: "error", error: { type: "authentication_error", message: "invalid x-api-key" })
    message, events, requests = stream(FakeLLM.raw(body, status: 401))

    assert_failed message, events, "401 #{body}"
    assert_equal ["error"], types(events)
    assert_equal 1, requests.size
  end

  def test_a_status_without_a_body_is_still_reported
    message, events, = stream(FakeLLM.raw(status: 503))

    assert_failed message, events, "503 status code (no body)"
  end

  def test_an_error_event_inside_the_stream_stops_it
    message, events, = stream(FakeLLM.reply([FakeLLM.message_start, OVERLOADED]))

    assert_failed message, events, JSON.generate(OVERLOADED)
    assert_equal %w[start error], types(events)
  end

  def test_the_server_s_error_words_are_in_the_message
    message, = stream(FakeLLM.reply([OVERLOADED]))

    assert_includes message.error_message, "Overloaded"
  end

  def test_broken_json_pieces_are_repaired
    broken_delta = '{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta",' \
                   "\"partial_json\":\"{\\\"path\\\":\\\"A\\H\\\",\\\"text\\\":\\\"col1\tcol2\\\"}\"}}"
    start, block_start, block_stop = [FakeLLM.message_start,
                                      *FakeLLM.block(0, { type: "tool_use", id: "toolu_test", name: "edit",
                                                          input: {} })].map { |event| FakeLLM.sse(event) }
    finish = FakeLLM.message_end("tool_use").map { |event| FakeLLM.sse(event) }
    message, = stream(FakeLLM.raw(start, block_start, "event: content_block_delta\ndata: #{broken_delta}\n\n",
                                  block_stop, *finish))

    assert_equal "toolUse", message.stop_reason
    assert_equal({ "path" => "A\\H", "text" => "col1\tcol2" }, content(message)[0][:arguments])
    assert_nil content(message)[0][:argumentsError]
  end

  def test_tool_arguments_that_cannot_be_repaired_are_reported_not_guessed
    ['{"path": "a"', "[1]"].each do |broken|
      events = [FakeLLM.message_start,
                *FakeLLM.block(0, { type: "tool_use", id: "t", name: "read", input: {} },
                               { type: "input_json_delta", partial_json: broken }),
                *FakeLLM.message_end("tool_use")]
      message, = stream(FakeLLM.reply(events))
      call = content(message)[0]

      assert_empty call[:arguments], broken
      assert call[:argumentsError].end_with?("\n\nReceived arguments:\n#{broken}"), call[:argumentsError]
    end
  end

  def test_a_key_the_server_echoes_is_in_no_error
    key = "sk-ant-secret-0123456789abcdefghijklmnopqrstuvwxyz"
    refused = FakeLLM.raw(JSON.generate(type: "error", error: { message: "invalid x-api-key #{key}" }), status: 401)
    # The JSON parser quotes only the start of what it cannot read.
    broken = ["event: error\ndata: bad key #{key}\n\n", "event: message_start\ndata: #{key}\n\n",
              "event: message_start\ndata: {\"a\": #{key}}\n\n"].map { |body| FakeLLM.raw(body) }
    [refused, *broken].each do |reply|
      message, = stream(reply, api_key: key)

      assert_equal "error", message.stop_reason
      assert_includes message.error_message, "[redacted]"
      refute_includes message.error_message, "sk-ant-s"
    end
  end

  def test_an_event_that_is_not_json_is_an_error_that_shows_it
    message, events, = stream(FakeLLM.raw("event: message_start\ndata: {oops\n\n"))

    assert_equal "error", message.stop_reason
    assert message.error_message.start_with?("Could not parse Anthropic SSE event message_start: ")
    assert_includes message.error_message, "data={oops; raw=event: message_start\\ndata: {oops"
    assert_equal ["start", "error"], types(events)
  end

  def test_hangul_cut_at_every_byte_of_a_chunk_boundary_stays_whole
    body = FakeLLM.text_events("안녕하세요, 한글", "입니다").map { |event| FakeLLM.sse(event) }.join
    message, events, = stream(FakeLLM.raw(*body.bytes.map { |byte| byte.chr }))

    assert_equal [{ type: "text", text: "안녕하세요, 한글입니다" }], content(message)
    assert_equal ["안녕하세요, 한글", "입니다"], events.filter_map { |event| event[:delta] }
    assert_equal Encoding::UTF_8, message.content[0].text.encoding
  end

  # Runs outside this process, so that the RBS runtime check, which adds its own
  # time to every call, is never part of what is measured.
  PARSE_AND_TIME = <<~RUBY
    require "tlruby/llm/anthropic"
    http = TLRuby::LLM::HTTP.new
    client = TLRuby::LLM::Anthropic.new(api_key: "test-key", base_url: ARGV.fetch(0), http: http)
    request = TLRuby::LLM::Request.new(model: "m", messages: [TLRuby::LLM::UserMessage.new(content: "hi")])
    deltas = 0
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    message = client.stream(request) { |event| deltas += 1 if event.type == "text_delta" }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    puts deltas, message.content.fetch(0).text.length, elapsed
  RUBY

  def test_twenty_thousand_pieces_parse_within_a_second
    reply = FakeLLM.raw(FakeLLM.text_events(*Array.new(20_000, "word ")).map { |event| FakeLLM.sse(event) }.join)
    FakeLLM.run(reply) do |url|
      library = File.expand_path("../../lib", __dir__)
      out, status = Open3.capture2e(RbConfig.ruby, "-I", library, "-e", PARSE_AND_TIME, url)

      assert status.success?, out
      deltas, length, elapsed = out.split
      assert_equal ["20000", "100000"], [deltas, length], out
      assert_time(elapsed.to_f, :<, 1.0)
    end
  end

  def test_content_already_in_a_block_start_is_kept
    events = [FakeLLM.message_start,
              *FakeLLM.block(0, { type: "text", text: "Initial text" }, { type: "text_delta", text: " plus delta" }),
              *FakeLLM.block(1, { type: "thinking", thinking: "Initial thinking", signature: "initial signature" },
                             { type: "thinking_delta", thinking: " plus delta" },
                             { type: "signature_delta", signature: " plus delta" }),
              *FakeLLM.message_end]
    message, = stream(FakeLLM.reply(events))

    assert_equal [{ type: "text", text: "Initial text plus delta" },
                  { type: "thinking", thinking: "Initial thinking plus delta",
                    thinkingSignature: "initial signature plus delta" }], content(message)
  end

  def stop_with(reason, **details)
    delta = { type: "message_delta", delta: { stop_reason: reason, **details }, usage: { output_tokens: 1 } }
    stream(FakeLLM.reply([FakeLLM.message_start, delta, { type: "message_stop" }]))
  end

  def test_stop_reasons_are_mapped_as_pi_maps_them
    expected = { "end_turn" => "stop", "max_tokens" => "length", "tool_use" => "toolUse",
                 "pause_turn" => "stop", "stop_sequence" => "stop" }
    expected.each do |raw, mapped|
      message, = stop_with(raw)

      assert_equal [mapped, raw], [message.stop_reason, message.to_h[:rawStopReason]]
    end
  end

  def test_a_refusal_keeps_the_explanation
    message, events, = stop_with("refusal", stop_details: { type: "refusal", explanation: "Not this one." })

    assert_failed message, events, "Not this one."
    assert_equal "refusal", message.to_h[:rawStopReason]
    assert_failed(*stop_with("refusal").first(2), "The model refused to complete the request")
  end

  def test_sensitive_and_unknown_stop_reasons_are_errors
    assert_failed(*stop_with("sensitive").first(2), "Provider stopped with: sensitive")
    assert_failed(*stop_with("brand_new").first(2), "Unhandled stop reason: brand_new")
  end

  def test_a_message_delta_without_usage_keeps_the_counts
    delta = { type: "message_delta", delta: { stop_reason: "end_turn" } }
    events = [FakeLLM.message_start, *FakeLLM.text_block(0, "Hello"), delta, { type: "message_stop" }]
    message, = stream(FakeLLM.reply(events))
    usage = message.to_h[:usage]

    assert_equal [12, 13], [usage[:input], usage[:totalTokens]]
  end

  def test_cache_and_thinking_token_counts_are_kept
    start = FakeLLM.message_start({ input_tokens: 3, output_tokens: 1, cache_read_input_tokens: 7,
                                    cache_creation_input_tokens: 5,
                                    cache_creation: { ephemeral_1h_input_tokens: 2 } })
    finish = FakeLLM.message_end("end_turn", { output_tokens: 9, input_tokens: nil,
                                               output_tokens_details: { thinking_tokens: 4 } })
    message, = stream(FakeLLM.reply([start, *finish]))

    assert_equal({ input: 3, output: 9, cacheRead: 7, cacheWrite: 5, cacheWrite1h: 2, reasoning: 4, totalTokens: 24 },
                 message.to_h[:usage].except(:cost))
  end

  def test_unknown_events_are_ignored_even_after_message_stop
    body = FakeLLM.text_events("Hello").map { |event| FakeLLM.sse(event) }
    message, = stream(FakeLLM.raw("event: ping\ndata: {}\n\n", *body, "event: done\ndata: [DONE]\n\n",
                                  "event: proxy.stats\ndata: not json\n\n"))

    assert_equal "stop", message.stop_reason
    assert_equal [{ type: "text", text: "Hello" }], content(message)
  end

  def test_without_an_api_key_nothing_is_sent
    [nil, "", " \n"].each do |key|
      message, events, requests = stream(FakeLLM.raw, api_key: key)

      assert_failed message, events, "No API key for provider: anthropic"
      assert_empty requests
    end
  end

  def test_a_key_that_cannot_be_a_header_is_not_printed
    message, _, requests = stream(FakeLLM.raw, api_key: "sk-secret\r\nx: y")

    assert_equal "ANTHROPIC_API_KEY must be a single line", message.error_message
    assert_empty requests

    _, _, requests = stream(FakeLLM.reply(FakeLLM.text_events("ok")), api_key: "test-key\n")

    assert_equal "test-key", requests.first.headers["x-api-key"]
  end

  def test_the_built_in_plugin_provides_the_connection_and_takes_it_back
    FakeLLM.run(text: "ok") do |url, server|
      kernel = TLRuby::Kernel.new
      env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
      kernel.load(LLM::ClientPlugin.new(env))
      client = kernel.service("llm")
      request = LLM::Request.new(model: "m", messages: [user("hi")])
      2.times { client.stream(request) }

      assert_equal 1, server.connections
      assert kernel.unload("anthropic")
      assert_raises(TLRuby::Kernel::PluginError) { kernel.service("llm") }

      client.stream(request)

      assert_equal 2, server.connections, "unloading closes the kept connection"
      assert kernel.failures.empty?
    end
  end

  def test_prompt_cache_key_maps_to_anthropic_metadata_and_loopback_session_header
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-proxy-session"
    _, _, requests = stream(FakeLLM.reply(FakeLLM.text_events("ok")), prompt_cache_key: "sess-anthro-1")
    req = requests.first

    refute req.json.key?("prompt_cache_key"), "Anthropic rejects unknown top-level prompt_cache_key"
    assert_equal({ "user_id" => "sess-anthro-1" }, req.json["metadata"])
    assert_equal "sess-anthro-1", req.headers["x-proxy-session"]

    _, _, blank_requests = stream(FakeLLM.reply(FakeLLM.text_events("ok")), prompt_cache_key: "   ")
    refute blank_requests.first.json.key?("metadata")
    assert_nil blank_requests.first.headers["x-proxy-session"]
  ensure
    prev.nil? ? ENV.delete("TLRUBY_PROXY_SESSION_HEADER") : ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev
  end

  def test_loopback_session_header_supports_ipv6_and_guards_host_and_crlf
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-proxy-session"
    req = TLRuby::LLM::Request.new(model: "claude-test", messages: [], prompt_cache_key: "sess-v6")
    ipv6 = TLRuby::LLM::Anthropic.new(api_key: "k", http: TLRuby::LLM::HTTP.allocate, base_url: "http://[::1]:4000")
    remote = TLRuby::LLM::Anthropic.new(api_key: "k", http: TLRuby::LLM::HTTP.allocate, base_url: "https://api.anthropic.com")
    crlf_req = TLRuby::LLM::Request.new(model: "claude-test", messages: [], prompt_cache_key: "sess\r\nx-bad: 1")

    assert_equal "sess-v6", ipv6.send(:headers, req)["x-proxy-session"]
    assert_nil remote.send(:headers, req)["x-proxy-session"]
    assert_nil ipv6.send(:headers, crlf_req)["x-proxy-session"]
  ensure
    prev.nil? ? ENV.delete("TLRUBY_PROXY_SESSION_HEADER") : ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev
  end
end
