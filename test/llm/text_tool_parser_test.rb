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
end
