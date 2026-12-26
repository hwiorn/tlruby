# frozen_string_literal: true

# Adapted from Pi's path handling (packages/coding-agent/src/core/tools/path-utils.ts
# and utils/paths.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "uri"

module TLRuby
  module Tools
    module Path
      UNICODE_SPACES = /[\u00A0\u2000-\u200A\u202F\u205F\u3000]/

      # +input+ against +cwd+, with "~" and file URLs understood.
      def self.resolve(input, cwd)
        path = if input == "~" then Dir.home
               elsif input.start_with?("~/") then File.join(Dir.home, input.delete_prefix("~/"))
               elsif input.start_with?("file://")
                 URI.decode_uri_component(input.delete_prefix("file://").delete_prefix("localhost"))
               else input
               end
        File.absolute_path(path, cwd)
      end

      # macOS names files with characters a model rarely writes: a narrow space
      # before AM and PM, decomposed letters and curly quotes. A lookup that
      # fails for any reason but a missing file stops the search.
      def self.find(input, cwd)
        # A name that is not UTF-8 has no other spelling: its bytes are all there is.
        return [input, resolve(input, cwd)] unless input.valid_encoding?

        spellings = variants(input) + variants(input.gsub(UNICODE_SPACES, " "))
        candidates = spellings.map { |spelling| [spelling, resolve(spelling, cwd)] } #: Array[[String, String]]
        candidates.uniq! { |_, path| path }
        return candidates.fetch(0) if candidates.size == 1

        candidates.find { |_, path| exist?(path) } || candidates.fetch(0)
      end

      def self.variants(path)
        decomposed = path.unicode_normalize(:nfd)
        [path, path.gsub(/ (AM|PM)\./i, "\u202F\\1."), decomposed,
         path.tr("'", "\u2019"), decomposed.tr("'", "\u2019")]
      end

      def self.exist?(path)
        File.lstat(path)
        true
      rescue Errno::ENOENT
        false
      end
    end
  end
end
