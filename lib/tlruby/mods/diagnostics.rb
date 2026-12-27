# frozen_string_literal: true

require "open3"
require "rbconfig"
require "timeout"

module TLRuby
  module Mods
    # Opt-in lightweight diagnostics mod that runs syntax/type checkers (e.g.
    # `ruby -wc`) after edit/write calls and returns bounded diagnostic output.
    class Diagnostics
      NAME = "diagnostics"
      DEFAULT_TIMEOUT = 5.0
      DEFAULT_MAX_LINES = 20
      EDIT_TOOLS = %w[edit write].freeze
      DEFAULT_CHECKERS = { ".rb" => [RbConfig.ruby, "-wc"].freeze }.freeze

      # @dynamic last_diagnostics
      attr_reader :last_diagnostics

      def initialize(checkers: DEFAULT_CHECKERS, enabled: false, timeout: DEFAULT_TIMEOUT, max_lines: DEFAULT_MAX_LINES)
        @checkers = checkers
        @enabled = enabled
        @timeout = timeout
        @max_lines = max_lines
        @last_diagnostics = nil #: String?
      end

      def name = NAME

      def enabled? = @enabled

      def apply(context)
        return unless @enabled

        context.service("diagnostics", self)
        context.hook("tool_result") { |payload| observe_tool_result(payload) }
      end

      def observe_tool_result(payload)
        return nil unless payload.is_a?(Hash)
        return nil if payload[:is_error] || payload["is_error"]

        tool = (payload[:tool_name] || payload["tool_name"] || payload[:name] || payload["name"]).to_s
        return nil unless EDIT_TOOLS.include?(tool)

        path = payload[:path] || payload["path"] || payload[:touched] || payload["touched"]
        return nil if path.nil? || path.to_s.empty?

        check_file(path.to_s)
      end

      def check_file(path)
        ext = File.extname(path)
        cmd = @checkers[ext]
        return nil unless cmd.is_a?(Array) && !cmd.empty?

        @last_diagnostics = nil
        out, err, status = Timeout.timeout(@timeout) { Open3.capture3(*cmd, path) }
        return nil if status.success?

        combined = [err, out].map(&:strip).reject(&:empty?).join("\n")
        lines = combined.lines.first(@max_lines).map(&:chomp)
        @last_diagnostics = lines.join("\n")
      rescue Timeout::Error
        @last_diagnostics = "diagnostics timed out after #{@timeout}s for #{path}"
      rescue SystemCallError => error
        @last_diagnostics = "diagnostics unavailable for #{path}: #{error.message}"
      end
    end
  end
end
