# frozen_string_literal: true

require "test_helper"
require "json"
require "tlruby"

class ToolPipelineTest < Minitest::Test
  SCHEMA = {
    "type" => "object",
    "properties" => {
      "text" => { "type" => "string" },
      "count" => { "type" => "integer" },
      "flag" => { "type" => "boolean" },
      "words" => { "type" => "array", "items" => { "type" => "string" } },
      "mode" => { "type" => "string", "enum" => %w[fast slow] }
    },
    "required" => ["text"]
  }.freeze

  # Records what it was run with.
  class Echo
    attr_reader :runs

    def initialize = @runs = []

    def name = "echo"

    def description = "a test tool"

    def parameters = SCHEMA

    def changed_path(_arguments) = nil

    def execute(arguments, signal:)
      @runs << arguments
      TLRuby::Tools::Result.text("echo #{arguments["text"]}")
    end
  end

  class Registration
    def initialize(tool, before, after)
      @tool = tool
      @before = before
      @after = after
    end

    def name = "registration"

    def apply(context)
      context.tool(@tool)
      @before.each { |hook| context.hook("tool_call", &hook) }
      @after.each { |hook| context.hook("tool_result", &hook) }
    end
  end

  def setup
    @tool = Echo.new
    @asked = []
  end

  def pipeline(before: [], after: [], asker: nil)
    require "tlruby/tools/pipeline"
    kernel = TLRuby::Kernel.new
    kernel.load(TLRuby::Tools::Pipeline::Plugin.new(asker: asker))
    kernel.load(Registration.new(@tool, before, after))
    kernel.service("tools")
  end

  def asker(answer)
    lambda do |question, call|
      @asked << [question, call.name, call.arguments]
      answer
    end
  end

  def call(arguments = { "text" => "hi" }, name: "echo")
    require "tlruby/llm/message"
    TLRuby::LLM::ToolCall.new(id: "t1", name: name, arguments: arguments)
  end

  def hook(verdict) = ->(_call) { verdict }

  def text(result) = result.content.map(&:text).join

  def assert_refused(result, reason)
    assert_equal [reason, true], [text(result), result.is_error]
    assert_empty @tool.runs
  end

  def test_an_allowed_call_runs
    [:allow, nil].each do |verdict|
      @tool = Echo.new
      result = pipeline(before: [hook(verdict)]).call(call)

      assert_equal ["echo hi", false], [text(result), result.is_error]
      assert_equal [{ "text" => "hi" }], @tool.runs
    end
  end

  def test_a_denied_call_does_not_run_and_the_reason_is_the_result
    assert_refused pipeline(before: [hook([:deny, "not in this folder"])]).call(call), "not in this folder"
    assert_refused pipeline(before: [hook([:deny, ""])]).call(call), "Tool execution was blocked"
  end

  def test_a_question_runs_the_tool_only_when_the_asker_agrees
    agreed = pipeline(before: [hook([:ask, "Really?"])], asker: asker(true)).call(call)
    assert_equal "echo hi", text(agreed)
    assert_equal [["Really?", "echo", { "text" => "hi" }]], @asked

    @tool = Echo.new
    assert_refused pipeline(before: [hook([:ask, "Really?"])], asker: asker(false)).call(call), "Really?"
  end

  def test_a_hook_can_replace_the_arguments
    seen = nil
    second = lambda do |call|
      seen = call.arguments
      :allow
    end
    result = pipeline(before: [hook({ "text" => "changed" }), second]).call(call)

    assert_equal "echo changed", text(result)
    assert_equal({ "text" => "changed" }, seen)
  end

  # Pi: arguments a hook changed are not checked again.
  def test_arguments_a_hook_changed_are_not_checked_again
    pipeline(before: [hook({ "text" => 7 })]).call(call)

    assert_equal [{ "text" => 7 }], @tool.runs
  end

  def test_one_denial_among_two_hooks_wins
    allow = hook(:allow)
    deny = hook([:deny, "no"])
    ask = hook([:ask, "Really?"])
    [[allow, deny], [deny, allow], [ask, deny], [deny, ask]].each do |hooks|
      assert_refused pipeline(before: hooks, asker: asker(true)).call(call), "no"
    end
    assert_empty @asked
  end

  def test_a_raising_hook_keeps_the_tool_from_running
    raising = ->(_call) { raise "the gate is broken" }
    assert_refused pipeline(before: [raising]).call(call), "the gate is broken"
    assert_refused pipeline(before: [hook(:allow), raising]).call(call), "the gate is broken"

    unfinished = ->(_call) { raise NotImplementedError, "no gate here" }
    assert_refused pipeline(before: [unfinished]).call(call), "no gate here"
  end

  def test_an_asker_that_raises_keeps_the_tool_from_running
    broken = ->(_question, _call) { raise "no terminal" }

    assert_refused pipeline(before: [hook([:ask, "Really?"])], asker: broken).call(call), "no terminal"
  end

  def test_a_question_with_no_one_to_ask_is_denied
    assert_refused pipeline(before: [hook([:ask, "Delete it?"])]).call(call),
                   ["Delete it?", TLRuby::Tools::Policy::UNASKED].join("\n")
  end

  def test_an_unknown_verdict_denies_the_call
    [false, "deny", [:deny], [:block, "x"]].each do |verdict|
      assert_refused pipeline(before: [hook(verdict)]).call(call),
                     "A tool_call hook returned an unknown verdict: #{verdict.inspect}"
    end
  end

  def test_the_denial_reason_reaches_the_model_in_the_tool_result
    require "support/fake_llm"
    require "tlruby/llm/plugin"
    require "tlruby/agent/loop"
    replies = [FakeLLM.reply(FakeLLM.tool_events(["t1", "echo", { text: "hi" }])),
               FakeLLM.reply(FakeLLM.text_events("끝"))]
    FakeLLM.run(*replies) do |url, server|
      tools = pipeline(before: [hook([:deny, "이 폴더는 안 됩니다"])])
      kernel = TLRuby::Kernel.new
      env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
      kernel.load(TLRuby::LLM::ClientPlugin.new(env))
      agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: tools, model: "claude-opus-5-5")
      agent.run([TLRuby::LLM::UserMessage.new(content: "go")])
      kernel.unload("anthropic")

      answer = server.requests.last.json["messages"].last["content"].first
      assert_equal ["이 폴더는 안 됩니다", true], answer.values_at("content", "is_error")
      assert_empty @tool.runs
    end
  end

  def test_a_tool_that_answers_with_something_else_is_an_error
    [nil, "done"].each do |answer|
      @tool.define_singleton_method(:execute) { |_arguments, signal:| answer }
      result = pipeline.call(call)

      assert_equal ["Tool echo returned no result", true], [text(result), result.is_error]
    end
  end

  # Pi: what a tool reports after it has answered is dropped.
  def test_an_update_reported_after_the_answer_is_dropped
    late = nil
    @tool.define_singleton_method(:execute) do |_arguments, signal:, &update|
      late = update
      update.call(TLRuby::Tools::Result.text("half"))
      TLRuby::Tools::Result.text("whole")
    end
    updates = []
    pipeline.call(call) { |partial| updates << partial }
    late.call(TLRuby::Tools::Result.text("too late"))

    assert_equal ["half"], updates.map { |partial| text(partial) }
  end

  def test_after_hooks_run_in_order_and_can_replace_the_result
    seen = []
    watch = lambda do |outcome|
      seen << [outcome.call.name, outcome.call.arguments, text(outcome.result)]
      nil
    end
    shout = ->(outcome) { TLRuby::Tools::Result.text(text(outcome.result).upcase, is_error: true) }
    result = pipeline(after: [watch, shout, watch]).call(call)

    assert_equal ["ECHO HI", true], [text(result), result.is_error]
    assert_equal [["echo", { "text" => "hi" }, "echo hi"], ["echo", { "text" => "hi" }, "ECHO HI"]], seen
  end

  def test_a_raising_after_hook_becomes_an_error_result
    result = pipeline(after: [->(_outcome) { raise "cannot redact" }]).call(call)

    assert_equal ["cannot redact", true], [text(result), result.is_error]
  end

  def test_after_hooks_do_not_see_a_call_that_did_not_run
    seen = []
    pipeline(before: [hook([:deny, "no"])], after: [->(outcome) { seen << outcome }]).call(call)

    assert_empty seen
  end

  # Pi coerces what models commonly get wrong before it checks the arguments.
  def test_arguments_are_coerced_to_the_schema_without_touching_the_call
    sent = { "text" => 5, "count" => "42", "flag" => "true", "words" => "one", "mode" => nil }
    original = Marshal.load(Marshal.dump(sent))
    pipeline.call(call(sent))

    assert_equal [{ "text" => "5", "count" => 42, "flag" => true, "words" => ["one"] }], @tool.runs
    assert_equal original, sent
  end

  def test_a_value_that_cannot_be_coerced_is_reported_as_pi_does
    result = pipeline.call(call({ "count" => "abc", "words" => [{}], "mode" => "medium" }))

    assert_refused result, <<~MESSAGE.chomp
      Validation failed for tool "echo":
        - text: missing
        - count: expected integer, got string
        - words.0: expected string, got object
        - mode: expected one of ["fast","slow"]

      Received arguments:
      {
        "count": "abc",
        "words": [
          {}
        ],
        "mode": "medium"
      }
    MESSAGE
  end
end
