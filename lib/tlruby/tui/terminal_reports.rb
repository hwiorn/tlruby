# frozen_string_literal: true

require "securerandom"
require_relative "../clipboard"
require_relative "../tools/read"

module TLRuby
  module TUI
    # One explicit Ctrl+V, from the capability check to a single picture.
    # https://sw.kovidgoyal.net/kitty/clipboard/
    class TerminalClipboard
      QUERY = "\e[?5522$p"
      TYPES = %w[image/png image/jpeg image/webp image/gif].freeze
      CHUNK = 4096
      MAX_PACKETS = 16_384
      INVALID = "Invalid clipboard response."
      # @dynamic result
      attr_reader :result

      def initialize(limit: Clipboard::BYTES)
        @id = SecureRandom.hex(12)
        @step = :probe
        @limit = limit
        @packets = @decoded = @encoded = 0
        @types = [] #: Array[String]
        @data = +"".b
        @deadline = now + 1.5
        @result = nil #: (Clipboard::Picture | Clipboard::Failed)?
      end

      def receive(kind, body)
        expire
        return if @result

        if kind == :support && @step == :probe
          unless %w[1 2 3].include?(body)
            fail_read("The terminal does not support clipboard images.")
            return
          end
          @step = :start
          @deadline = now + 15
          return "\e]5522;type=read:id=#{@id};#{[TYPES.join(" ")].pack("m0")}\e\\"
        end
        packet(body) if kind == :clipboard && @step != :probe
        fail_read if kind == :invalid
        nil
      end

      def expire
        fail_read("Clipboard request timed out.") if !@result && now >= @deadline
      end

      private

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def fail_read(reason = INVALID)
        @data.clear
        @result = Clipboard::Failed.new(reason)
      end

      def packet(body)
        meta, _, payload = body.partition(";")
        fields = {} #: Hash[String, String]
        meta.split(":", -1).each do |entry|
          key, _, value = entry.partition("=")
          return fail_read if fields.key?(key) || value.empty?

          fields[key] = value
        end
        return if fields["id"] != @id
        return fail_read unless fields["type"] == "read"

        status = fields["status"]
        return fail_read unless status == "DATA" || (payload.empty? && !fields.key?("mime"))

        case status
        when "OK"
          return fail_read unless @step == :start

          @step = :data
        when "DATA"
          return fail_read unless @step == :data

          append(fields["mime"], payload)
        when "DONE" then finish
        when "EPERM" then fail_read("Clipboard permission denied.")
        when "ENOSYS", "EBUSY" then fail_read("Clipboard unavailable.")
        else fail_read
        end
      end

      # More than one type may name the same picture. Keep the first,
      # accounting for every packet, including those of the alternatives.
      def append(mime, payload)
        type = mime&.unpack1("m0")
        return fail_read unless type.is_a?(String) && TYPES.include?(type)
        return fail_read if payload.empty? || payload.bytesize > ((CHUNK + 2) / 3) * 4

        @packets += 1
        @encoded += payload.bytesize
        size = (payload.bytesize / 4) * 3 - (payload.end_with?("==") ? 2 : payload.end_with?("=") ? 1 : 0)
        @decoded += size
        return fail_read if @packets > MAX_PACKETS || @encoded > ((@limit + 2) / 3) * 4 + MAX_PACKETS * 4 ||
                            size > CHUNK || @decoded > @limit

        chunk = payload.unpack1("m0")
        return fail_read unless chunk.is_a?(String) && chunk.bytesize == size
        if type != @types.last
          return fail_read if @types.include?(type)

          @types << type
        end
        @data << chunk if @types.length == 1
      rescue ArgumentError
        fail_read
      end

      def finish
        type = @types.first
        return fail_read unless type && Tools::Read.image_type(@data.byteslice(0, Tools::Read::SNIFF_BYTES).to_s) == type

        @result = Clipboard::Picture.new(@data, type)
      end
    end

    # Strip whole terminal responses before key decoding. Keep a cut ESC only
    # for the short key ambiguity interval, not for the clipboard deadline.
    class TerminalReports
      MAX_PACKET = 6144
      MAX_PASTE = 4 * 1024 * 1024
      END_PASTE = "\e[201~"

      def initialize
        @buffer = +"".b
        @paste = @overflow = @invalid = @draining = false
        @depth = 0
        @report = +"".b
        @since = now
      end

      # @dynamic draining
      attr_reader :draining

      def wait = @depth.zero? && !@paste && !@buffer.empty? ? 0.025 : 0.5

      def feed(bytes, &out)
        # Expiration rejects a report but is not a packet boundary.
        if @depth.positive? && !@draining && now - @since > 2
          @draining = @invalid = true
          @report.clear
          yield :invalid, ""
        end
        @buffer << bytes.b
        until @buffer.empty?
          if @paste
            break unless take_paste(&out)
          elsif @depth.positive?
            break unless take_report(&out)
          elsif @buffer.start_with?("\e]")
            @depth = 1
            @since = now
            @buffer.slice!(0, 2)
          elsif @buffer.start_with?("\e[200~")
            @paste = true
            @buffer.slice!(0, 6)
          elsif (match = /\A\e\[\?5522;([0-9])\$y/n.match(@buffer))
            yield :support, match[1].to_s
            @buffer.slice!(0, match[0].to_s.bytesize)
          elsif (scheme = /\A\e\[\?997;[12]n/n.match(@buffer))
            yield :scheme, @buffer.slice!(0, scheme[0].to_s.bytesize).to_s
          elsif (flags = /\A\e\[\?\d+u/n.match(@buffer))
            yield :keyboard, @buffer.slice!(0, flags[0].to_s.bytesize).to_s
          elsif (attrs = /\A\e\[\?[0-9;]*c/n.match(@buffer))
            yield :attributes, @buffer.slice!(0, attrs[0].to_s.bytesize).to_s
          elsif !bytes.empty? && @buffer.bytesize < 64 && /\A\e(?:\[\??[0-9;]*\$?)?\z/n.match?(@buffer)
            break
          else
            yield :keys, @buffer.slice!(0, @buffer.index("\e", 1) || @buffer.bytesize).to_s
          end
        end
      end

      private

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def take_paste
        if (at = @buffer.index(END_PASTE))
          text = @buffer.slice!(0, at).to_s
          @buffer.slice!(0, END_PASTE.bytesize)
          @paste = false
          unless @overflow || text.bytesize > MAX_PASTE || text.include?("\e]5522;")
            yield :paste, text.force_encoding(Encoding::UTF_8).scrub
          end
          @overflow = false
          return true
        end
        if @buffer.bytesize > MAX_PASTE + END_PASTE.bytesize
          @overflow = true
          @buffer = @buffer.byteslice(-END_PASTE.bytesize, END_PASTE.bytesize).to_s
        end
        false
      end

      def take_report
        at = @buffer.index(/[\a\e]/n) || @buffer.bytesize
        @invalid = true if @report.bytesize + at > MAX_PACKET
        @report << @buffer.byteslice(0, at).to_s unless @invalid
        @buffer.slice!(0, at)
        return false if @buffer.empty? || @buffer == "\e"

        # A device attributes reply or Ctrl+G (CSI u, otherwise BEL below)
        # fences an abandoned string without exposing its tail to the editor.
        if @draining && @buffer.start_with?("\e[")
          return false if @buffer.bytesize < 64 && /\A\e\[\??[0-9;:]*\z/n.match?(@buffer)
          if (fence = /\A\e\[(?:\?\d+[0-9;]*c|103;5(?::1)?u)/n.match(@buffer))
            @buffer.slice!(0, fence[0].to_s.bytesize)
            @depth = 0
            @draining = @invalid = false
            return true
          end
        end

        if @buffer.start_with?("\a", "\e\\")
          @buffer.slice!(0, @buffer.start_with?("\a") ? 1 : 2)
          @depth -= 1
          if @depth.zero?
            if @invalid then yield :invalid, "" unless @draining
            elsif @report.start_with?("5522;") then yield :clipboard, @report.delete_prefix("5522;")
            elsif @report.start_with?("11;") then yield :background, @report
            end
            @report = +"".b
            @draining = @invalid = false
          end
        else
          @invalid = true
          @depth += 1 if @buffer.start_with?("\e]")
          @buffer.slice!(0, 2)
        end
        true
      end
    end
  end
end
