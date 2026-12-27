# frozen_string_literal: true

require "socket"
require "uri"
require_relative "errors"

module TLRuby
  module MCP
    # A single browser redirect. The listener is private to one attempt and
    # closes before any code is presented to the token endpoint.
    class Callback
      LIMIT = 16_384

      def self.open(browser)
        listener = TCPServer.new("127.0.0.1", 0)
        yield new(listener, browser)
      ensure
        listener&.close
      end

      def initialize(listener, browser)
        @listener = listener
        @browser = browser
        @authority = "127.0.0.1:#{listener.addr[1]}"
      end

      def redirect = "http://#{@authority}/callback"

      def authorize(address, state:, issuer:)
        pid = Process.spawn(@browser, address, in: File::NULL, out: File::NULL, err: File::NULL)
        launch = Process.detach(pid)
        client = await(launch)
        @listener.close
        code = code_from(client, state, issuer)
        respond(client, !code.nil?)
        raise Failure, "Browser authorization was refused or the callback was invalid." unless code

        code
      ensure
        client&.close
        finish(launch, !code.nil?) if launch
      end

      private

      def await(launch)
        until IO.select([@listener], nil, nil, 0.05)
          if launch.join(0) && !launch.value.success?
            raise Failure, "Cannot open the browser for login."
          end
        end
        @listener.accept
      end

      def code_from(client, state, issuer)
        line = client.gets("\n", LIMIT).to_s
        query = line[%r{\AGET /callback\?([^#\s]+) HTTP/1\.[01]\r\n\z}, 1]
        return unless query

        remaining = LIMIT - line.bytesize
        hosts = [] #: Array[String]
        loop do
          return if remaining <= 0

          header = client.gets("\n", remaining) or return
          break if header == "\r\n"

          remaining -= header.bytesize
          name, value = header.split(":", 2)
          return unless name && value && !%w[content-length transfer-encoding].include?(name.downcase)

          hosts << value.strip if name.casecmp?("host")
        end
        return unless hosts == [@authority]

        pairs = URI.decode_www_form(query)
        fields = pairs.to_h
        return if fields.size != pairs.size || fields.key?("error") || fields["state"] != state
        return if fields.key?("iss") && fields["iss"] != issuer

        code = fields["code"]
        code if code && code.match?(/\A[\x21-\x7e]{1,4096}\z/)
      rescue ArgumentError, EncodingError
        nil
      end

      def respond(client, accepted)
        status = accepted ? "200 OK" : "400 Bad Request"
        text = accepted ? "Authorization received. You can close this tab." : "Authorization refused."
        client.write("HTTP/1.1 #{status}\r\nContent-Type: text/plain; charset=utf-8\r\n" \
                     "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" \
                     "Content-Length: #{text.bytesize}\r\nConnection: close\r\n\r\n#{text}")
      end

      # A real browser may keep running after a successful redirect. In that
      # case leave it with its own reaper. Stop a stuck, failed opener only.
      def finish(launch, accepted)
        return if launch.join(0.2) || accepted

        Process.kill("TERM", launch.pid)
        return if launch.join(0.2)

        Process.kill("KILL", launch.pid)
        launch.join
      rescue Errno::ESRCH
        launch.join
      end
    end
  end
end
