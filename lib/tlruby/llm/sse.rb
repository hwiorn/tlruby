# frozen_string_literal: true

# Adapted from Pi's SseDecoder (packages/ai/src/utils/sse.ts at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "strscan"

module TLRuby
  module LLM
    # Decodes server-sent events from a UTF-8 byte stream. Lines end with LF,
    # CRLF or CR, and a blank line ends an event. A line is decoded only once it
    # is whole, so a character cut by a chunk boundary stays intact.
    class SSEDecoder
      LINE_END = /\r\n?|\n/

      class Event
        # @dynamic event, data, raw
        attr_reader :event, :data, :raw

        def initialize(event:, data:, raw:)
          @event = event
          @data = data
          @raw = raw
        end

        def to_h = { event: event, data: data, raw: raw }
      end

      def initialize
        @buffer = "".b
        # The last bytes ended with CR, so a leading LF completes that CRLF.
        @skip_lf = false
        @name = nil
        @data = []
        @raw = []
      end

      # Takes the next bytes and returns the events they complete.
      def push(chunk)
        events = [] #: Array[Event]
        return events if chunk.empty?

        scanner = StringScanner.new(@buffer << chunk.b)
        scanner.skip(/\n/) if @skip_lf
        @skip_lf = false
        while (line = scanner.scan_until(LINE_END))
          ending = scanner.matched.to_s
          @skip_lf = ending == "\r" && scanner.eos?
          line(line.byteslice(0, line.bytesize - ending.bytesize).to_s, events)
        end
        @buffer = scanner.rest
        events
      end

      # Returns the events left when the stream ends, including a last one that
      # no blank line closed.
      def finish
        events = [] #: Array[Event]
        line(@buffer, events) unless @buffer.empty?
        @buffer = "".b
        @skip_lf = false
        flush(events)
        events
      end

      private

      def line(bytes, events)
        text = bytes.force_encoding(Encoding::UTF_8).scrub
        return flush(events) if text.empty?

        @raw << text
        return if text.start_with?(":")

        field, _, value = text.partition(":")
        case field
        when "event" then @name = value.delete_prefix(" ")
        when "data" then @data << value.delete_prefix(" ")
        end
      end

      def flush(events)
        unless @name.to_s.empty? && @data.empty?
          events << Event.new(event: @name, data: @data.join("\n"), raw: @raw)
        end
        @name = nil
        @data = []
        @raw = []
      end
    end
  end
end
