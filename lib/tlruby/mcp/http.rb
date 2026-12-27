# frozen_string_literal: true

require_relative "credentials"
require_relative "redaction"
require_relative "web"

module TLRuby
  module MCP
    # One serial worker per server generation. A POST may be answered with a
    # JSON document or a stream; there is no persistent legacy SSE connection.
    class HTTP
      MAX_BYTES = 2 * 1024 * 1024
      MAX_HEADER_BYTES = 16 * 1024
      RESERVED = %w[host connection content-length transfer-encoding content-type
                    accept accept-encoding proxy-authorization proxy-connection
                    te trailer upgrade expect mcp-session-id mcp-protocol-version].freeze

      def initialize(name:, folder:, definition:, project: false)
        @name = name
        @uri = Web.endpoint(definition["url"])
        @headers = checked_headers(definition["headers"])
        @credentials = if project != true && !@headers.key?("authorization")
                         root = project if project.is_a?(String)
                         Credentials.new(name: name, folder: folder, definition: definition, project: root)
                       end
        @grant = nil
        @session = nil
        @version = nil
        @lock = Mutex.new
        @active = nil
        @closed = false
      end

      def exchange(message, timeout:)
        @lock.synchronize do
          raise IOError, "MCP connection closed." if @closed
          raise Failure, "MCP request already pending." if @active

          @active = Thread.current
        end
        begin
          post(message, timeout: timeout)
        ensure
          @lock.synchronize { @active = nil }
        end
      end

      def close
        release = @lock.synchronize do
          return true if @closed

          @closed = true
          worker = @active
          worker.raise(IOError, "MCP connection closed.") if worker && worker != Thread.current
          !worker && !@session.nil?
        end
        !release || release_session
      end

      private

      # Termination is optional for the server. Bound it even during shutdown,
      # never retry it, and do not send an expired or removed credential.
      def release_session
        request = Net::HTTP::Delete.new(@uri, headers)
        Web.request(@uri, request, timeout: 0.5) do |response|
          return response.code == "405" || response.code.to_i.between?(200, 299)
        end
        false
      rescue LoginRequired, Failure, IOError
        false
      end

      def checked_headers(raw)
        return {} if raw.nil?
        raise Failure, "Invalid MCP HTTP headers." unless raw.is_a?(Hash) && raw.size <= 64

        headers = {} #: Hash[String, String]
        seen = RESERVED.dup
        available = MAX_HEADER_BYTES
        raw.each do |key, value|
          name = key.to_s.downcase
          canonical = name.tr("_", "-")
          unless name.match?(/\A[a-z0-9_-]{1,128}\z/) && !seen.include?(canonical) &&
                 value.is_a?(String) && value.match?(/\A[\x20-\x7e]{1,4096}\z/)
            raise Failure, "Invalid or reserved MCP HTTP header."
          end

          available -= name.bytesize + value.bytesize + 4
          raise Failure, "MCP HTTP headers are too large." if available.negative?

          seen << canonical
          headers[name] = value.dup.freeze
        end
        KeyMask::SHARED.add(*headers.values.map { |value| value.sub(/\A(?:Bearer|Basic)\s+/i, "") })
        headers
      end

      def headers
        result = @headers.merge("Content-Type" => "application/json", "Accept-Encoding" => "identity",
                                "Accept" => "application/json, text/event-stream")
        token = @credentials&.token
        digest = Digest::SHA256.hexdigest(token) if token
        login_required if @grant && @grant != digest
        @grant = digest
        result["Authorization"] = "Bearer #{token}" if token
        session = @session
        version = @version
        result["Mcp-Session-Id"] = session if session
        result["MCP-Protocol-Version"] = version if version
        result
      end

      def post(message, timeout:)
        request = Net::HTTP::Post.new(@uri, headers)
        body = JSON.generate(message)
        raise Failure, "MCP request is too large." if body.bytesize > MAX_BYTES

        request.body = body
        Web.request(@uri, request, timeout: timeout) do |response|
          check_status(response.code)
          return nil unless message.key?("id")

          reply = receive(response, message["id"])
          initialize_session(response["mcp-session-id"], reply) if message["method"] == "initialize"
          return reply
        end
        raise IOError, "MCP request received no response."
      rescue JSON::GeneratorError
        raise Failure, "Invalid MCP JSON request.", cause: nil
      end

      def login_required
        @session = nil
        raise LoginRequired, "Run tlruby mcp login #{@name} to log in."
      end

      def check_status(code)
        case code.to_i
        when 200..299 then return
        when 401, 403 then login_required
        when 408, 429, 500..599 then raise IOError, "MCP HTTP server unavailable."
        when 300..399 then raise Failure, "MCP HTTP redirects are not allowed."
        end
        raise IOError, "MCP session expired." if code == "404" && @session

        raise Failure, "MCP HTTP request failed."
      end

      def initialize_session(session, reply)
        if session && !session.match?(/\A[\x21-\x7e]{1,1024}\z/)
          raise Failure, "Invalid MCP session identifier."
        end

        result = reply["result"]
        version = result["protocolVersion"] if result.is_a?(Hash)
        if version.is_a?(String) && version.match?(/\A[A-Za-z0-9._-]{1,64}\z/)
          @version = version
        end
        @session = session
        KeyMask::SHARED.add(session)
      end

      def receive(response, id)
        reply = case response.content_type.to_s.downcase
                when "application/json" then parse(Web.body(response, MAX_BYTES))
                when "text/event-stream" then stream(response, id)
                else raise Failure, "Expected a JSON or event-stream MCP reply."
                end
        unless reply["jsonrpc"] == "2.0" && reply["id"].eql?(id) && !reply.key?("method") &&
               reply.key?("result") != reply.key?("error")
          raise Failure, "Unexpected MCP reply."
        end

        conceal(reply)
        reply
      end

      # Lines may arrive across reads, with multiple data fields, comments,
      # notifications and outdated replies before the response to this POST.
      def stream(response, id)
        line = "".b
        data = [] #: Array[String]
        after_cr = false
        first = true
        Web.each_chunk(response, MAX_BYTES) do |part|
          chunk = after_cr ? part.delete_prefix("\n") : part
          after_cr = part.end_with?("\r")
          chunk.gsub(/\r\n?/, "\n").each_line do |piece|
            line << piece
            next unless piece.end_with?("\n")

            line.chomp!
            line.delete_prefix!("\xEF\xBB\xBF".b) if first
            first = false
            if line.empty? && !data.empty?
              reply = parse(data.join("\n"))
              return reply if reply["id"].eql?(id)

              data.clear
            elsif line.start_with?("data:")
              data << line.delete_prefix("data:").delete_prefix(" ")
            end
            line.clear
          end
        end
        raise IOError, "MCP stream closed before replying."
      end

      def parse(data)
        value = JSON.parse(data, allow_duplicate_key: false)
        raise Failure, "Invalid MCP reply." unless value.is_a?(Hash)

        value
      rescue JSON::ParserError, EncodingError
        raise Failure, "Invalid JSON in MCP reply.", cause: nil
      end

      def conceal(value, structured: false)
        case value
        when Hash
          value.each do |name, item|
            if structured && Redaction::SENSITIVE.match?(name.to_s)
              value[name] = KeyMask::HIDDEN
            elsif item.is_a?(String) && %w[text description message title].include?(name.to_s)
              item.replace(Redaction.text(item))
            else
              conceal(item, structured: structured || name == "structuredContent")
            end
          end
        when Array then value.each { |item| conceal(item, structured: structured) }
        when String then value.replace(KeyMask::SHARED.conceal(value))
        end
      end
    end
  end
end
