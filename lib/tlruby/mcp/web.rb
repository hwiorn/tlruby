# frozen_string_literal: true

require "net/http"
require "openssl"
require "timeout"
require "uri"
require_relative "errors"

module TLRuby
  module MCP
    # The same rules apply to the resource, discovery, registration and token
    # requests. Never use an ambient proxy, follow redirects or resend a body.
    module Web
      LOOPBACK = %w[127.0.0.1 localhost ::1].freeze

      def self.endpoint(value)
        uri = URI.parse(value) if value.is_a?(String)
        unless uri.is_a?(URI::HTTP) && !uri.hostname.to_s.empty? && !uri.userinfo && !uri.fragment &&
               uri.port.to_i.between?(1, 65_535) && (uri.scheme == "https" || LOOPBACK.include?(uri.hostname.to_s))
          raise Failure, "Use an HTTPS MCP address, or HTTP on loopback, without credentials or a fragment."
        end

        uri
      rescue URI::Error, ArgumentError
        raise Failure, "Invalid MCP HTTP address.", cause: nil
      end

      def self.request(uri, request, timeout:)
        raise IOError, "MCP request timed out." unless timeout.finite? && timeout.positive?

        request["Accept-Encoding"] = "identity"
        connection = Net::HTTP.new(uri.hostname.to_s, uri.port, nil)
        connection.max_retries = 0
        connection.open_timeout = connection.read_timeout = connection.write_timeout = timeout
        if uri.scheme == "https"
          connection.use_ssl = true
          connection.verify_mode = OpenSSL::SSL::VERIFY_PEER
          connection.verify_hostname = true
        end
        # The individual socket timeouts alone do not bound a slow trickle.
        Timeout.timeout(timeout) do
          connection.start { |http| http.request(request) { |response| yield response } }
        end
      rescue OpenSSL::SSL::SSLError
        raise Failure, "MCP TLS connection failed.", cause: nil
      rescue Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError, ArgumentError
        raise Failure, "Invalid MCP HTTP response.", cause: nil
      rescue Timeout::Error
        raise IOError, "MCP request timed out.", cause: nil
      rescue SocketError, SystemCallError, IOError
        raise IOError, "MCP connection failed.", cause: nil
      end

      def self.each_chunk(response, limit)
        raise Failure, "Unsupported response encoding." unless ["", "identity"].include?(response["content-encoding"].to_s.downcase)

        length = response.content_length
        raise Failure, "MCP response is too large." if length && length > limit

        total = 0
        response.read_body do |part|
          total += part.bytesize
          raise Failure, "MCP response is too large." if total > limit

          yield part
        end
        raise IOError, "Incomplete MCP HTTP response." if length && total != length
      end

      def self.body(response, limit)
        data = "".b
        each_chunk(response, limit) { |part| data << part }
        data
      end
    end
  end
end
