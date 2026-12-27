# frozen_string_literal: true

require_relative "../key_mask"

module TLRuby
  module MCP
    # Treat unknown credentials as private even before their specific values
    # have reached the key mask, e.g. an error from an untrusted server.
    module Redaction
      USERINFO = %r{(https?://)[^/\s?#@]*@}i
      QUERY = %r{(https?://[^\s?#]+)[?#]\S+}i
      SENSITIVE = /\A(?:authorization|cookie|password|secret|client[_-]?secret|api[_-]?key|
                   (?:access[_-]?|refresh[_-]?)?token|code_verifier)\z/ix
      FIELD = /(\b(?:authorization|cookie|password|secret|client_secret|api[_-]?key|(?:access_|refresh_)?token|
                code_verifier|code|state)\b["']?\s*[:=]\s*)(?:"(?:[^"\\]|\\.)*"|'[^']*'|(?:bearer\s+|basic\s+)?[^\s,;]+)/ix
      AUTHORIZATION = /\b(?:Bearer|Basic)\s+[^\s,;]+/i

      def self.text(value)
        clean = value.scrub.gsub(KeyMask::UNSEEN, "").gsub(/\p{Cf}/, "")
        KeyMask::SHARED.conceal(clean).gsub(USERINFO, '\1[redacted]@').gsub(QUERY, '\1?[redacted]')
               .gsub(FIELD, '\1[redacted]').gsub(AUTHORIZATION, KeyMask::HIDDEN)
      end
    end
  end
end
