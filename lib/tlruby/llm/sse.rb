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

        buf = @buffer
        buf << chunk.b
        len = buf.bytesize
        pos = 0
        if @skip_lf
          pos = 1 if buf.getbyte(0) == 10
          @skip_lf = false
        end

        if buf.byteindex("\r", pos).nil?
          while (nl = buf.byteindex("\n", pos))
            line(buf.byteslice(pos, nl - pos).to_s, events)
            pos = nl + 1
          end
        else
          while pos < len
            nl = buf.byteindex("\n", pos)
            cr = buf.byteindex("\r", pos)
            break unless nl || cr

            if cr && (!nl || cr < nl)
              line(buf.byteslice(pos, cr - pos).to_s, events)
              if cr + 1 < len
                pos = buf.getbyte(cr + 1) == 10 ? cr + 2 : cr + 1
              else
                @skip_lf = true
                pos = len
              end
            elsif nl
              line(buf.byteslice(pos, nl - pos).to_s, events)
              pos = nl + 1
            end
          end
        end

        if pos >= len
          buf.clear
        elsif pos.positive?
          @buffer = buf.byteslice(pos, len - pos).to_s
        end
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
        text = bytes.force_encoding(Encoding::UTF_8)
        text = text.scrub unless text.valid_encoding?
        return flush(events) if text.empty?

        @raw << text
        return if text.getbyte(0) == 58 # ":"

        colon = text.byteindex(":")
        unless colon
          @data << "" if text == "data"
          @name = "" if text == "event"
          return
        end

        val_start = colon + 1
        val_start += 1 if text.getbyte(val_start) == 32 # " "
        if colon == 4 && text.start_with?("data")
          @data << text.byteslice(val_start, text.bytesize - val_start).to_s
        elsif colon == 5 && text.start_with?("event")
          @name = text.byteslice(val_start, text.bytesize - val_start).to_s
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
