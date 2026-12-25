# frozen_string_literal: true

require "test_helper"
require "tlruby/tui/gem_art"

# A gem as data: how bright each half cell of it is, and the colours that the
# brightness stands for.
class GemArtTest < Minitest::Test
  GemArt = TLRuby::TUI::GemArt
  GRID = [[nil, 0.5, nil], [0.0, 1.0, 0.25]].freeze
  PALETTE = [[0.0, [10, 0, 0]], [0.5, [110, 20, 40]]].freeze
  HIGHLIGHT = [250, 220, 240].freeze

  def test_it_knows_its_size
    art = gem_of

    assert_equal [3, 2], [art.columns, art.rows]
  end

  def test_colours_run_from_the_darkest_of_the_palette_to_the_highlight
    art = gem_of

    assert_equal [10, 0, 0], art.color(0.0)
    assert_equal [250, 220, 240], art.color(1.0)
    red, green, blue = art.color(0.5)
    assert_in_delta 110, red, 3
    assert_in_delta 20, green, 4
    assert_in_delta 40, blue, 4
    assert_equal art.color(0.0), art.color(-0.3)
    assert_equal art.color(1.0), art.color(1.7), "a passing light goes no further than the highlight"
  end

  def test_a_row_of_half_cells_takes_the_colour_of_each
    art = gem_of

    assert_equal [art.color(0.0), nil, art.color(1.7)], art.colors([-0.3, nil, 1.7])
  end

  def test_it_is_frozen_through_and_leaves_the_callers_data_alone
    grid = [[0.1, nil]]
    palette = [[0.0, [1, 2, 3]], [0.5, [4, 5, 6]]]
    highlight = [7, 8, 9]
    art = GemArt.new(grid: grid, palette: palette, highlight: highlight)

    assert_predicate art, :frozen?
    [art.grid, art.grid.first, art.palette, art.palette.first, art.palette.first.last, art.highlight,
     art.color(0.3)].each { |part| assert_predicate part, :frozen? }
    [grid, grid.first, palette, palette.first, palette.first.last, highlight].each { |part| refute_predicate part, :frozen? }
    grid.first[0] = 0.9
    assert_equal 0.1, art.grid.first.first
  end

  def test_the_same_data_is_the_same_gem
    assert_equal gem_of, gem_of
    refute_equal gem_of, gem_of(highlight: [1, 1, 1])
  end

  def test_the_largest_size_is_taken
    art = gem_of(grid: Array.new(GemArt::MAX_ROWS) { Array.new(GemArt::MAX_COLUMNS, 0.5) })

    assert_equal [32, 24], [art.columns, art.rows]
  end

  def test_a_grid_that_is_not_a_rectangle_of_rows_is_refused
    assert_refused "gem grid must be a list of rows with at least one value", grid: []
    assert_refused "gem grid must be a list of rows with at least one value", grid: [[]]
    assert_refused "gem grid must be a list of rows with at least one value", grid: "rows"
    assert_refused "gem grid must be a list of rows with at least one value", grid: [0.5]
    assert_refused "gem grid is not rectangular: row 2 is 1 wide, row 1 is 2", grid: [[0.1, 0.2], [0.3]]
    assert_refused "gem grid is not rectangular: row 2 is not a list", grid: [[0.1], 0.3]
  end

  def test_a_grid_over_the_maximum_size_is_refused
    assert_refused "gem grid is 33 by 1; the most is 32 columns by 24 rows", grid: [[0.5] * 33]
    assert_refused "gem grid is 1 by 25; the most is 32 columns by 24 rows", grid: [[0.5]] * 25
  end

  def test_a_value_that_is_no_brightness_is_refused
    [1.01, -0.1, Float::NAN, "0.5", :none].each do |value|
      assert_refused "gem grid value at row 1, column 2 must be nil or a number from 0.0 to 1.0, not #{value.inspect}",
                     grid: [[0.5, value]]
    end
  end

  def test_a_colour_that_is_no_colour_is_refused
    [[1, 2], [1, 2, 3, 4], [0, 0, 256], [-1, 0, 0], [0.5, 0, 0], "#102030", nil].each do |color|
      assert_refused "gem highlight must be [red, green, blue], each a whole number from 0 to 255, not #{color.inspect}",
                     highlight: color
      assert_refused "gem palette colour 2 must be [red, green, blue], each a whole number from 0 to 255, " \
                     "not #{color.inspect}", palette: [[0.0, [0, 0, 0]], [0.5, color]]
    end
  end

  def test_a_palette_that_is_no_run_of_levels_and_colours_is_refused
    pairs = "gem palette must be a list of at least two [level, colour] pairs"
    assert_refused pairs, palette: []
    assert_refused pairs, palette: [[0.0, [0, 0, 0]]]
    assert_refused pairs, palette: [[0.0, [0, 0, 0]], [0.5]]
    assert_refused pairs, palette: "wine"
    levels = "gem palette levels must begin at 0.0 and rise to less than 1.0"
    assert_refused levels, palette: [[0.1, [0, 0, 0]], [0.5, [1, 1, 1]]]
    assert_refused levels, palette: [[0.0, [0, 0, 0]], [0.0, [1, 1, 1]]]
    assert_refused levels, palette: [[0.0, [0, 0, 0]], [1.0, [1, 1, 1]]]
    assert_refused levels, palette: [[0.0, [0, 0, 0]], ["0.5", [1, 1, 1]]]
  end

  private

  def gem_of(grid: GRID, palette: PALETTE, highlight: HIGHLIGHT)
    GemArt.new(grid: grid, palette: palette, highlight: highlight)
  end

  def assert_refused(message, **parts)
    error = assert_raises(ArgumentError) { gem_of(**parts) }
    assert_equal message, error.message
  end
end
