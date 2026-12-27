# frozen_string_literal: true

require "json"
require "uri"
require_relative "errors"

module TLRuby
  module MCP
    # Parsing never resolves a command, interpolates secrets or starts a connection.
    module Settings
      LIMIT = 1_048_576
      NAME = /\A[a-zA-Z0-9_-]{1,48}\z/

      def self.read(path)
        servers = document(path).fetch("mcpServers")
        raise Failure, "Expected mcpServers in mcp.json" unless servers.is_a?(Hash)

        servers.transform_keys(&:to_s)
      end

      def self.document(path)
        return { "mcpServers" => {} } unless File.exist?(path) || File.symlink?(path)

        bytes = File.open(path, File::RDONLY | File::NONBLOCK | File::NOFOLLOW) do |file|
          stat = file.stat
          raise Failure, "Not a regular unlinked mcp.json file" unless stat.file? && stat.nlink == 1

          file.read(LIMIT + 1).to_s
        end
        raise Failure, "mcp.json exceeds 1 MiB" if bytes.bytesize > LIMIT

        document = JSON.parse(bytes, allow_duplicate_key: false)
        unless document.is_a?(Hash) && document["mcpServers"].is_a?(Hash)
          raise Failure, "Expected mcpServers in mcp.json"
        end

        document
      rescue SystemCallError, JSON::ParserError, EncodingError
        raise Failure, "Cannot read mcp.json"
      end

      def self.validate(name, entry)
        raise Failure, "Invalid MCP server name" unless NAME.match?(name) && !name.include?("__")
        raise Failure, "Invalid disabled setting" unless [true, false].include?(entry.fetch("disabled", false))

        if entry.key?("url") && !entry.key?("command")
          http(entry)
        elsif entry.key?("command") && !entry.key?("url")
          stdio(entry)
        else
          raise Failure, "Choose one MCP command or HTTP URL"
        end
        true
      end

      def self.http(entry)
        address = entry["url"]
        raise Failure, "Expected an HTTP URL" unless address.is_a?(String)

        uri = URI.parse(address)
        unless uri.is_a?(URI::HTTP) && uri.host && !uri.userinfo && !uri.fragment &&
               (uri.scheme == "https" || %w[127.0.0.1 localhost ::1].include?(uri.hostname.to_s))
          raise Failure, "Unsupported MCP URL: use HTTPS or loopback HTTP"
        end
        empty = {} #: definition
        headers = entry.fetch("headers", empty)
        unless headers.is_a?(Hash) && headers.all? do |key, value|
                 key.is_a?(String) && key.match?(/\A[A-Za-z0-9_-]+\z/) &&
                   value.is_a?(String) && !value.match?(/[[:cntrl:]]/)
               end
          raise Failure, "Invalid MCP headers"
        end
      rescue URI::Error
        raise Failure, "Invalid HTTP URL"
      end

      def self.stdio(entry)
        command = entry["command"]
        args = entry.fetch("args", [])
        empty = {} #: definition
        env = entry.fetch("env", empty)
        unless command.is_a?(String) && !command.strip.empty? && !command.include?("\0") &&
               args.is_a?(Array) && args.all? { |arg| arg.is_a?(String) && !arg.include?("\0") }
          raise Failure, "Invalid MCP command or arguments"
        end
        unless env.is_a?(Hash) && env.all? do |key, value|
                 key.is_a?(String) && !key.empty? && !key.match?(/[=\0]/) &&
                   value.is_a?(String) && !value.include?("\0")
               end
          raise Failure, "Invalid MCP environment"
        end
      end
      private_class_method :http, :stdio
    end
  end
end
