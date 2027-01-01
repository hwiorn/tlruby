# frozen_string_literal: true

require "ratatui"
require_relative "compat"

module TLRuby
  module TUI
    # Optional native image preview adapter for ratatui-rb 0.6.0 + `ratatui-image`.
    # Uses immutable cell diff metadata (`Cell#with_diff_option`) so unchanged
    # image placements are skipped by the terminal diff pass. Fails safe to nil
    # when the extension gem or terminal protocol is unavailable.
    module ImagePreview
      KITTY_PROGRAMS = %w[ghostty WezTerm iTerm.app herdr].freeze
      SIXEL_TERMS = /\A(?:foot|mlterm|yaft|contour)|sixel/i

      module_function

      def detect_protocol(env = ENV)
        program = env["TERM_PROGRAM"].to_s
        term = env["TERM"].to_s
        return :kitty if KITTY_PROGRAMS.include?(program) || term.include?("kitty") || env["KITTY_WINDOW_ID"]
        return :sixel if SIXEL_TERMS.match?(term)

        nil
      end

      def available?(env = ENV)
        !detect_protocol(env).nil? && !!Compat.available_extensions[:image] && Compat.cell_diff_metadata?
      end

      def build(bytes, width:, height:, env: ENV, protocol: nil, image_id: 1)
        proto = protocol || detect_protocol(env)
        return nil unless proto && bytes && !bytes.empty? && width.positive? && height.positive?
        return nil unless Compat.available_extensions[:image] && Compat.cell_diff_metadata?

        Object.const_get("Ratatui::Image::ProtocolImage").new(
          bytes,
          protocol: proto,
          width: width,
          height: height,
          image_id: image_id
        )
      rescue NameError, ArgumentError, RuntimeError
        nil
      end

      def render(image, target, area)
        return false unless image && target && area

        image.render(target, area)
        true
      rescue ArgumentError, RuntimeError
        false
      end

      def delete_sequence(image)
        return nil unless image&.respond_to?(:delete_sequence)

        image.delete_sequence
      end
    end
  end
end
