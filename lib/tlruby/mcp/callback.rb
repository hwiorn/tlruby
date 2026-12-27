# frozen_string_literal: true

require "io/wait"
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
        Addrinfo.tcp("127.0.0.1", 0).listen(1) { |listener| yield new(listener, browser) }
      end

      def initialize(listener, browser)
        @pid = nil
        @listener = listener
        @browser = browser
        @authority = "127.0.0.1:#{listener.local_address.ip_port}"
      end

      def redirect = "http://#{@authority}/callback"

      def authorize(address, state:, issuer:)
        # @type var code: String?
        @pid = spawn(@browser, address, in: File::NULL, out: File::NULL, err: File::NULL)
        client = await
        begin
          @listener.close
          code = code_from(client, state, issuer)
          respond(client, !code.nil?)
        ensure
          client.close
        end
        raise Failure, "Browser authorization was refused or the callback was invalid." unless code

        code
      ensure
        finish(!code.nil?)
      end

      private

      def await
        until @listener.wait_readable(0.05)
          pid = @pid
          next unless pid

          finished = Process.wait2(pid, Process::WNOHANG)
          next unless finished

          @pid = nil
          raise Failure, "Cannot open the browser for login." unless finished[1].success?
        end
        @listener.accept[0]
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
      def finish(accepted)
        pid = @pid or return
        if accepted
          Process.detach(pid).join(0.2)
          return
        end
        return if Process.wait(pid, Process::WNOHANG)

        # Do not release the PID to the system until the last signal.
        Process.kill("TERM", pid)
        10.times do
          sleep 0.02
          return if Process.wait(pid, Process::WNOHANG)
        end
        Process.kill("KILL", pid)
        Process.wait(pid)
      end
    end
  end
end
