# frozen_string_literal: true

require "uri"

require_relative "../key_mask"

module TLRuby
  class ErrorLog
    # Takes keys and user data out of the text that goes to the log. Pure: no
    # files, no terminal.
    #
    # Data the caller names is taken out wherever a message repeats it, and the
    # values Ruby quotes in its own messages are replaced by their size. Data
    # that a message carries unquoted and that the caller did not name cannot be
    # told apart from the message, so callers pass what they were working on.
    class Redactor
      # Environment variables whose values are keys. PWD is no password.
      SECRET_NAME = /(?:\A|_)(?:KEY|APIKEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIALS?|PAT)\z/i
      SECRET_LENGTH = 8

      # Keys that show what they are, also when nobody named them.
      SHAPES = [
        [%r{(?<=://)[^/\s"'@]+@}, "[removed]@"],
        [/\b(?:sk|rk)-[\w-]{8,}/, "[removed]"],
        [/\bAIza[\w-]{30,}/, "[removed]"],
        [/\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_\w{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[A-Z0-9]{16})/,
         "[removed]"],
        [/\beyJ[\w-]{8,}\.[\w-]{8,}\.[\w-]*/, "[removed]"],
        [%r{(\b(?:bearer|basic)\s+)(?=[\w.~+/-]*\d)[\w.~+/-]{8,}=*}i, "\\1[removed]"],
        # Not "::" or "==", so that Token::Store stays what it is.
        [/((?:api[-_]?key|token|secret|password|authorization)["']?\s*(?:=(?!=)|:(?!:))\s*["']?)
          (?!bearer\b|basic\b|\[removed)[^\s"'&,;}]{6,}/ix, "\\1[removed]"],
        [/([?&](?:key|sig|signature)=)[^\s"'&]+/i, "\\1[removed]"]
      ].freeze #: Array[[Regexp, String]]

      # Classes whose messages are built around the value they failed on.
      QUOTING = %w[JSON::ParserError NoMatchingPatternError].freeze

      CONTROL = /\e\[[0-?]*[ -\/]*[@-~]|[\u0000-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/

      NAME_CHARS = 200
      MESSAGE_CHARS = 2_000
      FRAME_CHARS = 500
      # More of a message than this is not even looked at.
      SCAN_CHARS = 8_000
      # With more data than this beside it, a message is not written at all.
      CONTENT_BYTES = 4_000_000
      DEPTH = 16
      # A run of this many bytes, taken at every STRIDE bytes of the data, finds
      # any part of the data of WINDOW + STRIDE bytes or more in a message.
      WINDOW = 16
      STRIDE = 8
      REPEATS = 4
      # A shorter value is as likely a word of the message as a piece of data.
      WHOLE = 8

      IDENTIFIER = /\A(?:[A-Za-z_@$][A-Za-z0-9_]{0,40}[?!=]?|[+\-*\/<>=!\[\]%&|^~]{1,3})\z/
      # Ruby quotes a name as `name' before 3.4 and as 'name' from it on.
      QUOTED = Regexp.new("(?<![A-Za-z0-9])#{RUBY_VERSION < "3.4" ? "[`']" : "'"}(.*?)'(?![A-Za-z0-9])",
                          Regexp::MULTILINE)

      # +env+ gives the secrets it names, and +mask+ the keys the program knows,
      # those it learns later too.
      def initialize(env, mask = KeyMask::SHARED)
        @secrets = []
        env.each_pair { |name, value| add(value) if name.match?(SECRET_NAME) }
        @mask = mask
        @known = [] #: Array[String]
        @removed = longest_first(@secrets)
      end

      # A name or a phrase: keys removed, one line.
      def plain(text) = cut(secretless(utf8(text)).gsub(CONTROL, ""), NAME_CHARS)

      def frame(text) = cut(secretless(utf8(text)), FRAME_CHARS)

      def message(error, content = [], depth = 0)
        text = raw(error)
        cause = error.cause
        inner = raw(cause) if cause && depth < DEPTH
        # A message that repeats its cause's is cleaned by the cause's rules there.
        if cause && inner && !inner.empty? && (at = text.index(inner))
          around = [text[0, at].to_s, text[(at + inner.length)..].to_s].map { |part| clean(error, part, content) }
          return cut([around[0], message(cause, content, depth + 1), around[1]].join, MESSAGE_CHARS)
        end

        cut(clean(error, text, content), MESSAGE_CHARS, text.length)
      end

      # The strings inside a value of any shape.
      def content(value, depth = 0)
        return [] if depth > DEPTH

        case value
        when String then [utf8(value)]
        when Symbol then [value.name]
        when Numeric, true, false, nil then []
        when Array, Set then value.flat_map { |item| content(item, depth + 1) }
        when Hash
          value.flat_map do |key, item|
            # A short key is a name of the code, a long one may be data.
            named = key.is_a?(String) && key.length >= WINDOW ? [utf8(key)] : [] #: Array[String]
            named + content(item, depth + 1)
          end
        when Struct, Data then content(value.to_h, depth + 1)
        else [utf8(value.to_s)]
        end
      end

      def summary(data)
        data.map do |name, value|
          { name: plain(name.to_s), type: value.class.to_s, bytes: content(value).sum(&:bytesize) }
        end
      end

      private

      def raw(error)
        utf8(error.message.to_s)
      rescue StandardError, ScriptError, SystemStackError => failure
        "[message unavailable: #{failure.class}]"
      end

      def clean(error, text, content)
        return size_of("message of", text, " not written") if QUOTING.any? { |name| kind?(error, name) }

        # The end of what is looked at may be half a key, which nothing would know.
        text = text[0, SCAN_CHARS].to_s.sub(/\S{0,512}\z/, "") if text.length > SCAN_CHARS
        unquoted(error, secretless(without(text, content)))
      end

      def kind?(error, name) = error.class.ancestors.any? { |ancestor| ancestor.name == name }

      def utf8(text)
        return text.dup.force_encoding(Encoding::UTF_8).scrub("?") if
          text.encoding == Encoding::UTF_8 || text.encoding == Encoding::BINARY

        text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end

      def secretless(text)
        text = removed.reduce(text) { |rest, secret| rest.gsub(secret, "[removed]") }
        SHAPES.reduce(text) { |rest, (shape, replacement)| rest.gsub(shape, replacement) }
      end

      # What is taken out now: the named ones and the keys the mask holds.
      def removed
        known = @mask.values
        return @removed if known == @known

        @known = known
        @removed = longest_first(@secrets + known.flat_map { |value| forms(utf8(value)) })
      end

      def add(value)
        return unless value && value.bytesize >= SECRET_LENGTH

        @secrets |= forms(utf8(value))
      end

      # A value as it stands, and as an address holds it.
      def forms(value) = [value, URI.encode_www_form_component(value)]

      # The longer first, so that a key is not left in halves by a part of it.
      def longest_first(values) = values.uniq.sort_by { |value| -value.length }

      # Data first: a part with a key in it no longer matches once the key is gone.
      def without(text, content)
        long = content.select { |string| string.bytesize >= WHOLE }
        return text if long.empty?
        return size_of("message of", text, " not written") if long.sum(&:bytesize) > CONTENT_BYTES

        text = long.reduce(text) { |rest, string| rest.include?(string) ? rest.gsub(string, "[data]") : rest }
        covered(text, long)
      end

      # Replaces the runs of +text+ that are also somewhere in the data.
      def covered(text, content)
        bytes = text.b
        return text if bytes.bytesize < WINDOW

        index = 0.upto(bytes.bytesize - WINDOW).group_by { |start| bytes.byteslice(start, WINDOW) }
        marks = Array.new(bytes.bytesize, false)
        content.each do |string|
          data = string.b
          ((data.bytesize - WINDOW) / STRIDE + 1).times do |step|
            at = step * STRIDE
            window = data.byteslice(at, WINDOW).to_s
            starts = index[window] or next
            starts.each do |start|
              mark(marks, bytes, data, start, at) unless marks[start] && marks[start + WINDOW - 1]
            end
            # A run the message repeats is looked for once, or a repetitive
            # result would take half a minute.
            index.delete(window) if starts.length > REPEATS
          end
        end
        hidden(text, marks)
      end

      def mark(marks, text, data, start, at)
        first = start
        from = at
        while first.positive? && from.positive? && text.getbyte(first - 1) == data.getbyte(from - 1)
          first -= 1
          from -= 1
        end
        last = start + WINDOW
        to = at + WINDOW
        while last < text.bytesize && to < data.bytesize && text.getbyte(last) == data.getbyte(to)
          last += 1
          to += 1
        end
        marks.fill(true, first, last - first)
      end

      def hidden(text, marks)
        at = 0
        hiding = false
        text.each_char.with_object(+"") do |char, kept|
          hide = marks[at, char.bytesize].to_a.any?
          at += char.bytesize
          if !hide
            kept << char
          elsif !hiding
            kept << "[data]"
          end
          hiding = hide
        end
      end

      # The values Ruby quotes. A key or a method name that looks like a name of
      # the code stays, for without it the error cannot be understood.
      def unquoted(error, text)
        named = error.is_a?(KeyError)
        text = from(text, /frozen [\w:]+: /)
        text = from(text, %r{: (?=/)}) if error.is_a?(RegexpError)
        text = text.gsub(/#<.*>/m, "[object]")
        text = text.gsub(/"((?:[^"\\]|\\.)*)(?:"|\\?\z)/m) do |found|
          value = $1.to_s
          named && value.match?(IDENTIFIER) ? found : size_of("", value)
        end
        text.gsub(QUOTED) do |found|
          value = $1.to_s
          (named || error.is_a?(NameError)) && value.match?(IDENTIFIER) ? found : size_of("", value)
        end
      end

      # Keeps +text+ up to the end of +mark+ and gives only the size of the rest.
      def from(text, mark)
        found = mark.match(text)
        return text unless found

        "#{found.pre_match}#{found[0]}#{size_of("", found.post_match)}"
      end

      def cut(text, limit, total = text.length)
        return text if text.length <= limit && total <= SCAN_CHARS

        kept = text[0, limit].to_s
        "#{kept} [... #{total - kept.length} more characters cut]"
      end

      def size_of(what, text, after = "") = "[#{"#{what} " unless what.empty?}#{text.bytesize} bytes#{after}]"
    end
  end
end
