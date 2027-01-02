# frozen_string_literal: true

# Ways in which programs cut text at a width, for samples made from a known
# original. None of them uses the code under test: the widths of characters
# are ratatui's, and `rows` is tlruby's own wrapper of the screen.

require "tlruby/tui/transcript"

module WrapSamples
  Cells = TLRuby::TUI::Cells

  def self.cells(text) = text.grapheme_clusters.sum { |cluster| Cells.width(cluster) }

  # As the screen of tlruby wraps: after a space where one is there, else at
  # the column.
  def self.screen(text, width)
    clusters = text.grapheme_clusters
    Cells.rows(clusters, clusters.map { |cluster| Cells.width(cluster) }, width, " ").map { |range| clusters[range].join.strip }.reject(&:empty?)
  end

  # As a terminal cuts a long line, copied without the blank cells at the end.
  def self.terminal(text, width)
    rows = [+""]
    used = 0
    text.each_grapheme_cluster do |cluster|
      wide = Cells.width(cluster)
      if used + wide > width
        rows << +""
        used = 0
      end
      rows.last << cluster
      used += wide
    end
    rows.map(&:rstrip)
  end

  # As `fmt` and most word wrappers do: words stay whole, and one that is wider
  # than the column stands on a row of its own, over the edge.
  def self.words(text, width)
    text.split(" ").each_with_object([]) do |word, rows|
      if rows.empty? || cells(rows.last) + 1 + cells(word) > width
        rows << word.dup
      else
        rows.last << " " << word
      end
    end
  end

  # As a wrapper that knows Chinese, Japanese and Korean may break between any
  # two syllables, but keeps the words of other writing whole.
  def self.syllables(text, width)
    rows = [+""]
    text.scan(/[가-힣]|[^가-힣 ]+| /) do |piece|
      if cells(rows.last) + cells(piece) > width
        rows << +""
        next if piece == " "
      end
      rows.last << piece
    end
    rows.map(&:rstrip).reject(&:empty?)
  end

  # Set in from the left, as a program shows an answer. With +selected+, the
  # copy begins at the first letter, so the first row has no margin.
  def self.margin(rows, spaces, selected: false)
    set = rows.map { |row| "#{" " * spaces}#{row}" }
    set[0] = rows[0] if selected
    set
  end

  # Filled with spaces to the full width.
  def self.padded(rows, width) = rows.map { |row| row + (" " * [width - cells(row), 0].max) }

  def self.wrap(how, text, width)
    case how
    when :screen then screen(text, width)
    when :terminal then terminal(text, width)
    when :words then words(text, width)
    when :syllables then syllables(text, width)
    when :margin then margin(screen(text, width - 2), 2)
    when :selected then margin(screen(text, width - 2), 2, selected: true)
    when :padded then padded(screen(text, width), width)
    else raise ArgumentError, how.to_s
    end
  end

  # One sample: what is pasted and what should come of it, nil when nothing
  # should change.
  Sample = Data.define(:name, :pasted, :expected)

  # A paste made of +blocks+: a [how, width, text] to be cut and joined again,
  # or a string that stays as it is. Blocks are set apart by +between+.
  def self.joined(name, *blocks, between: "\n\n")
    pasted = blocks.map { |block| block.is_a?(String) ? block : wrap(block[0], block[2], block[1]).join("\n") }
    expected = blocks.map do |block|
      next block if block.is_a?(String)

      block[0] == :margin || block[0] == :selected ? "#{" " * (block[0] == :margin ? 2 : 0)}#{block[2]}" : block[2]
    end
    Sample.new(name: name, pasted: pasted.join(between), expected: expected.join(between))
  end

  def self.kept(name, text) = Sample.new(name: name, pasted: text, expected: nil)

  # Spaces at the end of a row say nothing about the text.
  def self.rows_of(text) = text.split("\n", -1).map(&:rstrip)
end
