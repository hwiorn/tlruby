# frozen_string_literal: true

require_relative "callback"
require_relative "credentials"
require_relative "oauth_server"

module TLRuby
  module MCP
    # Authorization is explicit: no discovery or failed tool call may launch
    # a browser. Codes, verifiers and the redirect listener live for one try.
    class OAuth
      def initialize(name:, folder:, definition:, browser: ENV["BROWSER"], project: nil)
        @resource = Web.endpoint(definition["url"])
        @credentials = Credentials.new(name: name, folder: folder, definition: definition, project: project)
        @browser = browser || (RUBY_PLATFORM.include?("darwin") ? "open" : "xdg-open")
        headers = definition["headers"]
        @configured = headers.is_a?(Hash) && headers.keys.any? { |key| key.to_s.downcase == "authorization" }
      end

      def login(timeout: 120.0)
        raise Failure, "Remove the configured Authorization header before login." if @configured
        raise Failure, "Invalid login timeout." unless timeout.finite? && timeout.positive?

        expected = @credentials.revision
        access, expiry = Timeout.timeout(timeout) { authorize }
        @credentials.save(access, expires_at: expiry, expected: expected)
        true
      rescue Timeout::Error
        raise Failure, "Browser login timed out.", cause: nil
      rescue SystemCallError, IOError, URI::Error, ArgumentError, EncodingError, JSON::GeneratorError
        raise Failure, "Browser authorization could not be completed.", cause: nil
      end

      def logout
        @credentials.logout
        true
      end

      def logged_in?
        !@credentials.token.nil?
      rescue LoginRequired
        false
      end

      private

      def authorize
        server = OAuthServer.new(@resource)
        verifier = SecureRandom.urlsafe_base64(48)
        challenge = [Digest::SHA256.digest(verifier)].pack("m0").tr("+/", "-_").delete("=")
        state = SecureRandom.hex(32)
        exchange = Callback.open(@browser) do |callback|
          client = server.register(callback.redirect)
          common = { "client_id" => client, "redirect_uri" => callback.redirect, "resource" => @resource.to_s }
          address = server.authorization(common.merge("response_type" => "code", "code_challenge_method" => "S256",
                                                      "state" => state, "code_challenge" => challenge))
          code = callback.authorize(address, state: state, issuer: server.issuer)
          common.merge("code" => code, "grant_type" => "authorization_code", "code_verifier" => verifier)
        end
        server.exchange(exchange)
      end
    end
  end
end
