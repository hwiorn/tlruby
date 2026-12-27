# frozen_string_literal: true

require "json"
require_relative "web"

module TLRuby
  module MCP
    # Discovery is unauthenticated. Only the selected resource can nominate
    # an issuer, and only that issuer receives registration and token requests.
    class OAuthServer
      LIMIT = 128 * 1024
      HEADERS = { "Accept" => "application/json", "Accept-Encoding" => "identity" }.freeze

      def initialize(resource)
        @issuer = discover(resource)
        path = @issuer.path.to_s.delete_suffix("/")
        info = metadata(@issuer, ["/.well-known/oauth-authorization-server#{path}",
                                  "/.well-known/openid-configuration#{path}", "#{path}/.well-known/openid-configuration"])
        unless info["issuer"] == issuer && supports?(info["code_challenge_methods_supported"], "S256") &&
               supports?(info["response_types_supported"], "code") &&
               supports?(info.fetch("grant_types_supported", ["authorization_code"]), "authorization_code") &&
               supports?(info.fetch("token_endpoint_auth_methods_supported", ["none"]), "none")
          raise Failure, "OAuth issuer does not support public authorization code login with PKCE."
        end

        @authorize = endpoint(info["authorization_endpoint"])
        @token = endpoint(info["token_endpoint"])
        @registration = endpoint(info["registration_endpoint"])
      end

      def issuer = @issuer.to_s

      def register(redirect)
        registration = { client_name: "tlruby", redirect_uris: [redirect], token_endpoint_auth_method: "none",
                         grant_types: ["authorization_code"], response_types: ["code"] }
        registered = post(@registration, "application/json", JSON.generate(registration))
        id = registered["client_id"]
        if id.is_a?(String) && id.match?(/\A[\x21-\x7e]{1,1024}\z/) &&
           registered.fetch("token_endpoint_auth_method", "none") == "none" &&
           registered.fetch("redirect_uris", [redirect]) == [redirect]
          return id
        end

        raise Failure, "OAuth registration did not return a valid public client."
      end

      def authorization(parameters)
        address = @authorize.dup
        address.query = URI.encode_www_form(parameters)
        address.to_s
      end

      def exchange(parameters)
        answer = post(@token, "application/x-www-form-urlencoded", URI.encode_www_form(parameters))
        access = answer["access_token"]
        type = answer["token_type"]
        lifetime = answer["expires_in"]
        unless access.is_a?(String) && type.is_a?(String) && type.casecmp?("Bearer") && !answer.key?("error") &&
               answer.fetch("resource", parameters["resource"]) == parameters["resource"] &&
               (!answer.key?("expires_in") || (lifetime.is_a?(Integer) && lifetime.positive?))
          raise Failure, "Authorization did not return a valid bearer token."
        end

        [access, lifetime.is_a?(Integer) ? Time.now.to_i + lifetime : nil]
      end

      private

      def discover(resource)
        root = "/.well-known/oauth-protected-resource"
        info = metadata(resource, ["#{root}#{resource.path}", root])
        servers = info["authorization_servers"]
        unless info["resource"] == resource.to_s && servers.is_a?(Array) && !servers.empty? &&
               supports?(info.fetch("bearer_methods_supported", ["header"]), "header")
          raise Failure, "Invalid OAuth protected-resource metadata."
        end

        server = Web.endpoint(servers.first)
        if server.query || (server.scheme != "https" && !same_origin?(resource, server))
          raise Failure, "Unsafe OAuth issuer address."
        end
        server
      end

      def metadata(base, paths)
        paths.uniq.each do |path|
          uri = base.dup
          uri.query = nil
          uri.path = path
          result = document(uri, Net::HTTP::Get.new(uri, HEADERS))
          return result if result
        end

        raise Failure, "OAuth metadata was not found."
      end

      def supports?(options, method) = options.is_a?(Array) && options.include?(method)

      def endpoint(value)
        address = Web.endpoint(value)
        return address if same_origin?(@issuer, address) && !address.query

        raise Failure, "Unexpected OAuth endpoint."
      end

      def same_origin?(left, right)
        left.scheme == right.scheme && left.hostname == right.hostname && left.port == right.port
      end

      def post(endpoint, type, body)
        request = Net::HTTP::Post.new(endpoint, HEADERS.merge("Content-Type" => type))
        request.body = body
        document(endpoint, request) or raise Failure, "OAuth endpoint not found."
      end

      def document(endpoint, request)
        Web.request(endpoint, request, timeout: 15.0) do |response|
          return nil if %w[404 405].include?(response.code)
          unless %w[200 201].include?(response.code) && response.content_type.to_s.downcase == "application/json"
            raise Failure, "OAuth authorization request was refused."
          end

          data = JSON.parse(Web.body(response, LIMIT), allow_duplicate_key: false)
          return data if data.is_a?(Hash)

          raise Failure, "Invalid OAuth response."
        end
        raise Failure, "Missing OAuth response."
      rescue JSON::ParserError, EncodingError
        raise Failure, "Invalid OAuth response.", cause: nil
      end
    end
  end
end
