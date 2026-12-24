# frozen_string_literal: true

require "tlruby/llm/message"

# The built-in tools behind the real pipeline, for tests that call them the way a
# model does: schema check, argument preparation, same-file ordering and error
# results included.
module ToolPipeline
  Dir[File.expand_path("../../lib/tlruby/tools/*.rb", __dir__)].sort.each { |file| require file }

  CLASSES = %i[Read Bash Edit Write Grep Find Ls].freeze
  Registry = Struct.new(:tools) do
    def hooks(_event) = []
  end
  Flag = Struct.new(:aborted) do
    def aborted? = aborted
  end

  def builtin_pipeline(cwd)
    tools = CLASSES.filter_map do |name|
      TLRuby::Tools.const_get(name).new(cwd: cwd) if TLRuby::Tools.const_defined?(name)
    end
    TLRuby::Tools::Pipeline.new(Registry.new(tools))
  end

  def call_tool(pipeline, name, arguments, signal: nil, &on_partial)
    pipeline.call(TLRuby::LLM::ToolCall.new(id: "1", name: name, arguments: arguments), signal: signal, &on_partial)
  end

  def text_of(result) = result.content.map(&:text).join
end
