# frozen_string_literal: true

require "ratatui"
require "securerandom"
require_relative "../image"
require_relative "sixel"

module TLRuby
  module TUI
    # One screen owns all placements. Callers reserve cells and name a
    # surface and slot; only this class writes graphics protocol bytes.
    class Graphics
      Slot = Data.define(:image, :x, :y, :cols, :rows, :id)

      def initialize(env, &write)
        @mode = protocol(env)
        @write = write
        @active = {} #: placements
        @wanted = {} #: placements
        @serial = SecureRandom.random_number(1 << 30)
      end

      def supported? = !@mode.nil? && @mode != :off

      # Primary device attributes advertise sixel as option 4.
      def attributes(response)
        options = response.delete_prefix("\e[?").delete_suffix("c").split(";").drop(1)
        @mode ||= :sixel if options.include?("4")
      end

      def start
        @wanted.clear
      end

      def show(surface, key, image, x, y, cols, rows)
        return unless supported? && %i[editor tasks status].include?(surface)
        return unless x >= 0 && y >= 0 && cols.between?(1, 16) && rows.between?(1, 6)

        name = [surface, key] #: [Symbol, Integer]
        live = @active[name]
        if live && live.image.equal?(image) && live.x == x && live.y == y && live.cols == cols && live.rows == rows
          @wanted[name] = live
        else
          @serial = @serial % 0xffff_ffff + 1
          @wanted[name] = Slot.new(image, x, y, cols, rows, @serial)
        end
      end

      # Called before the text backend flushes its frame.
      def remove_stale
        @active.delete_if do |key, slot|
          next false if @wanted[key].equal?(slot)

          @write.call(erase(slot))
          true
        end
      end

      def present
        @wanted.each do |key, slot|
          next if @active.key?(key)

          payload = raster(slot) or next
          @write.call("\e7\e[#{slot.y + 1};#{slot.x + 1}H#{payload}\e8")
          @active[key] = slot
        end
      end

      def clear
        start
        remove_stale
      end

      private

      def protocol(env)
        return :off if %w[TMUX STY].any? { |name| !env[name].to_s.empty? }

        term = env["TERM"].to_s
        return :off if term == "dumb" || term.start_with?("tmux", "screen")
        return :kitty if term == "xterm-kitty" || !env["KITTY_WINDOW_ID"].to_s.empty?
        return :iterm if env["TERM_PROGRAM"] == "iTerm.app"

        :sixel if term.end_with?("-sixel")
      end

      def erase(slot)
        return "\e_Ga=d,d=I,i=#{slot.id},q=2;\e\\" if @mode == :kitty

        cells = slot.rows.times.map { |row| "\e[#{slot.y + 1 + row};#{slot.x + 1}H\e[#{slot.cols}X" }
        "\e7#{cells.join}\e8"
      end

      def raster(slot)
        return if slot.image.data.bytesize > Image::MAX_BYTES

        bytes = slot.image.data.unpack1("m0")
        return unless bytes.is_a?(String)

        width, height = @mode == :sixel ? [slot.cols * 4, slot.rows * 8] : [slot.cols * 8, slot.rows * 18]
        image = Ratatui::ImageData.fit(bytes, max_width: width, max_height: height, max_bytes: 65_536,
                                             formats: ["image/png"])
        if @mode == :sixel
          # fit can return a small indexed or interlaced PNG unchanged.
          # Normalize that thumbnail alone to an RGB scanline layout.
          unless image.data.getbyte(24) == 8 && [2, 6].include?(image.data.getbyte(25)) && image.data.getbyte(28) == 0
            jpeg = Ratatui::ImageData.fit(image.data, max_width: width, max_height: height, max_bytes: 65_536,
                                                      formats: ["image/jpeg"])
            image = Ratatui::ImageData.fit(jpeg.data, max_width: width, max_height: height, max_bytes: 65_536,
                                                      formats: ["image/png"])
          end
          return Sixel.new(image).encode
        end

        payload = [image.data].pack("m0")
        return kitty(slot, payload) if @mode == :kitty

        "\e]1337;File=inline=1;width=#{slot.cols};height=#{slot.rows}:#{payload}\a"
      rescue Ratatui::ImageData::Error, ArgumentError
        # A missing preview cannot remove or alter the attachment.
        nil
      end

      def kitty(slot, payload)
        first = "a=T,f=100,i=#{slot.id},c=#{slot.cols},r=#{slot.rows},C=1,q=2,"
        chunks = payload.scan(/.{1,4096}/)
        chunks.each_with_index.map do |chunk, index|
          "\e_G#{first if index.zero?}m=#{index + 1 < chunks.size ? 1 : 0};#{chunk}\e\\"
        end.join
      end
    end
  end
end
