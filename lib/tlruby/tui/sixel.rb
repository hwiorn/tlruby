# frozen_string_literal: true

require "zlib"

module TLRuby
  module TUI
    # Only small, already validated, truecolour PNG thumbnails enter here.
    # Six rows form a band; each colour in it is a separate six-bit mask.
    class Sixel
      def initialize(image)
        @width, @height, @png = image.width, image.height, image.data
        @channels = @png.getbyte(25) == 6 ? 4 : 3
      end

      def encode
        bytes = pixels or return
        stride = @width * @channels
        prior = "\0".b * stride
        lines = [] #: Array[String]
        @height.times do |y|
          offset = y * (stride + 1)
          row = bytes.byteslice(offset + 1, stride).to_s
          filter = bytes.getbyte(offset)
          return unless filter && filter <= 4

          unpack_row(row, prior, filter)
          lines << row
          prior = row
        end
        body = lines.each_slice(6).map { |slice| band(slice) }.join("-")
        "\eP0;1;0q\"1;1;#{@width};#{@height}#{body}\e\\"
      end

      private

      def pixels
        return unless @width.between?(1, 64) && @height.between?(1, 48)
        return unless @png.getbyte(24) == 8 && [2, 6].include?(@png.getbyte(25)) && @png.getbyte(28) == 0

        expected = (@width * @channels + 1) * @height
        data = +"".b
        offset = 8
        while offset + 12 <= @png.bytesize
          size = @png.unpack1("N", offset: offset).to_i
          return if offset + size + 12 > @png.bytesize

          data << @png.byteslice(offset + 8, size).to_s if @png.byteslice(offset + 4, 4) == "IDAT"
          offset += size + 12
        end
        decoder = Zlib::Inflate.new
        begin
          raw = +"".b
          decoder.inflate(data) do |part|
            return if raw.bytesize + part.bytesize > expected

            raw << part
            nil
          end
          raw if decoder.finished? && raw.bytesize == expected
        ensure
          decoder.close
        end
      rescue Zlib::Error
        nil
      end

      def unpack_row(row, prior, filter)
        return if filter.zero?

        row.bytesize.times do |i|
          a = i < @channels ? 0 : row.getbyte(i - @channels).to_i
          b = prior.getbyte(i).to_i
          c = i < @channels ? 0 : prior.getbyte(i - @channels).to_i
          delta = case filter
                  when 1 then a
                  when 2 then b
                  when 3 then (a + b) / 2
                  else predict(a, b, c)
                  end
          row.setbyte(i, (row.getbyte(i).to_i + delta) & 255)
        end
      end

      def predict(a, b, c)
        p = a + b - c
        x, y, z = (p - a).abs, (p - b).abs, (p - c).abs
        return a if x <= y && x <= z

        y <= z ? b : c
      end

      def band(lines)
        planes = {} #: Hash[Integer, Array[Integer]]
        lines.each_with_index do |line, y|
          @width.times do |x|
            i = x * @channels
            next if @channels == 4 && line.getbyte(i + 3).to_i < 128

            colour = (line.getbyte(i).to_i >> 6) * 16 + (line.getbyte(i + 1).to_i >> 6) * 4 +
                     (line.getbyte(i + 2).to_i >> 6)
            mask = planes[colour] ||= Array.new(@width, 0)
            mask[x] = mask.fetch(x) | (1 << y)
          end
        end
        planes.map do |colour, mask|
          rgb = [4, 2, 0].map { |shift| ((colour >> shift) & 3) * 100 / 3 }
          "##{colour};2;#{rgb.join(";")}#{mask.map { |bits| (63 + bits).chr }.join}"
        end.join("$")
      end
    end
  end
end
