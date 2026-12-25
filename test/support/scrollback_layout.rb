# frozen_string_literal: true

# A layout for tests that wraps as TLRuby::TUI::Cells does: rows break after a
# space where one is there and inside a word otherwise, continuation rows lose
# their leading spaces, and every row has a margin of one column.
module ScrollbackLayout
  WIDE = /[\p{Hangul}\p{Han}\p{Emoji_Presentation}]/

  def self.width(cluster) = cluster.match?(WIDE) ? 2 : 1

  # The same as a proc, which is what the program hands over.
  WIDTH = ->(cluster) { width(cluster) }

  def self.call(line, width)
    wide = [width - 2, 1].max
    clusters = line.runs.flat_map { |text, style| text.grapheme_clusters.map { |cluster| [cluster, style] } }
    indent = line.indent >= wide / 2 ? 0 : line.indent
    ranges(clusters.map(&:first), wide - indent).map.with_index do |range, row|
      first = range.begin
      first += 1 while row.positive? && clusters[first]&.first == " " && first < range.end
      runs = clusters[first...range.end].to_a.chunk_while { |one, two| one.last == two.last }
                                       .map { |part| [part.map(&:first).join, part.first.last] }
      runs.unshift([" " * indent, :text]) if row.positive? && indent.positive?
      [[" ", :text], *runs]
    end
  end

  def self.ranges(clusters, wide)
    ranges = []
    start = used = index = 0
    space = nil
    while index < clusters.size
      cells = width(clusters[index])
      if used + cells > wide && index > start
        cut = clusters[index] == " " || !space ? index : space
        ranges << (start...cut)
        start = cut
        used = clusters[start...index].sum { |cluster| width(cluster) }
        space = nil
        next
      end
      used += cells
      index += 1
      space = index if clusters[index - 1] == " "
    end
    ranges << (start...clusters.size)
  end

  def self.text(row) = row.map(&:first).join
end
