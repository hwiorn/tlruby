# frozen_string_literal: true

require "open3"
require "timeout"

module TLRuby
  module Mods
    # Opt-in Auto-Format mod that runs configured per-extension formatters via
    # argv arrays after successful edit/write tool calls.
    class AutoFormat
      NAME = "auto-format"
      DEFAULT_TIMEOUT = 5.0
      EDIT_TOOLS = %w[edit write].freeze

      # @dynamic last_warning
      attr_reader :last_warning

      def initialize(formatters: {}, enabled: false, timeout: DEFAULT_TIMEOUT)
        @formatters = formatters
        @enabled = enabled
        @timeout = timeout
        @last_warning = nil #: String?
      end

      def name = NAME

      def enabled? = @enabled

      def apply(context)
        return unless @enabled

        context.service("auto_format", self)
        context.hook("tool_result") { |payload| observe_tool_result(payload) }
      end

      def observe_tool_result(payload)
        return nil unless payload.is_a?(Hash)
        return nil if payload[:is_error] || payload["is_error"]

        tool = (payload[:tool_name] || payload["tool_name"] || payload[:name] || payload["name"]).to_s
        return nil unless EDIT_TOOLS.include?(tool)

        path = payload[:path] || payload["path"] || payload[:touched] || payload["touched"]
        return nil if path.nil? || path.to_s.empty?

        format_file(path.to_s)
      end

      def format_file(path)
        ext = File.extname(path)
        cmd = @formatters[ext]
        return nil unless cmd.is_a?(Array) && !cmd.empty?

        @last_warning = nil
        _out, err, status = Timeout.timeout(@timeout) { Open3.capture3(*cmd, path) }
        unless status.success?
          @last_warning = "auto-format failed for #{path}: #{err.strip}"
          return @last_warning
        end

        "Formatted #{path}"
      rescue Timeout::Error
        @last_warning = "auto-format timed out after #{@timeout}s for #{path}"
      rescue SystemCallError => error
        @last_warning = "auto-format skipped for #{path}: #{error.message}"
      end
    end
  end
end
