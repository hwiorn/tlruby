# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tlruby/llm/text_tool_parser"

class TextToolParserTest < Minitest::Test
  def parse_stream(text, slice_size: 4)
    texts = +""
    tools = []
    current = nil
    parser = TLRuby::LLM::TextToolParser.new(
      on_text: ->(piece) { texts << piece },
      on_tool_start: ->(id, name) { current = { id: id, name: name, json: +"" } },
      on_tool_delta: ->(json) { current[:json] << json },
      on_tool_end: -> { tools << current; current = nil }
    )
    text.chars.each_slice(slice_size) { |slice| parser.push(slice.join) }
    parser.finish
    [texts, tools, parser.tool_calls_count]
  end

  def test_parses_version_message_tool_and_suppresses_hallucinated_results
    stream = <<~XML
      <version>2</version>
      <message>
      Shell results keep coming back unavailable, but a direct file read works.
      </message>
      <tool>
      <name>read</name>
      <path>/Users/gglee/my-crust-assistant/CLAUDE.md</path>
      <limit>40</limit>
      </tool>
      <result>File exists and is readable.
      </result>
      </tool>
      <tool>
      <name>read</name>
      <path>/Users/gglee/my-crust-assistant/handoff</path>
      <limit>60</limit>
      </tool>
      <error>Error: EISDIR or not a file
      </error>
      </tool>
    XML

    texts, tools, count = parse_stream(stream, slice_size: 3)
    assert_equal 2, count
    assert_equal "Shell results keep coming back unavailable, but a direct file read works.", texts.strip
    assert_equal "read", tools[0][:name]
    assert_equal({ "path" => "/Users/gglee/my-crust-assistant/CLAUDE.md", "limit" => 40 }, JSON.parse(tools[0][:json]))
    assert_equal "read", tools[1][:name]
    assert_equal({ "path" => "/Users/gglee/my-crust-assistant/handoff", "limit" => 60 }, JSON.parse(tools[1][:json]))
  end

  def test_handles_truncated_error_after_tool
    stream = "<version>2</version>\n<message>\nReading file.\n</message>\n<tool>\n<name>read</name>\n<path>/tmp/a.md</path>\n</tool>\n<error>\nError: File not found: /tmp/a"
    texts, tools, count = parse_stream(stream, slice_size: 2)
    assert_equal 1, count
    assert_equal "Reading file.", texts.strip
    assert_equal({ "path" => "/tmp/a.md" }, JSON.parse(tools[0][:json]))
  end

  def test_preserves_normal_angle_brackets_and_korean_text
    stream = "한글 테스트: a < b 이고 <div>태그</div>는 유지됩니다."
    texts, tools, count = parse_stream(stream, slice_size: 5)
    assert_equal 0, count
    assert_empty tools
    assert_equal stream, texts
  end

  def test_parses_qwen_tool_call_json_and_function_parameter_formats
    stream = <<~XML
      <tool_call>
      {"name": "bash", "arguments": {"command": "echo 안녕하세요"}}
      </tool_call>
      <tool_call>
      <function=read>
      <parameter=path>/tmp/test.rb</parameter>
      </function>
      </tool_call>
    XML

    texts, tools, count = parse_stream(stream, slice_size: 4)
    assert_equal 2, count
    assert_equal "", texts.strip
    assert_equal "bash", tools[0][:name]
    assert_equal({ "command" => "echo 안녕하세요" }, JSON.parse(tools[0][:json]))
    assert_equal "read", tools[1][:name]
    assert_equal({ "path" => "/tmp/test.rb" }, JSON.parse(tools[1][:json]))
  end

  def test_parses_llama_python_tag_function_and_tool_calls_array
    stream = <<~TEXT
      <|python_tag|>{"name": "read", "parameters": {"path": "/tmp/a.rb"}}<|eom_id|>
      <|python_tag|>bash(command="ls -la", timeout=5)<|eot_id|>
      [TOOL_CALLS] [{"name": "read", "arguments": {"path": "/tmp/b.rb"}}]
    TEXT

    _texts, tools, count = parse_stream(stream, slice_size: 3)
    assert_equal 3, count
    assert_equal "read", tools[0][:name]
    assert_equal({ "path" => "/tmp/a.rb" }, JSON.parse(tools[0][:json]))
    assert_equal "bash", tools[1][:name]
    assert_equal({ "command" => "ls -la", "timeout" => 5 }, JSON.parse(tools[1][:json]))
    assert_equal "read", tools[2][:name]
    assert_equal({ "path" => "/tmp/b.rb" }, JSON.parse(tools[2][:json]))
  end

  def test_parses_gemma_call_and_tool_code_and_preserves_markdown
    stream = <<~TEXT
      일반 텍스트 [링크](https://example.com) 및 `인라인 코드` 유지.
      <|tool_call>call:read{path:<|"|>/tmp/한글.md<|"|>,limit:20}<tool_call|>
      <start_of_turn>call:bash{command:<escape>echo hi<escape>}<end_of_turn>
      ```tool_code
      read(path="/tmp/c.rb", limit=10)
      ```
    TEXT

    texts, tools, count = parse_stream(stream, slice_size: 3)
    assert_equal 3, count
    assert_equal "일반 텍스트 [링크](https://example.com) 및 `인라인 코드` 유지.", texts.strip
    assert_equal({ "path" => "/tmp/한글.md", "limit" => 20 }, JSON.parse(tools[0][:json]))
    assert_equal({ "command" => "echo hi" }, JSON.parse(tools[1][:json]))
    assert_equal({ "path" => "/tmp/c.rb", "limit" => 10 }, JSON.parse(tools[2][:json]))
  end

  def test_recovers_broken_or_truncated_tool_calls_and_bare_gemma_call
    stream1 = "<tool_call>\n{\"name\": \"read\", \"arguments\": {\"path\": \"/tmp/broken.md\""
    texts1, tools1, count1 = parse_stream(stream1, slice_size: 4)
    assert_equal 1, count1
    assert_equal "", texts1
    assert_equal "read", tools1[0][:name]
    assert_equal({ "path" => "/tmp/broken.md" }, JSON.parse(tools1[0][:json]))

    stream2 = "<tool>\n<name>read</name>\n<path>/tmp/unclosed.md"
    texts2, tools2, count2 = parse_stream(stream2, slice_size: 3)
    assert_equal 1, count2
    assert_equal "", texts2
    assert_equal({ "path" => "/tmp/unclosed.md" }, JSON.parse(tools2[0][:json]))

    stream3 = "call: please check\ncall:read{path:<escape>/tmp/bare.md<escape>}"
    texts3, tools3, count3 = parse_stream(stream3, slice_size: 3)
    assert_equal 1, count3
    assert_equal "call: please check\n", texts3
    assert_equal({ "path" => "/tmp/bare.md" }, JSON.parse(tools3[0][:json]))
  end

  def test_parses_deepseek_dsml_fullwidth_and_ascii_and_truncated
    dsml = <<~DSML
      Checking files.<｜DSML｜function_calls>
      <｜DSML｜invoke name="read">
      <｜DSML｜parameter name="path" string="true">/Users/gglee/app.rb</｜DSML｜parameter>
      <｜DSML｜parameter name="limit" string="false">40</｜DSML｜parameter>
      </｜DSML｜invoke>
      <｜DSML｜invoke name="grep">
      <｜DSML｜parameter name="pattern" string="true">1234</｜DSML｜parameter>
      <｜DSML｜parameter name="recursive" string="false">true</｜DSML｜parameter>
      </｜DSML｜invoke>
      </｜DSML｜function_calls><｜DSML｜function_results>ignored</｜DSML｜function_results><｜end▁of▁sentence｜>
    DSML

    texts, tools, count = parse_stream(dsml, slice_size: 4)
    assert_equal 2, count
    assert_equal "Checking files.", texts.strip
    assert_equal "read", tools[0][:name]
    assert_equal({ "path" => "/Users/gglee/app.rb", "limit" => 40 }, JSON.parse(tools[0][:json]))
    assert_equal "grep", tools[1][:name]
    assert_equal({ "pattern" => "1234", "recursive" => true }, JSON.parse(tools[1][:json]))

    # ASCII pipe DSML + truncated mid-parameter recovery
    trunc = '<|DSML|function_calls><|DSML|invoke name="bash"><|DSML|parameter name="command" string="true">ls -la'
    texts2, tools2, count2 = parse_stream(trunc, slice_size: 5)
    assert_equal 1, count2
    assert_equal "", texts2
    assert_equal "bash", tools2[0][:name]
    assert_equal({ "command" => "ls -la" }, JSON.parse(tools2[0][:json]))
  end

  def test_parses_glm_kimi_minimax_harmony_and_inline_thinking
    # GLM-4.5/4.7
    glm = "<tool_call>read<arg_key>path</arg_key><arg_value>/tmp/glm.rb</arg_value><arg_key>limit</arg_key><arg_value>20</arg_value></tool_call>"
    _, tools_g, count_g = parse_stream(glm, slice_size: 3)
    assert_equal 1, count_g
    assert_equal "read", tools_g[0][:name]
    assert_equal({ "path" => "/tmp/glm.rb", "limit" => 20 }, JSON.parse(tools_g[0][:json]))

    # Kimi-K2
    kimi = '<|tool_calls_section_begin|><|tool_call_begin|>functions.bash:0<|tool_call_argument_begin|>{"command":"pwd"}<|tool_call_end|><|tool_calls_section_end|>'
    _, tools_k, count_k = parse_stream(kimi, slice_size: 4)
    assert_equal 1, count_k
    assert_equal "bash", tools_k[0][:name]
    assert_equal({ "command" => "pwd" }, JSON.parse(tools_k[0][:json]))

    # MiniMax
    mm = '<minimax:tool_call><invoke name="ls"><parameter name="path">/tmp</parameter></invoke></minimax:tool_call>'
    _, tools_m, count_m = parse_stream(mm, slice_size: 5)
    assert_equal 1, count_m
    assert_equal "ls", tools_m[0][:name]
    assert_equal({ "path" => "/tmp" }, JSON.parse(tools_m[0][:json]))

    # OpenAI Harmony + inline thinking callback
    think_buf = +""
    text_buf = +""
    harmony_tools = []
    parser = TLRuby::LLM::TextToolParser.new(
      on_text: ->(t) { text_buf << t },
      on_thinking: ->(t) { think_buf << t },
      on_tool_start: ->(_id, name) { harmony_tools << { name: name, json: +"" } },
      on_tool_delta: ->(j) { harmony_tools.last[:json] << j },
      on_tool_end: -> {}
    )
    stream = '<|channel|>analysis<|message|>plan step<|end|>' \
             '<|channel|>commentary to=functions.bash <|constrain|>json<|message|>{"command":"echo ok"}<|call|>' \
             '<|channel|>final<|message|>All set!<|end|>'
    stream.chars.each_slice(3) { |s| parser.push(s.join) }
    parser.finish
    assert_equal "plan step", think_buf
    assert_equal "All set!", text_buf
    assert_equal 1, parser.tool_calls_count
    assert_equal "bash", harmony_tools[0][:name]
    assert_equal({ "command" => "echo ok" }, JSON.parse(harmony_tools[0][:json]))

    # Inline <think> / <｜thought｜> tags
    think2 = +""
    text2 = +""
    p2 = TLRuby::LLM::TextToolParser.new(
      on_text: ->(t) { text2 << t },
      on_thinking: ->(t) { think2 << t },
      on_tool_start: ->(_id, _name) {},
      on_tool_delta: ->(_j) {},
      on_tool_end: -> {}
    )
    "<think>deep check</think>Answer<｜thought｜>extra</｜thought｜>!".chars.each_slice(2) { |s| p2.push(s.join) }
    p2.finish
    assert_equal "deep checkextra", think2
    assert_equal "Answer!", text2
  end

  def test_parses_mistral_devstral_seed_granite_llama_list_and_protocol_cost
    # Mistral / Devstral v11+ [TOOL_CALLS]name[ARGS]{...} + [THINK]...[/THINK]
    think_m = +""
    text_m = +""
    m_tools = []
    pm = TLRuby::LLM::TextToolParser.new(
      on_text: ->(t) { text_m << t },
      on_thinking: ->(t) { think_m << t },
      on_tool_start: ->(_id, name) { m_tools << { name: name, json: +"" } },
      on_tool_delta: ->(j) { m_tools.last[:json] << j },
      on_tool_end: -> {}
    )
    mistral = '[THINK]inspect[/THINK][TOOL_CALLS]read[ARGS]{"path":"/a.rb"}[TOOL_CALLS]bash[ARGS]{"command":"ls"}'
    mistral.chars.each_slice(4) { |s| pm.push(s.join) }
    pm.finish
    assert_equal "inspect", think_m
    assert_equal 2, pm.tool_calls_count
    assert_equal "read", m_tools[0][:name]
    assert_equal({ "path" => "/a.rb" }, JSON.parse(m_tools[0][:json]))
    assert_equal "bash", m_tools[1][:name]
    assert_equal({ "command" => "ls" }, JSON.parse(m_tools[1][:json]))

    # ByteDance Seed-OSS <seed:think> + <seed:tool_call>
    think_s = +""
    s_tools = []
    ps = TLRuby::LLM::TextToolParser.new(
      on_text: ->(_t) {},
      on_thinking: ->(t) { think_s << t },
      on_tool_start: ->(_id, name) { s_tools << { name: name, json: +"" } },
      on_tool_delta: ->(j) { s_tools.last[:json] << j },
      on_tool_end: -> {}
    )
    seed = "<seed:think>step</seed:think><seed:tool_call><function=grep><parameter=pattern>foo</parameter></function></seed:tool_call>"
    seed.chars.each_slice(5) { |s| ps.push(s.join) }
    ps.finish
    assert_equal "step", think_s
    assert_equal 1, ps.tool_calls_count
    assert_equal "grep", s_tools[0][:name]
    assert_equal({ "pattern" => "foo" }, JSON.parse(s_tools[0][:json]))

    # IBM Granite <|tool_call|>
    _, g_tools, g_count = parse_stream('<|tool_call|>[{"name":"ls","arguments":{"path":"/tmp"}}]<|end_of_text|>', slice_size: 4)
    assert_equal 1, g_count
    assert_equal "ls", g_tools[0][:name]
    assert_equal({ "path" => "/tmp" }, JSON.parse(g_tools[0][:json]))

    # Llama Pythonic multi-call list [fn1(k=v), fn2(k=v)]
    _, l_tools, l_count = parse_stream('<|python_tag|>[read(path="/a"), bash(command="pwd")]<|eom_id|>', slice_size: 4)
    assert_equal 2, l_count
    assert_equal "read", l_tools[0][:name]
    assert_equal "bash", l_tools[1][:name]

    # Protocol token cost extraction across OpenRouter / LiteLLM / BYOK / generic fields
    assert_in_delta 0.0042, TLRuby::LLM::Usage.billed_from({ "cost" => 0.0042 }), 1e-6
    assert_in_delta 0.015, TLRuby::LLM::Usage.billed_from({ "total_cost" => 0.015 }), 1e-6
    assert_in_delta 0.009, TLRuby::LLM::Usage.billed_from({ "is_byok" => true, "cost_details" => { "upstream_inference_cost" => 0.009 } }), 1e-6
    assert_in_delta 0.12, TLRuby::LLM::Usage.billed_from({ "cost" => { "total" => 0.12 } }), 1e-6
  end

  def test_parses_spaced_dsml_and_orphan_parameter_blocks_from_real_sessions
    # Exact pattern observed in real DeepSeek sessions: space after ｜DSML｜,
    # missing opening invoke tag, and closing </｜DSML｜ invoke></｜DSML｜ calls>.
    stream = <<~DSML
      Checking dir.<｜DSML｜ parameter name="description" string="true">List dir</｜DSML｜ parameter>
      <｜DSML｜ parameter name="command" string="true">ls -la</｜DSML｜ parameter>
      </｜DSML｜ invoke>
      </｜DSML｜ calls>
    DSML
    texts, tools, count = parse_stream(stream, slice_size: 4)
    assert_equal 1, count
    assert_equal "Checking dir.", texts.strip
    assert_equal "bash", tools[0][:name]
    assert_equal({ "description" => "List dir", "command" => "ls -la" }, JSON.parse(tools[0][:json]))

    # Stray non-tool DSML parameter (e.g. name="message") must be suppressed, never leaked raw.
    stray = 'Hi<｜DSML｜ parameter name="message" string="true">continue</｜DSML｜ parameter>'
    texts2, _tools2, count2 = parse_stream(stray, slice_size: 3)
    assert_equal 0, count2
    assert_equal "Hi", texts2
    refute_includes texts2, "DSML"

    # Full spaced DSML calls + invoke
    spaced = '<｜DSML｜ calls><｜DSML｜ invoke name="read"><｜DSML｜ parameter name="path" string="true">/x.rb</｜DSML｜ parameter></｜DSML｜ invoke></｜DSML｜ calls>'
    texts3, tools3, count3 = parse_stream(spaced, slice_size: 3)
    assert_equal 1, count3
    assert_equal "", texts3
    assert_equal "read", tools3[0][:name]
    assert_equal({ "path" => "/x.rb" }, JSON.parse(tools3[0][:json]))
  end

  def test_parses_tool_command_and_tool_use_blocks_from_real_sessions
    # Exact pattern observed in DeepSeek session log: <tool_command>\ntrue\n</tool_command>
    stream = "Checking...\n<tool_command>\ntrue\n</tool_command>\n<tool_output>ok</tool_output>"
    texts, tools, count = parse_stream(stream, slice_size: 4)
    assert_equal 1, count
    assert_equal "Checking...", texts.strip
    refute_includes texts, "tool_command"
    refute_includes texts, "tool_output"
    assert_equal "bash", tools[0][:name]
    assert_equal({ "command" => "true" }, JSON.parse(tools[0][:json]))

    # Multi-line shell command with quotes/parens/flags inside <tool_command>
    sh = "<tool_command>\npython3 -c 'print(1)' | grep -E '1'\n</tool_command>"
    texts_sh, tools_sh, count_sh = parse_stream(sh, slice_size: 5)
    assert_equal 1, count_sh
    assert_equal "", texts_sh
    assert_equal "bash", tools_sh[0][:name]
    assert_equal({ "command" => "python3 -c 'print(1)' | grep -E '1'" }, JSON.parse(tools_sh[0][:json]))

    # JSON tool call inside <tool_command> or <tool_use>
    json_cmd = '<tool_command>{"name":"read","arguments":{"path":"a.rb"}}</tool_command>'
    _, tools_j, count_j = parse_stream(json_cmd, slice_size: 6)
    assert_equal 1, count_j
    assert_equal "read", tools_j[0][:name]
    assert_equal({ "path" => "a.rb" }, JSON.parse(tools_j[0][:json]))

    xml_use = '<tool_use>{"name":"bash","input":{"command":"pwd"}}</tool_use>'
    _, tools_u, count_u = parse_stream(xml_use, slice_size: 5)
    assert_equal 1, count_u
    assert_equal "bash", tools_u[0][:name]
    assert_equal({ "command" => "pwd" }, JSON.parse(tools_u[0][:json]))

    # Bracketed [tool_use Bash {"command":"..."}] imitated from compacted logs
    bracket = 'Run it.[tool_use Bash {"command":"echo [ok]"}]'
    texts_b, tools_b, count_b = parse_stream(bracket, slice_size: 4)
    assert_equal 1, count_b
    assert_equal "Run it.", texts_b
    assert_equal "bash", tools_b[0][:name]
    assert_equal({ "command" => "echo [ok]" }, JSON.parse(tools_b[0][:json]))

    # Exact L938 pattern: mismatched open/close with space & plural (<tool commands>...</tool_commands>)
    mismatched = "Checking wavs.\n<tool commands>\nls /Users/gglee/my-crust-assistant/.tlruby-voice/*.wav\n</tool_commands>"
    texts_m, tools_m, count_m = parse_stream(mismatched, slice_size: 2)
    assert_equal 1, count_m
    assert_equal "Checking wavs.", texts_m.strip
    refute_includes texts_m, "tool"
    assert_equal "bash", tools_m[0][:name]
    assert_equal({ "command" => "ls /Users/gglee/my-crust-assistant/.tlruby-voice/*.wav" }, JSON.parse(tools_m[0][:json]))

    # Underscore plural & hyphen variants (<tool_commands>, <tool-cmd>)
    plural = "<tool_commands>\npwd\n</tool_commands><tool-cmd>whoami</tool-cmd>"
    texts_p, tools_p, count_p = parse_stream(plural, slice_size: 3)
    assert_equal 2, count_p
    assert_equal "", texts_p
    assert_equal({ "command" => "pwd" }, JSON.parse(tools_p[0][:json]))
    assert_equal({ "command" => "whoami" }, JSON.parse(tools_p[1][:json]))

    # Exact L1119 pattern: <content> wrapper with truncated <parameter name="command">
    content_stream = <<~XML
      <content>
      <parameter name="description">Check whether go2rtc is installed and running</parameter>
      <parameter name="command">command -v go2rtc; ls -d ~/go2rtc ~/.config/go2rtc /opt/homebrew/opt/go2rtc 2>/dev/null; brew list --versions go2rtc 2>/dev/null; ps -ax -o pid,etime,command | grep -i '[g]o2rtc' | head -5
    XML
    texts_c, tools_c, count_c = parse_stream(content_stream, slice_size: 3)
    assert_equal 1, count_c
    assert_equal "", texts_c
    assert_equal "bash", tools_c[0][:name]
    parsed_c = JSON.parse(tools_c[0][:json])
    assert_equal "Check whether go2rtc is installed and running", parsed_c["description"]
    assert_includes parsed_c["command"], "command -v go2rtc"

    # Normal <content> text without <parameter>/<invoke> passes through untouched
    plain_content = "<content>hello world</content>"
    texts_plain, _tools_plain, count_plain = parse_stream(plain_content, slice_size: 4)
    assert_equal 0, count_plain
    assert_equal plain_content, texts_plain

    # Bare <parameter name="..."> without <content> wrapper also parses as a tool call
    bare_param = "<parameter name=\"path\">/tmp/test.rb</parameter>"
    texts_bp, tools_bp, count_bp = parse_stream(bare_param, slice_size: 4)
    assert_equal 1, count_bp
    assert_equal "", texts_bp
    assert_equal "read", tools_bp[0][:name]
    assert_equal({ "path" => "/tmp/test.rb" }, JSON.parse(tools_bp[0][:json]))
  end

  def test_openai_responses_reply_flushes_tool_command_and_inline_thinking
    require "tlruby/llm/openai_responses"
    msg = TLRuby::LLM::AssistantMessage.new(provider: "openai", model: "deepseek-v4-1-flash-1017", api: "openai-responses")
    events = []
    reply = TLRuby::LLM::OpenAIResponses::Reply.new(msg) { |e| events << e }

    # Stream arrives with <think> and <tool_command>, and response.completed arrives without output_item.done
    reply.event({ "type" => "response.output_item.added", "output_index" => 0, "item" => { "type" => "message", "id" => "m1" } })
    "<think>checking</think>Running.\n<tool_command>\ntrue\n</tool_command>".chars.each_slice(5) do |chunk|
      reply.event({ "type" => "response.output_text.delta", "output_index" => 0, "delta" => chunk.join })
    end
    reply.event({ "type" => "response.completed", "response" => { "id" => "r1", "status" => "completed" } })
    reply.finish

    assert_equal "toolUse", msg.stop_reason
    thinking = msg.content.find { |b| b.is_a?(TLRuby::LLM::Thinking) }
    tool = msg.content.find { |b| b.is_a?(TLRuby::LLM::ToolCall) }
    refute_nil thinking
    assert_equal "checking", thinking.thinking
    refute_nil tool
    assert_equal "bash", tool.name
    assert_equal({ "command" => "true" }, tool.arguments)
  end

  def test_openai_responses_repairs_empty_call_id_and_strips_acp_banners_in_history
    require "tlruby/llm/openai_responses"
    # 1. Gateway omits call_id (only sends item id "fc_1"): Reply must never produce "|fc_1"
    msg = TLRuby::LLM::AssistantMessage.new(provider: "openai", model: "deepseek-v4-1-flash-1017", api: "openai-responses")
    reply = TLRuby::LLM::OpenAIResponses::Reply.new(msg) { |_| }
    reply.event({ "type" => "response.output_item.added", "output_index" => 0,
                  "item" => { "type" => "function_call", "id" => "fc_1", "name" => "bash", "arguments" => '{"command":"date"}' } })
    reply.event({ "type" => "response.output_item.done", "output_index" => 0,
                  "item" => { "type" => "function_call", "id" => "fc_1", "name" => "bash", "arguments" => '{"command":"date"}' } })
    reply.event({ "type" => "response.completed", "response" => { "id" => "r1", "status" => "completed" } })
    reply.finish
    call = msg.content.find { |b| b.is_a?(TLRuby::LLM::ToolCall) }
    assert_match(/\Acall_[0-9a-f]{16}\|fc_1\z/, call.id)

    # 2. Existing saved sessions with multiple broken "|fc_1" & duplicate "msg_0" serialize with
    #    globally unique matching call_ids and non-colliding item ids without stripping user/model text.
    client = TLRuby::LLM::OpenAIResponses.new(http: TLRuby::LLM::HTTP.allocate, provider: "openai", api_key: "k")
    broken_call1 = TLRuby::LLM::ToolCall.new(id: "|fc_1", name: "bash", arguments: { "command" => "date" })
    broken_call2 = TLRuby::LLM::ToolCall.new(id: "|fc_1", name: "bash", arguments: { "command" => "pwd" })
    acp_only = TLRuby::LLM::Text.new("📦 [ACP] [launch] Gateway compacted\n📊 [ACP] [launch] Context: 68k")
    acp_only.signature = '{"v":1,"id":"msg_omnia_acp"}'
    asst1 = TLRuby::LLM::AssistantMessage.new(content: [acp_only, broken_call1], provider: "openai",
                                              model: "deepseek-v4-1-flash-1017", api: "openai-responses", stop_reason: "toolUse")
    res1 = TLRuby::LLM::ToolResultMessage.new(tool_call_id: "|fc_1", tool_name: "bash",
                                              content: [TLRuby::LLM::Text.new("Mon Dec 28")], is_error: false)
    asst2 = TLRuby::LLM::AssistantMessage.new(content: [broken_call2], provider: "openai",
                                              model: "deepseek-v4-1-flash-1017", api: "openai-responses", stop_reason: "toolUse")
    res2 = TLRuby::LLM::ToolResultMessage.new(tool_call_id: "|fc_1", tool_name: "bash",
                                              content: [TLRuby::LLM::Text.new("/work")], is_error: false)
    serialized = client.send(:items, [asst1, res1, asst2, res2], "deepseek-v4-1-flash-1017")
    fcs = serialized.select { |i| i[:type] == "function_call" }
    fcos = serialized.select { |i| i[:type] == "function_call_output" }
    assert_equal 2, fcs.size
    assert_equal 2, fcos.size
    refute_equal fcs[0][:call_id], fcs[1][:call_id]
    assert_equal fcs[0][:call_id], fcos[0][:call_id]
    assert_equal fcs[1][:call_id], fcos[1][:call_id]
    assert_nil fcs[1][:id], "duplicate fc_1 item id should be omitted on second call"
    kept_msg = serialized.find { |i| i[:type] == "message" }
    refute_nil kept_msg, "tlruby core must not strip [ACP] lines from assistant text"
    assert_includes kept_msg[:content][0][:text], "📦 [ACP] [launch] Gateway compacted"

    # 3. Pure placeholder "(empty)" is still treated as empty in Agent::Loop and omitted from history.
    require "tlruby/agent/loop"
    empty_txt = TLRuby::LLM::Text.new("(empty)")
    empty_msg = TLRuby::LLM::AssistantMessage.new(content: [empty_txt], provider: "openai",
                                                  model: "deepseek-v4-1-flash-1017", api: "openai-responses", stop_reason: "stop")
    assert_empty client.send(:items, [empty_msg], "deepseek-v4-1-flash-1017")
    loop_obj = TLRuby::Agent::Loop.allocate
    assert loop_obj.send(:empty_assistant_text?, empty_msg)

    # 4. Trailing empty Text("") after ToolCall must NEVER wedge a message between
    #    function_call and function_call_output (prevents gateway tool result loss).
    trailing_empty = TLRuby::LLM::Text.new("")
    call_x = TLRuby::LLM::ToolCall.new(id: "call_x|fc_1", name: "bash", arguments: { "command" => "pwd" })
    turn_x = TLRuby::LLM::AssistantMessage.new(
      content: [TLRuby::LLM::Text.new("Checking."), call_x, trailing_empty],
      provider: "openai", model: "deepseek-v4-1-flash-1017", api: "openai-responses", stop_reason: "toolUse"
    )
    res_x = TLRuby::LLM::ToolResultMessage.new(
      tool_call_id: "call_x|fc_1", tool_name: "bash", content: [TLRuby::LLM::Text.new("/work\n")], is_error: false
    )
    seq = client.send(:items, [turn_x, res_x], "deepseek-v4-1-flash-1017")
    assert_equal %w[message function_call function_call_output], seq.map { |i| i[:type] }
  end
end
