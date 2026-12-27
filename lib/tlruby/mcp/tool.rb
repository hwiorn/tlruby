# frozen_string_literal: true

module TLRuby
  module MCP
    # The ordinary tool pipeline owns argument validation, hooks, permission
    # checks, cancellation and truncation. A tool owns no global connection.
    class Tool
      # @dynamic name
      attr_reader :name

      def initialize(manager, owner, short, spec)
        @manager = manager
        @owner = owner
        @short = short
        @name = "mcp__#{owner}__#{short}"
        @spec = spec
      end

      def description = @spec["description"].to_s
      def parameters = @spec.fetch("inputSchema") #: definition
      def changed_path(_arguments) = nil

      def execute(arguments, signal: nil)
        @manager.call(@owner, @short, @spec, arguments, signal)
      end
    end
  end
end
