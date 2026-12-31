# frozen_string_literal: true

require "json"
require_relative "pipeline"
require_relative "../ptc/runner"

module TLRuby
  module Tools
    # Programmatic Tool Calling (PTC) tool backed by a bounded Ruby worker.
    class Ptc
      DESCRIPTION = "Execute a bounded Ruby program that calls approved tools via call_tool(name, arguments = {}) (alias: tool) through the parent broker."
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "code" => { "type" => "string", "description" => "Ruby program source to execute" }
        },
        "required" => %w[code]
      }.freeze

      class Plugin
        def initialize(runner:, enabled: true)
          @runner = runner
          @enabled = enabled
        end

        def name = "ptc"

        def apply(context)
          context.tool(Ptc.new(runner: @runner, enabled: @enabled))
        end
      end

      def initialize(runner:, enabled: true)
        @runner = runner
        @enabled = enabled
      end

      def name = "ptc"
      def description = DESCRIPTION
      def parameters = PARAMETERS
      def changed_path(_arguments) = nil

      def execute(arguments, signal:)
        return Result.text("PTC is disabled in this session.", is_error: true) unless @enabled

        code = arguments["code"].to_s
        res = @runner.run(code, signal: signal)
        if res.success?
          text = res.value.is_a?(String) ? res.value : JSON.generate(res.value)
          Result.text(text)
        else
          Result.text(res.error.to_s, is_error: true)
        end
      end
    end
  end
end
