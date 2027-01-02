# frozen_string_literal: true

require "stringio"
require "uri"
require_relative "network"

module TLRuby
  module LLM
    # Net::HTTP with one kept-open connection per origin. Under async its I/O
    # yields to the other tasks, and stopping a task discards its connection.
    #
    # A request is sent once, and a second time only when a kept connection ended
    # without a byte of a response: the server closed it while it was idle. Once
    # a response began, sending again would pay for it twice.
    class HTTP
      # Longer than Net::HTTP's 2 s, so a connection survives a tool run.
      KEEP_ALIVE_SECONDS = 60
      # The request timeout of the Anthropic SDK that Pi uses.
      READ_TIMEOUT_SECONDS = 600
      # This much of the start of a key counts as the key.
      SHOWN = 8
      # A shorter one is a word a local server is given in place of a key, such
      # as "ollama", and blanking it would blank that word wherever it stands.
      SECRET = 12

      # +text+ without +key+, whole or cut short, for errors that repeat what a
      # server sent back.
      def self.redact(text, key)
        return text if key.length < SECRET

        head = key[0, SHOWN].to_s
        clean = +""
        rest = text
        while (at = rest.index(head))
          length = head.length
          length += 1 while length < key.length && rest[at + length] == key[length]
          clean << rest[0, at].to_s << "[redacted]"
          rest = rest[(at + length)..].to_s
        end
        clean << rest
      end

      def initialize(cert_store: nil, read_timeout: READ_TIMEOUT_SECONDS)
        @cert_store = cert_store
        @read_timeout = read_timeout
        @idle = {}
      end

      # A request that a kept connection lost after it was sent goes out once
      # more, unless +resend+ is given and says no.
      def post(uri, headers, body, resend: nil)
        LLM.load_network
        origin = "#{uri.scheme}://#{uri.host}:#{uri.port}"
        connection = @idle.delete(origin)
        reused = !connection.nil?
        content = StringIO.new(body)
        responding = answered = false
        begin
          connection ||= connect(uri)
          connection.request(request(uri, headers, content)) do |response|
            responding = true
            yield response
          end
          answered = true
        rescue IOError, SystemCallError, OpenSSL::SSL::SSLError => error
          # A server can drop an idle connection without a TLS goodbye, which
          # Net::HTTP's own check raises instead of reconnecting. Also handle
          # EOFError on a reused socket before any response arrived by rewinding
          # the body stream and reconnecting once.
          can_retry = reused && !responding &&
                      (content.pos.zero? || (error.is_a?(EOFError) && (resend.nil? || resend.call)))
          raise unless can_retry

          discard(connection) if connection
          connection = nil
          reused = false
          content.rewind
          retry
        ensure
          # Only a connection whose whole response was read can be used again.
          if connection
            answered ? check_in(origin, connection) : discard(connection)
          end
        end
      end

      def close
        @idle.each_value { |connection| discard(connection) }
        @idle.clear
      end

      private

      def request(uri, headers, content)
        request = Net::HTTP::Post.new(uri, headers)
        # A stream, so that how much of it was sent can be seen.
        request.body_stream = content
        request.content_length = content.size
        request
      end

      def connect(uri)
        # Net::HTTP connects to the local machine when there is no host.
        host = uri.hostname.to_s
        raise ArgumentError, "no host in the URL #{uri}" if host.empty?

        connection = Net::HTTP.new(host, uri.port)
        connection.use_ssl = uri.scheme == "https"
        store = @cert_store
        connection.cert_store = store if store
        connection.keep_alive_timeout = KEEP_ALIVE_SECONDS
        connection.read_timeout = @read_timeout
        connection.start
      end

      def check_in(origin, connection)
        @idle.key?(origin) ? discard(connection) : @idle[origin] = connection
      end

      def discard(connection)
        connection.finish if connection.started?
      rescue IOError, SystemCallError
        nil
      end
    end
  end
end
