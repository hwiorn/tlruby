# frozen_string_literal: true

require "test_helper"
require "support/pty_screen"
require "support/terminal_film"

# The pictures of the GIF in the README, which script/demo makes. Cells that are
# known are drawn where a terminal has them.
class DemoFilmTest < Minitest::Test
  LEFT = TerminalFilm::PADDING
  TOP = TerminalFilm::PADDING
  WIDE = TerminalFilm::CELL_WIDTH
  HIGH = TerminalFilm::CELL_HEIGHT

  def rows(bytes, cols: 20)
    grid = PTYScreen::Grid.new(cols, 2)
    grid.feed(bytes.b)
    grid.styled
  end

  def drawn(bytes, cursor: nil) = TerminalFilm.svg(rows(bytes), cursor: cursor)

  def rect(x, y, width, height, fill) = %(<rect x="#{x}" y="#{y}" width="#{width}" height="#{height}" fill="#{fill}"/>)

  def test_text_starts_at_its_column_with_its_colour_and_weight
    picture = drawn("  \e[1;38;2;255;0;0mab\e[0m cd")

    assert_match(/<text x="#{LEFT + (2 * WIDE)}" [^>]*fill="#ff0000" font-weight="bold"[^>]*>ab</, picture)
    assert_match(/<text x="#{LEFT + (5 * WIDE)}" [^>]*fill="#{TerminalFilm::TEXT}"[^>]*>cd</, picture)
  end

  def test_italic_and_underlined_text_is_drawn_as_such
    picture = drawn("\e[3mx\e[23m \e[4my\e[24m")

    assert_match(/font-style="italic"[^>]*>x</, picture)
    assert_includes picture, rect(LEFT + (2 * WIDE), TOP + HIGH - 3, WIDE, 1, TerminalFilm::TEXT)
  end

  def test_a_wide_character_takes_two_cells
    assert_match(/<text x="#{LEFT + (2 * WIDE)}" [^>]*>a</, drawn("안a"))
  end

  def test_blocks_fill_their_part_of_the_cell_and_are_no_letters
    picture = drawn("\e[38;5;1;48;5;4m▀▄\e[0m█")

    assert_includes picture, rect(LEFT, TOP, 2 * WIDE, HIGH, TerminalFilm::PALETTE[4])
    assert_includes picture, rect(LEFT, TOP, WIDE, HIGH / 2, TerminalFilm::PALETTE[1])
    assert_includes picture, rect(LEFT + WIDE, TOP + (HIGH / 2), WIDE, HIGH / 2, TerminalFilm::PALETTE[1])
    assert_includes picture, rect(LEFT + (2 * WIDE), TOP, WIDE, HIGH, TerminalFilm::TEXT)
    refute_match(/[▀▄█]/, picture)
  end

  def test_lines_of_a_box_reach_the_edges_of_their_cells
    picture = drawn("──│")
    middle = TOP + (HIGH / 2) - 1

    assert_includes picture, rect(LEFT, middle, (WIDE / 2) + 1, 2, TerminalFilm::TEXT)
    assert_includes picture, rect(LEFT + (WIDE / 2) - 1, middle, (WIDE / 2) + 1, 2, TerminalFilm::TEXT)
    assert_includes picture, rect(LEFT + (2 * WIDE) + (WIDE / 2) - 1, TOP, 2, (HIGH / 2) + 1, TerminalFilm::TEXT)
    refute_match(/[─│]/, picture)
  end

  def test_reverse_and_the_cursor_swap_the_colours
    [drawn("\e[7mz"), drawn("z", cursor: [0, 0])].each do |picture|
      assert_includes picture, rect(LEFT, TOP, WIDE, HIGH, TerminalFilm::TEXT)
      assert_match(/fill="#{TerminalFilm::GROUND}"[^>]*>z</, picture)
    end
  end

  def test_the_marks_of_xml_are_escaped
    assert_match(/>a&lt;b&amp;c&gt;</, drawn("a<b&c>"))
  end

  def test_drawing_leaves_the_cells_as_they_are
    cells = rows("abc def")
    TerminalFilm.svg(cells)

    assert_equal %w[a b c], cells.first.first(3).map(&:first)
  end

  def frame(at, text, waiting: true) = TerminalFilm::Frame.new(at: at, rows: rows(text), cursor: nil, waiting: waiting)

  def texts(shown) = shown.map { |one, _| one.rows.first.map(&:first).join.rstrip }

  def test_a_wait_is_cut_and_what_appears_is_kept
    frames = [frame(0, "go"), frame(1, "go |"), frame(5, "go /"), frame(9, "go -"),
              frame(10, "the answer is here"), frame(11, "the answer is here")]
    shown = TerminalFilm.cut(frames, idle: 2.0, last: 3.0)

    assert_equal ["go", "go |", "the answer is here"], texts(shown)
    assert_equal [1.0, 2.0, 3.0], shown.map(&:last)
  end

  def test_what_the_user_types_is_not_cut_and_a_picture_can_be_held
    frames = [frame(0, "a", waiting: false), frame(1, "ab", waiting: false), frame(2, "abc", waiting: false)]
    shown = TerminalFilm.cut(frames, idle: 0.1, last: 1.0, holds: { /ab/ => 2.5 })

    assert_equal [1.0, 2.5, 1.0], shown.map(&:last)
  end

  def test_a_key_a_home_folder_and_an_address_are_found
    secrets = { "the key" => "sk-or-123456", "the home folder" => "/home/someone" }

    assert_equal ["the key", "the home folder", "an e-mail address"],
                 TerminalFilm.leaks("sk-or-123456 in /home/someone by a@b.example", secrets)
    assert_empty TerminalFilm.leaks("~/demo on main", secrets)
  end
end
