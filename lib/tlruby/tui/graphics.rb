# frozen_string_literal: true

require "ratatui"
require "ratatui/image"
require "securerandom"

module TLRuby
  module TUI
    # One screen owns all placements. Callers reserve cells and name a
    # surface and slot; only this class deals with graphics protocols. Images
    # for Kitty and sixel terminals are cells of the frame, which ratatui-image
    # makes; iTerm2 has a protocol it does not know and is written to.
    class Graphics
      Slot = Data.define(:image, :x, :y, :cols, :rows, :id)

      def initialize(env, &write)
        @mode = protocol(env)
        @write = write
        @active = {} #: placements
        @wanted = {} #: placements
        @made = {} #: Hash[Slot, Ratatui::Image::ProtocolImage?]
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
          @made.delete(slot)
          true
        end
      end

      # Puts the images that are cells into +frame+, each made once.
      def place(frame)
        return if @mode == :iterm

        @wanted.each do |key, slot|
          made = @made.fetch(slot) { @made[slot] = made(slot) }
          next @made.delete(slot) unless made && inside?(frame.area, slot)

          made.render(frame, Ratatui::Rect.new(slot.x, slot.y, slot.cols, slot.rows))
          @active[key] = slot
        end
      end

      # Writes the others, after the frame.
      def present
        return unless @mode == :iterm

        @wanted.each do |key, slot|
          next if @active.key?(key)

          payload = iterm(slot) or next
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

      def inside?(area, slot)
        slot.x + slot.cols <= area.x + area.width && slot.y + slot.rows <= area.y + area.height
      end

      # The image in few pixels: the protocols send them all, and not packed.
      def thumbnail(slot, width, height)
        return if slot.image.data.bytesize > Image::MAX_BYTES

        bytes = slot.image.data.unpack1("m0")
        return unless bytes.is_a?(String)

        Ratatui::ImageData.fit(bytes, max_width: slot.cols * width, max_height: slot.rows * height, max_bytes: 65_536,
                                      formats: ["image/png"]).data
      rescue Ratatui::ImageData::Error, ArgumentError
        # A missing preview cannot remove or alter the attachment.
        nil
      end

      def made(slot)
        width, height = @mode == :sixel ? [4, 8] : [8, 18]
        data = thumbnail(slot, width, height) or return
        Ratatui::Image::ProtocolImage.new(data, protocol: @mode.to_s, width: slot.cols, height: slot.rows,
                                                image_id: slot.id)
      rescue ArgumentError, RuntimeError
        nil
      end

      def iterm(slot)
        data = thumbnail(slot, 8, 18) or return
        "\e]1337;File=inline=1;width=#{slot.cols};height=#{slot.rows}:#{[data].pack("m0")}\a"
      end
    end
  end
end
