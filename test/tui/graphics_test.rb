# frozen_string_literal: true

require "test_helper"
require "support/images"
require "tlruby/image"
require "tlruby/tui/graphics"

class GraphicsTest < Minitest::Test
  include TestImages

  def drawing(env)
    @output = +""
    @graphics = TLRuby::TUI::Graphics.new(env) { |bytes| @output << bytes }
  end

  def thumbnail(image, left: 2)
    @graphics.start
    @graphics.show(:editor, 1, image, left, 5, 12, 4)
    @graphics.remove_stale
    @graphics.present
  end

  def picture(bytes = png(120, 120, noise: true))
    TLRuby::LLM::Image.new(data: [bytes].pack("m0"), mime_type: "image/png")
  end

  def test_kitty_has_only_bounded_chunks_and_owned_targeted_deletes
    drawing("TERM" => "xterm-kitty")
    image = picture
    thumbnail(image)
    chunks = @output.scan(/\e_G([^;]+);([^\e]*)\e\\/)
    assert_operator chunks.size, :>, 1
    assert chunks.all? { |_, payload| payload.size <= 4096 }
    id = chunks.first.first[/i=(\d+)/, 1]
    refute_nil id
    assert_match(/C=1/, chunks.first.first)
    assert_equal [72, 72], size_of(chunks.map(&:last).join.unpack1("m0"))
    assert_cursor
    @output.clear
    thumbnail(image)
    assert_empty @output
    thumbnail(image, left: 4)
    assert_includes @output, "d=I,i=#{id}"
    @output.clear
    @graphics.clear
    assert_includes @output, "d=I,"
    refute_includes @output, "d=A"
  end

  def assert_cursor
    assert @output.start_with?("\e7\e[6;3H")
    assert @output.end_with?("\e8")
  end

  def test_iterm_and_sixel_use_valid_images_and_erase_only_the_reserved_cells
    [{ "TERM_PROGRAM" => "iTerm.app" }, { "TERM" => "xterm-sixel" }].each do |env|
      drawing(env)
      thumbnail(picture(png(10, 10)))
      assert_cursor
      if env["TERM_PROGRAM"]
        assert_includes @output, "1337;File=inline=1;width=12;height=4:"
        assert_equal [10, 10], size_of(@output[/:([^\a]+)\a/, 1].unpack1("m0"))
      else
        assert_includes @output, "\eP0;1;0q\"1;1;10;10"
        assert_match(/#\d+;2;\d+;\d+;\d+/, @output)
        assert_includes @output, "\e\\"
      end
      @output.clear
      @graphics.clear
      assert_equal 4, @output.scan("\e[12X").size
      refute_match(/[\r\n]/, @output)
    end
  end

  def test_unknown_terminals_and_bad_images_are_not_graphics
    [{}, { "TERM" => "xterm-256color" }, { "TERM" => "xterm-kitty", "TMUX" => "yes" }].each do |env|
      drawing(env)
      refute_predicate @graphics, :supported?
    end
    drawing("TERM" => "xterm-kitty")
    thumbnail(picture("not an image"))
    assert_empty @output
  end

  def test_a_palette_thumbnail_is_normalized_without_rewriting_the_attachment
    bytes = PNG_SIGNATURE + chunk("IHDR", [2, 1, 8, 3, 0, 0, 0].pack("NNC5")) +
            chunk("PLTE", "\xff\x00\x00".b) + chunk("IDAT", Zlib::Deflate.deflate("\0\0\0")) + chunk("IEND", "")
    drawing("TERM" => "xterm-sixel")
    attachment = picture(bytes)
    thumbnail(attachment)
    assert_includes @output, "\eP0;1;0q"
    assert_equal bytes, attachment.data.unpack1("m0")
  end

  def test_rgba_transparency_and_all_png_row_filters
    raw = (0..4).map { |filter| [filter, 255, 0, 0, 255, 0, 255, 0, 0].pack("C*") }.join
    bytes = PNG_SIGNATURE + chunk("IHDR", [2, 5, 8, 6, 0, 0, 0].pack("NNC5")) +
            chunk("IDAT", Zlib::Deflate.deflate(raw)) + chunk("IEND", "")
    drawing("TERM" => "xterm-sixel")
    thumbnail(picture(bytes))
    assert_includes @output, "\eP0;1;0q\"1;1;2;5"
    assert_includes @output, "#48;2;100;0;0"
  end

  def test_status_and_task_slots_share_neither_identity_nor_erasure
    drawing("TERM" => "xterm-kitty")
    image = picture(png(4, 4))
    @graphics.start
    @graphics.show(:status, 1, image, 1, 5, 4, 2)
    @graphics.show(:tasks, 1, image, 8, 5, 4, 2)
    @graphics.show(:unknown, 1, image, 14, 5, 4, 2)
    @graphics.present
    ids = @output.scan(/i=(\d+)/).flatten
    assert_equal 2, ids.uniq.size
    @output.clear
    @graphics.start
    @graphics.show(:tasks, 1, image, 8, 5, 4, 2)
    @graphics.remove_stale
    @graphics.present
    assert_equal [ids.first], @output.scan(/i=(\d+)/).flatten
    @output.clear
    @graphics.clear
    assert_equal [ids.last], @output.scan(/i=(\d+)/).flatten
  end
end
