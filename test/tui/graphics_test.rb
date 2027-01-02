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

  # Draws one frame of 40 by 20, and keeps its cells.
  def frame
    @terminal ||= Ratatui::Terminal.test(40, 20)
    @graphics.start
    @terminal.draw do |frame|
      yield
      @graphics.remove_stale
      @graphics.place(frame)
      @cells = Array.new(20) { |y| Array.new(40) { |x| frame.cell(x, y).symbol } }
    end
    @graphics.present
  end

  def thumbnail(image, left: 2) = frame { @graphics.show(:editor, 1, image, left, 5, 12, 4) }

  def picture(bytes = png(120, 120, noise: true))
    TLRuby::LLM::Image.new(data: [bytes].pack("m0"), mime_type: "image/png")
  end

  def test_kitty_images_are_cells_of_the_frame_with_targeted_deletes
    drawing("TERM" => "xterm-kitty")
    image = picture
    thumbnail(image)
    sent = @cells[5][2]
    keys = sent[/\e_G([^;]+);/, 1].split(",")
    id = keys.find { |key| key.start_with?("i=") }
    assert_includes keys, "q=2"
    assert sent.scan(/\e_G[^;]*;([^\e]*)\e/).flatten.all? { |part| part.size <= 4096 }
    # What is sent is not packed, so the picture has to be small first.
    assert_operator sent.bytesize, :<, 60_000
    assert(@cells[5..8].all? { |row| row[2...14].none?(" ") }, "the picture has not its cells")
    assert_equal [" "] * 2, [@cells[5][1], @cells[5][14]]
    assert_empty @output

    thumbnail(image)
    assert_equal sent, @cells[5][2], "it was made again"
    assert_empty @output
    thumbnail(image, left: 4)
    assert_includes @output, "d=I,#{id}"
    @output.clear
    @graphics.clear
    assert_includes @output, "d=I,"
    refute_includes @output, "d=A"
  end

  def test_iterm_gets_a_valid_image_and_its_reserved_cells_are_erased
    drawing("TERM_PROGRAM" => "iTerm.app")
    thumbnail(picture(png(10, 10)))
    assert @output.start_with?("\e7\e[6;3H")
    assert @output.end_with?("\e8")
    assert_includes @output, "1337;File=inline=1;width=12;height=4:"
    assert_equal [10, 10], size_of(@output[/:([^\a]+)\a/, 1].unpack1("m0"))
    assert_erased
  end

  def test_a_sixel_image_is_in_its_first_cell_and_its_reserved_cells_are_erased
    drawing("TERM" => "xterm-sixel")
    thumbnail(picture(png(10, 10)))
    assert_match(/\A\eP\d+;1;0q"1;1;10;10.*\e\\\z/m, @cells[5][2])
    assert_empty @output
    assert_erased
  end

  def assert_erased
    @output.clear
    @graphics.clear
    assert_equal 4, @output.scan("\e[12X").size
    refute_match(/[\r\n]/, @output)
  end

  # A window that shrinks may leave no room for what was asked for.
  def test_an_image_that_reaches_out_of_the_frame_is_left_out
    drawing("TERM" => "xterm-kitty")
    thumbnail(picture, left: 30)
    assert_equal [" "], @cells.flatten.uniq
  end

  def test_unknown_terminals_and_bad_images_are_not_graphics
    [{}, { "TERM" => "xterm-256color" }, { "TERM" => "xterm-kitty", "TMUX" => "yes" }].each do |env|
      drawing(env)
      refute_predicate @graphics, :supported?
    end
    drawing("TERM" => "xterm-kitty")
    thumbnail(picture("not an image"))
    assert_empty @output
    assert_equal [" "], @cells.flatten.uniq
  end

  def test_a_palette_thumbnail_is_normalized_without_rewriting_the_attachment
    bytes = PNG_SIGNATURE + chunk("IHDR", [2, 1, 8, 3, 0, 0, 0].pack("NNC5")) +
            chunk("PLTE", "\xff\x00\x00".b) + chunk("IDAT", Zlib::Deflate.deflate("\0\0\0")) + chunk("IEND", "")
    drawing("TERM" => "xterm-sixel")
    attachment = picture(bytes)
    thumbnail(attachment)
    assert_match(/\A\eP\d+;1;0q/, @cells[5][2])
    assert_equal bytes, attachment.data.unpack1("m0")
  end

  def test_rgba_transparency_and_all_png_row_filters
    raw = (0..4).map { |filter| [filter, 255, 0, 0, 255, 0, 255, 0, 0].pack("C*") }.join
    bytes = PNG_SIGNATURE + chunk("IHDR", [2, 5, 8, 6, 0, 0, 0].pack("NNC5")) +
            chunk("IDAT", Zlib::Deflate.deflate(raw)) + chunk("IEND", "")
    drawing("TERM" => "xterm-sixel")
    thumbnail(picture(bytes))
    assert_includes @cells[5][2], "\"1;1;2;5"
    assert_match(/#\d+;2;100;0;0/, @cells[5][2])
  end

  def test_status_and_task_slots_share_neither_identity_nor_erasure
    drawing("TERM" => "xterm-kitty")
    image = picture(png(4, 4))
    frame do
      @graphics.show(:status, 1, image, 1, 5, 4, 2)
      @graphics.show(:tasks, 1, image, 8, 5, 4, 2)
      @graphics.show(:unknown, 1, image, 14, 5, 4, 2)
    end
    ids = [1, 8].map { |x| @cells[5][x][/\bi=(\d+)/, 1] }
    assert_equal 2, ids.compact.uniq.size
    assert_equal " ", @cells[5][14]
    frame { @graphics.show(:tasks, 1, image, 8, 5, 4, 2) }
    assert_equal [ids.first], @output.scan(/i=(\d+)/).flatten
    @output.clear
    @graphics.clear
    assert_equal [ids.last], @output.scan(/i=(\d+)/).flatten
  end
end
