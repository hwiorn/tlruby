# frozen_string_literal: true

require "securerandom"
require_relative "settings"
require_relative "../tools/pipeline"

module TLRuby
  module MCP
    # Each new connection has a fresh namespace, even on automatic recovery.
    class Client
      def initialize(transport)
        @transport = transport
        @prefix = SecureRandom.hex(8)
        @sequence = 0
        @gate = Thread::Mutex.new
      end

      def close = @transport.close

      def discover
        version = "2025-03-26"
        hello = request("initialize", { "protocolVersion" => version, "capabilities" => {},
                                        "clientInfo" => { "name" => "tlruby", "version" => TLRuby::VERSION } }, 12.0)
        raise Failure, "Invalid MCP handshake" unless hello["protocolVersion"] == version

        @transport.exchange({ "jsonrpc" => "2.0", "method" => "notifications/initialized" }, timeout: 2.0)
        catalog = {} #: Hash[String, definition]
        params = {} #: definition
        8.times do
          page = request("tools/list", params, 12.0)
          collect(catalog, page)
          cursor = page["nextCursor"]
          return catalog.sort.to_h unless cursor
          raise Failure, "Invalid MCP cursor" unless cursor.is_a?(String) && !cursor.empty?

          params = { "cursor" => cursor }
        end
        raise Failure, "Too many MCP tool pages"
      end

      def call(name, arguments)
        @gate.synchronize do
          # A queued request may outlive consent or a connection generation.
          return Tools::Result.text("MCP tool unavailable or changed", is_error: true) unless yield

          result = request("tools/call", { "name" => name, "arguments" => arguments }, 60.0)
          blocks = result["content"]
          raise Failure, "Invalid MCP tool result" unless blocks.is_a?(Array)

          text = blocks.filter_map do |block|
            block["text"].to_s if block.is_a?(Hash) && block["type"] == "text"
          end
          text << JSON.generate(result["structuredContent"]) if text.empty? && result["structuredContent"]
          raise Failure, "Unsupported MCP tool result" if text.empty? && !blocks.empty?

          Tools::Result.text(text.join("\n"), is_error: result["isError"] == true)
        end
      end

      private

      def request(method, params, timeout)
        id = "#{@prefix}-#{@sequence += 1}"
        request = { "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params } #: definition
        reply = @transport.exchange(request, timeout: timeout)
        unless reply && reply["jsonrpc"] == "2.0" && reply["id"] == id && !reply.key?("error")
          raise Failure, "MCP request failed"
        end

        result = reply["result"]
        raise Failure, "Invalid MCP response" unless result.is_a?(Hash)

        result.transform_keys(&:to_s)
      end

      def collect(catalog, page)
        tools = page["tools"]
        raise Failure, "Invalid MCP tool list" unless tools.is_a?(Array)

        tools.each do |item|
          next unless item.is_a?(Hash)

          name = item["name"]
          schema = item["inputSchema"]
          description = item["description"]
          next unless name.is_a?(String) && name.match?(/\A[A-Za-z0-9_-]{1,64}\z/) && !name.include?("__")
          next unless schema.is_a?(Hash) && schema["type"] == "object"
          next if schema.key?("properties") && !schema["properties"].is_a?(Hash)
          next if schema.key?("required") && !schema["required"].is_a?(Array)
          next unless description.nil? || description.is_a?(String)

          catalog[name] ||= { "description" => description.to_s, "inputSchema" => schema }
          raise Failure, "Too many MCP tools" if catalog.size > 256
        end
      end
    end
  end
end
