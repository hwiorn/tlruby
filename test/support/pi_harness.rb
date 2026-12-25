# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tlruby"
require "tlruby/llm/plugin"
require "tlruby/models/model"
require "tlruby/modes/print"

# A kernel with plugins, and an agent with a scripted model behind it.
module PiHarness
  # Answers each request with the next reply of the script, and keeps what it
  # was asked. A String is a reply in words, a Hash a call of the echo tool.
  class Model
    attr_reader :requests, :payloads

    def initialize(script)
      @script = script
      @requests = []
      @payloads = []
    end

    def provider = "scripted"

    def blank(model) = TLRuby::LLM::AssistantMessage.new(model: model)

    def stream(request)
      @requests << request
      payload = { model: request.model, system: request.system_prompt, messages: request.messages.map(&:to_h) }
      request.on_payload&.call(payload)
      @payloads << payload
      reply(request.model, @script.shift || "done")
    end

    private

    def reply(model, step)
      call = step.is_a?(Hash)
      content = if call
                  TLRuby::LLM::ToolCall.new(id: "c#{@requests.size}", name: "echo", arguments: step)
                else
                  TLRuby::LLM::Text.new(step)
                end
      TLRuby::LLM::AssistantMessage.new(model: model, content: [content], stop_reason: call ? "toolUse" : "stop")
    end
  end

  class Echo
    attr_reader :seen

    def initialize = @seen = []

    def name = "echo"

    def description = "Says it back"

    def parameters = { "type" => "object", "properties" => { "say" => { "type" => "string" } } }

    def changed_path(_arguments) = nil

    def execute(arguments, signal: nil)
      @seen << arguments
      TLRuby::Tools::Result.text(arguments["say"].to_s)
    end
  end

  def setup
    @warnings = StringIO.new
    @kernel = TLRuby::Kernel.new(warnings: @warnings)
    @echo = Echo.new
    echo = @echo
    plugin("base") { |context| context.tool(echo) }
  end

  def plugin(name, &body)
    one = Class.new do
      define_method(:name) { name }
      define_method(:apply) { |context| body.call(context) }
    end.new
    @kernel.load(one)
  end

  def events = @kernel.registry.pi

  def warnings = @warnings.string

  def pipeline
    kernel = @kernel
    registry = Object.new
    registry.define_singleton_method(:tools) { kernel.tools }
    registry.define_singleton_method(:hooks) { |event| kernel.registry.hooks.observers(event) }
    TLRuby::Tools::Pipeline.new(registry, events: events)
  end

  def agent(model, **options)
    TLRuby::Agent::Loop.new(client: model, pipeline: pipeline, model: "m", events: events,
                            system_prompt: "base prompt", **options)
  end

  def user(text) = TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new(text)])

  def run_agent(script, prompt = "hi", **options)
    model = Model.new(script)
    loop = agent(model, **options)
    loop.run([user(prompt)])
    [loop, model]
  end

  def said(message) = message.content.map { |block| block.respond_to?(:text) ? block.text : block.class.name }.join

  def results(loop) = loop.messages.grep(TLRuby::LLM::ToolResultMessage)
end
