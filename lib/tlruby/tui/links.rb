# frozen_string_literal: true

require "uri"
require_relative "transcript"

module TLRuby
  module TUI
    # Recognizes clickable web URLs, file:// URLs, markdown links, absolute
    # paths, and existing relative paths at a given display column in a row.
    module Links
      MD_LINK = /\[[^\]]+\]\(([^)\s]+)\)/
      WEB_URL = %r{https?://[^\s<>"'`]+}
      FILE_URL = %r{file://[^\s<>"'`)]+}
      # Matches absolute paths (/..., ~/...) or relative paths containing a slash or file extension.
      PATH_TOKEN = %r{(?:~|(?:\.\.?))?/[^\s<>"'`()\[\],;]+|[A-Za-z0-9_.\-]+(?:/[A-Za-z0-9_.\-]+)+(?::\d+(?::\d+)?)?(?:#L\d+(?:-\d+)?)?|\b[A-Za-z0-9_\-]+\.[A-Za-z0-9]{1,8}(?::\d+(?::\d+)?)?\b}
      TRAILING_PUNCT = /[.,;:!?'")\]}]+\z/
      ALLOWED_SCHEME = %r{\A(?:https?|file)://}i
      LINE_SUFFIX = /(?::\d+(?::\d+)?|#L\d+(?:-\d+)?)\z/

      # Returns the resolved target string covering display +column+ on +line+,
      # or nil when no clickable link is under +column+.
      def self.at(line, column, cwd: nil)
        return nil if line.empty? || column.negative?

        target = find_pattern(line, column, MD_LINK, group: 1) { |raw| normalize(raw, cwd: cwd) }
        return target if target

        target = find_pattern(line, column, WEB_URL) { |raw| clean_url(raw) }
        return target if target

        target = find_pattern(line, column, FILE_URL) { |raw| normalize_file_url(raw) }
        return target if target

        find_pattern(line, column, PATH_TOKEN) { |raw| normalize_path(raw, cwd: cwd) }
      end

      def self.find_pattern(line, column, regex, group: 0)
        offset = 0
        while (match = regex.match(line, offset))
          m_start = match.begin(0)
          m_end = match.end(0)
          break if m_start.nil? || m_end.nil?

          start_col = display_width(line.slice(0, m_start).to_s)
          end_col = start_col + display_width(match[0].to_s)
          if column >= start_col && column < end_col
            resolved = yield(match[group].to_s)
            return resolved if resolved
          end
          offset = m_end > offset ? m_end : offset + 1
        end
        nil
      end

      def self.normalize(raw, cwd: nil)
        return clean_url(raw) if raw.match?(%r{\Ahttps?://}i)
        return normalize_file_url(raw) if raw.match?(%r{\Afile://}i)

        normalize_path(raw, cwd: cwd)
      end

      def self.clean_url(raw)
        url = raw.dup
        while (m = url.match(TRAILING_PUNCT)) && m.end(0) == url.length
          ch = url[-1]
          break if ch == ")" && url.count("(") >= url.count(")")

          url.chop!
        end
        return nil unless url.match?(%r{\Ahttps?://[^\s/]+}i)

        url
      end

      def self.normalize_file_url(raw)
        cleaned = raw.sub(TRAILING_PUNCT, "")
        return nil if cleaned.match?(/[\x00-\x1f\x7f]/)

        path = cleaned.sub(%r{\Afile://(?:localhost)?}i, "").sub(LINE_SUFFIX, "")
        decoded = begin
          URI.decode_www_form_component(path)
        rescue ArgumentError
          path
        end
        decoded = File.expand_path(decoded)
        File.exist?(decoded) ? decoded : nil
      end

      def self.normalize_path(raw, cwd: nil)
        cleaned = raw.sub(TRAILING_PUNCT, "")
        return nil if cleaned.empty? || cleaned.match?(/[\x00-\x1f\x7f]/)
        return nil if cleaned.match?(%r{\A[a-z]+:}i) && !cleaned.match?(ALLOWED_SCHEME)

        base = cleaned.sub(LINE_SUFFIX, "")
        return nil if base.empty? || base == "/"

        expanded = if base.start_with?("~/", "/")
                     File.expand_path(base)
                   elsif cwd && !cwd.empty?
                     File.expand_path(base, cwd)
                   else
                     return nil
                   end
        File.exist?(expanded) ? expanded : nil
      end

      def self.display_width(text) = text.empty? ? 0 : Cells.of(text)

      private_class_method :find_pattern, :normalize, :clean_url, :normalize_file_url, :normalize_path, :display_width
    end
  end
end
