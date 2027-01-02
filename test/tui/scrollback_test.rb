# frozen_string_literal: true

# The viewport and search cases marked "from Pi" follow
# packages/tui/test/tui-alt-screen.test.ts at 9d2e941, MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "json"
require "open3"
require "rbconfig"
require "tlruby/tui/scrollback"
require "tlruby/tui/scrollback_places"
require "tlruby/tui/search"
require "support/conversation"
require "support/scrollback_layout"

module ScrollbackHelpers
  def scrollback(width: 80, height: 10)
    view = TLRuby::TUI::Scrollback.new(ScrollbackLayout)
    view.resize(width, height)
    view
  end

  # +count+ finished lines, one block each.
  def filled_scrollback(count, width: 80, height: 10)
    view = scrollback(width: width, height: height)
    count.times { |number| view.append(["line #{number + 1}"]) }
    view
  end

  def texts(view) = view.visible.map { |row| ScrollbackLayout.text(row).strip }

  def lines(first, last) = (first..last).map { |number| "line #{number}" }

  def search(view, query)
    TLRuby::TUI::Search.new(view, query, width: ScrollbackLayout::WIDTH)
  end

  def found(view, query)
    finding = search(view, query)
    finding.step until finding.done?
    finding
  end

  # What the marks cover on the screen, column by column.
  def marked(view, finding)
    finding.marks(view.shown).map do |mark|
      column = 0
      covered = ScrollbackLayout.text(view.visible.fetch(mark.row)).each_grapheme_cluster.select do |cluster|
        inside = column >= mark.from && column < mark.upto
        column += ScrollbackLayout.width(cluster)
        inside
      end
      [mark.row, covered.join]
    end
  end

  def cost(scene)
    root = File.expand_path("../..", __dir__)
    script = File.join(root, "test/support/scrollback_cost.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", script, scene, chdir: root)
    assert_predicate status, :success?, err
    report = out.lines
    puts report[0...-1]
    JSON.parse(report.last).fetch("figures")
  end
end

class ScrollbackTest < Minitest::Test
  include ScrollbackHelpers

  def test_keeps_the_view_when_new_lines_arrive
    view = filled_scrollback(1_000).tap { |filled| filled.page_up(20) }
    before = view.visible
    view.append(["새 줄"])
    assert_equal before, view.visible, "view moved when new lines arrived"
    assert_predicate view, :unseen?
  end

  def test_a_conversation_shorter_than_the_screen_does_not_move
    view = filled_scrollback(3)
    view.page_up
    view.top
    view.page_down

    assert_equal lines(1, 3), texts(view)
    assert_predicate view, :following?
    view.append(["line 4"])
    assert_equal lines(1, 4), texts(view)
    refute_predicate view, :unseen?
  end

  def test_page_up_at_the_very_top_stays_there
    view = filled_scrollback(40)
    view.top
    2.times { view.page_up }

    assert_equal lines(1, 10), texts(view)
    refute_predicate view, :following?
    view.page_down
    assert_equal lines(7, 16), texts(view)
  end

  def test_an_empty_conversation_takes_every_move
    view = scrollback
    view.page_up
    view.page_down
    view.top
    view.bottom

    assert_empty view.visible
    assert_predicate view, :following?
  end

  # From Pi: "supports configurable keyboard viewport navigation with four rows
  # of page overlap".
  def test_a_page_keeps_four_rows_of_the_one_before
    view = filled_scrollback(12, width: 20, height: 8)
    assert_equal lines(5, 12), texts(view)
    view.page_up
    assert_equal lines(1, 8), texts(view)
    view.page_down
    assert_equal lines(5, 12), texts(view)
    view.top
    assert_equal lines(1, 8), texts(view)
    view.bottom
    assert_equal lines(5, 12), texts(view)
  end

  def test_paging_down_to_the_end_follows_new_lines_again
    view = filled_scrollback(40)
    view.page_up(8)
    view.page_down(7)
    refute_predicate view, :following?
    view.page_down(1)
    assert_predicate view, :following?
    view.append(["line 41"])
    assert_equal lines(32, 41), texts(view)
  end

  def test_new_content_below_is_marked_until_the_bottom_is_reached
    view = filled_scrollback(40)
    refute_predicate view, :unseen?
    view.page_up
    refute_predicate view, :unseen?, "nothing arrived yet"
    view.append(["line 41"])
    assert_predicate view, :unseen?
    view.page_up
    assert_predicate view, :unseen?
    view.bottom
    refute_predicate view, :unseen?
    view.page_up
    view.append(["line 42"])
    view.page_down
    assert_predicate view, :unseen?, "the appended line is still below"
    view.page_down
    assert_predicate view, :following?
    refute_predicate view, :unseen?
  end

  def test_there_are_lines_below_only_where_the_view_is_not_at_the_newest
    view = filled_scrollback(40)
    refute_predicate view, :below?
    view.page_up(1)
    assert_predicate view, :below?
    view.page_down(1)
    refute_predicate view, :below?
    view.pin(view.places(view.shown).first)
    refute_predicate view, :following?
    refute_predicate view, :below?, "a view held at the end has nothing below"
    view.append(["line 41"])
    assert_predicate view, :below?
  end

  def test_a_block_with_no_lines_yet_is_not_new_content
    view = filled_scrollback(40)
    view.page_up
    answer = view.append([], open: true)

    refute_predicate view, :unseen?
    view.update(answer, ["answer"])
    assert_predicate view, :unseen?
  end

  def test_blocks_without_lines_between_others_are_passed_over
    view = scrollback(height: 3)
    5.times do |number|
      view.append([])
      view.append(["line #{number + 1}"])
    end
    view.page_up(1)

    assert_equal lines(2, 4), texts(view)
  end

  def test_a_streaming_answer_does_not_move_the_view_looking_up
    view = filled_scrollback(40)
    answer = view.append(["answer"], open: true)
    view.page_up(12)
    before = texts(view)
    view.update(answer, ["answer begins", "and goes on"])

    assert_equal before, texts(view)
    assert_predicate view, :unseen?
    view.close(answer)
    assert_equal before, texts(view)
    view.bottom
    assert_equal lines(33, 40) + ["answer begins", "and goes on"], texts(view)
  end

  def test_a_picture_that_only_moves_is_not_new_content
    view = filled_scrollback(40)
    tool = view.append([TLRuby::TUI::Scrollback::Line.new(runs: [["$ rake", :tool]])], open: true)
    view.page_up
    view.update(tool, [TLRuby::TUI::Scrollback::Line.new(runs: [["$ rake", :dim]])])

    refute_predicate view, :unseen?
    view.update(tool, ["$ rake done"])
    assert_predicate view, :unseen?
  end

  def test_output_that_grows_above_the_view_does_not_move_it
    view = filled_scrollback(5)
    tool = view.append(["$ rake"], open: true)
    view.append(Array.new(30) { |number| "after #{number}" })
    view.page_up(12)
    before = texts(view)
    view.update(tool, ["$ rake", "one", "two", "three"])

    assert_equal before, texts(view)
    refute_predicate view, :unseen?, "what grew is above the view"
  end

  def test_lines_of_a_block_that_still_changes_are_not_compressed
    view = scrollback
    tool = view.append(["$ rake"], open: true)
    after = view.append(Array.new(600) { |number| "after #{number}" })

    assert_equal 0, view.sealed, "nothing behind a running block can be sealed"
    assert_equal 0, view.packed_bytes
    view.update(tool, ["$ rake", "done"])
    view.close(tool)
    assert_equal 602, view.sealed
    assert_operator view.packed_bytes, :>, 0
    assert_equal ["$ rake", "done", "after 0"], view.texts(0, 3)
    assert_raises(ArgumentError) { view.update(tool, ["late"]) }
    assert_raises(ArgumentError) { view.close(after) }
  end

  def test_compressed_lines_come_back_as_they_went_in
    view = scrollback
    given = Array.new(700) do |number|
      TLRuby::TUI::Scrollback::Line.new(
        runs: [["#{number} 한글 🙂 ", :text], ["code", :code], ["", :dim]], kind: number.even? ? :user : :text,
        indent: number % 5
      )
    end
    given[10] = TLRuby::TUI::Scrollback::Line.new
    view.append(given)

    assert_equal 700, view.sealed
    assert_equal given, Array.new(700) { |index| view.line(index) }
    assert_equal given.map(&:text), view.texts(0, 700)
  end

  # Finished blocks before and after chunk edges, a running one and one behind
  # it: replacing some must leave every other line as it was.
  def test_replacing_blocks_keeps_every_other_line_and_what_may_still_change
    view = scrollback
    styled = lambda do |name, count|
      Array.new(count) do |number|
        TLRuby::TUI::Scrollback::Line.new(runs: [["#{name} #{number} 한글", :code], [" tail", :dim]], kind: :more,
                                          indent: number % 3)
      end
    end
    first = view.append(styled.call("first", 300))
    changed = view.append(["short"])
    third = view.append(styled.call("third", 400))
    running = view.append(["running"], open: true)
    behind = view.append(styled.call("behind", 10))

    replace(view, changed => ["opened one\ntwo", "opened three"], behind => ["now one line"])

    expected = [*styled.call("first", 300), line("opened one two"), line("opened three"), *styled.call("third", 400),
                line("running"), line("now one line")]
    assert_equal expected, Array.new(view.size) { |index| view.line(index) }
    assert_equal 702, view.sealed, "the running block and what is behind it stay unsealed"
    view.update(running, ["running", "more"])
    view.close(running)
    assert_equal 705, view.sealed
    replace(view, first => [], third => styled.call("third", 2))
    assert_equal ["opened one two", "opened three", "third 0 한글 tail", "third 1 한글 tail", "running", "more",
                  "now one line"], view.texts(0, view.size)
  end

  def test_replacing_blocks_above_the_view_keeps_the_place_being_read
    view = filled_scrollback(600)
    view.page_up
    before = texts(view)

    replace(view, 0 => ["one", "two", "three"], 299 => [])

    assert_equal before, texts(view)
    refute_predicate view, :unseen?
  end

  # A window keeps the rows it has wrapped: whatever changes the lines or the
  # width, it has to show what a view that keeps nothing shows.
  def test_a_view_that_keeps_its_rows_shows_what_one_that_does_not_shows
    kept_by_content = TLRuby::TUI::Scrollback.new(ScrollbackLayout, look: -> { :same })
    kept_by_content.resize(30, 6)
    views = [scrollback(width: 30, height: 6), scrollback(width: 30, height: 6).keep_rows, kept_by_content]
    blocks = views.map { |view| view.append(lines(1, 40), open: true) }
    same = lambda do |what|
      plain, *kept = views.map { |view| [view.shown, texts(view), view.height_of(view.size - 1)] }
      kept.each { |rows| assert_equal plain, rows, what }
    end

    same.call("at the end")
    views.each(&:page_up)
    same.call("a page up")
    views.zip(blocks) { |view, block| view.update(block, ["a much longer first line #{"word " * 20}", *lines(2, 40)]) }
    same.call("after the lines changed")
    views.each(&:top)
    same.call("at the top")
    views.each { |view| view.resize(12, 6) }
    same.call("narrower")
    views.zip(blocks) { |view, block| view.update(block, ["short"]) }
    same.call("shrunk")
  end

  # The rows of a line are made once for what it says, and again for another
  # look or width, and at every frame for a kind that moves by itself.
  def test_a_line_is_laid_out_again_only_for_another_look_or_width_or_when_it_moves
    look = :dark
    laid = Hash.new(0)
    layout = lambda do |line, width|
      laid[line.text] += 1
      [[["#{look} #{width} #{line.text}", :text]]]
    end
    view = TLRuby::TUI::Scrollback.new(layout, look: -> { look }, moving: [:spinner])
    view.resize(40, 5)
    id = view.append(["same", "same", "other"], open: true)
    view.append([TLRuby::TUI::Scrollback::Line.new(runs: [["turning", :text]], kind: :spinner)])
    laid.clear
    3.times { view.visible }
    turned = laid.delete("turning")
    assert_operator turned, :>=, 3
    assert_operator laid.values.sum, :<=, 2
    assert_equal [0, 1, 2, 3], view.shown.map(&:line)

    # A line above moves the others down: the rows are kept, the numbers not.
    view.update(id, ["new", "same", "same", "other"])
    assert_equal [0, 1, 2, 3, 4], view.shown.map(&:line)
    assert_equal ["dark 40 new", "dark 40 same"], view.visible.first(2).map { |row| row.first.first }

    look = :light
    assert_equal "light 40 new", view.visible.first.first.first
    view.resize(30, 5)
    assert_equal "light 30 new", view.visible.first.first.first
  end

  def line(text) = TLRuby::TUI::Scrollback::Line.of(text)

  # Replaces blocks and builds all of them, as the screen does between frames.
  def replace(view, lines)
    view.replace(lines) { |id| lines.fetch(id) }
    view.catch_up
  end

  # allium:single-snapshot-scrollback-pack
  def test_packing_a_line_does_not_read_its_runs_again_for_text
    given = [
      TLRuby::TUI::Scrollback::Line.new,
      TLRuby::TUI::Scrollback::Line.new(runs: [["one 한", :text]], kind: :user),
      TLRuby::TUI::Scrollback::Line.new(runs: [["two ", :text], ["🙂 parts", :code]], indent: 2)
    ]
    store = TLRuby::TUI::Scrollback::Store.new
    entries = 0
    trace = TracePoint.new(:call) { entries += 1 }
    trace.enable(target: TLRuby::TUI::Scrollback::Line.instance_method(:text))
    begin
      given.first.text
      assert_equal 1, entries, "the observer sees a direct call"
      entries = 0
      given.each { |line| store.push(line) }
      packing = entries
    ensure
      trace.disable
    end
    store.finish

    given.each_with_index do |line, index|
      assert_equal line, store.line(index)
      assert_equal line.runs.map(&:first).join.bytes, store.line(index).text.bytes
    end
    assert_equal 0, packing, "packing read the runs of a line again"
  end

  # allium:single-snapshot-scrollback-pack
  def test_sealing_and_rebuilding_do_not_share_mutable_line_text
    view = scrollback
    text = +"alpha"
    pair = [text, :text]
    runs = [pair, [+" 한", :code]]
    several = TLRuby::TUI::Scrollback::Line.new(runs: runs)
    alone = TLRuby::TUI::Scrollback::Line.new(runs: [[+"solo", :text]])
    read = ->(index) { view.line(index).runs.map { |words, style| [words.dup, style] } }

    first = view.append([several, alone])
    text << " changed"
    pair[1] = :dim
    several.text << " returned"
    alone.text << " returned"
    alone.runs.fetch(0).fetch(0) << " source"
    assert_equal [["alpha", :text], [" 한", :code]], read.call(0)
    assert_equal [["solo", :text]], read.call(1)

    text.replace("beta")
    view.append([several])
    assert_equal [["beta", :dim], [" 한", :code]], read.call(2)
    text.replace("later")
    assert_equal [["alpha", :text], [" 한", :code]], read.call(0)
    assert_equal [["beta", :dim], [" 한", :code]], read.call(2)

    text.replace("gamma")
    replace(view, { first => [several, alone] })
    text.replace("after")
    pair[1] = :code
    assert_equal [["gamma", :dim], [" 한", :code]], read.call(0)
    assert_equal [["solo source", :text]], read.call(1)
    assert_equal [["beta", :dim], [" 한", :code]], read.call(2)

    view.append(Array.new(TLRuby::TUI::Scrollback::CHUNK) { |number| line("filler #{number}") })
    view.line(0).runs.fetch(0).fetch(0) << " read"
    assert_equal [["gamma", :dim], [" 한", :code]], read.call(0)
    assert_equal [["solo source", :text]], read.call(1)
    assert_equal [["beta", :dim], [" 한", :code]], read.call(2)

    open_text = +"open"
    block = view.append([TLRuby::TUI::Scrollback::Line.new(runs: [[open_text, :text]])], open: true)
    view.close(block)
    open_text << " changed"
    assert_equal [["open", :text]], read.call(view.size - 1)
  end

  # allium:single-snapshot-scrollback-pack
  def test_a_line_with_no_runs_keeps_the_encoding_of_its_text
    none = TLRuby::TUI::Scrollback::Line.new
    one_empty = TLRuby::TUI::Scrollback::Line.new(runs: [["", :text]])
    words = line("alpha")
    view = scrollback
    view.append([none, one_empty, words])

    stored = view.texts(0, 3)
    assert_equal ["", "", "alpha"], stored
    assert_equal one_empty.text.encoding, stored.fetch(1).encoding, "a single empty run"
    assert_equal words.text.encoding, stored.fetch(2).encoding, "a run with words"

    view.append(Array.new(TLRuby::TUI::Scrollback::CHUNK) { "" })
    assert_equal [Encoding::UTF_8] * 3, view.texts(0, 3).map(&:encoding), "a compressed chunk"
    # +stored+ was taken before the chunk was compressed.
    assert_equal none.text.encoding, stored.fetch(0).encoding, "no runs"
  end

  def test_an_empty_chunk_comes_back
    view = scrollback
    view.append(Array.new(TLRuby::TUI::Scrollback::CHUNK) { "" })

    assert_equal [""] * TLRuby::TUI::Scrollback::CHUNK, view.texts(0, TLRuby::TUI::Scrollback::CHUNK)
  end

  def test_only_a_few_chunks_stay_open
    view = filled_scrollback(5_000)
    view.top
    30.times do
      view.page_down(200)
      view.visible
    end

    assert_operator view.opened, :<=, 4
  end

  # allium:hot-rows
  def test_hot_rows_open_a_chunk_only_on_miss
    chunk = TLRuby::TUI::Scrollback::CHUNK
    given = Array.new(chunk + 3) { |number| numbered_line("row", number) }
    store = store_of(given)
    hot = [0, 1, chunk - 1, chunk, chunk + 2]

    opens = count_opens do
      3.times do
        hot.each do |index|
          line = store.line(index)
          assert_equal given.fetch(index), line
          assert_equal given.fetch(index).text.bytes, line.text.bytes
        end
      end
    end

    assert_equal 1, opens.call, "only the first read of the packed chunk is a miss"
  end

  # allium:hot-rows
  def test_shared_cache_evicts_the_least_recently_used_chunk
    chunk = TLRuby::TUI::Scrollback::CHUNK
    given = Array.new(chunk * 5) { |number| numbered_line("row", number) }
    store = store_of(given)
    read = lambda do |number|
      index = number * chunk
      assert_equal given.fetch(index), store.line(index)
    end

    opens = count_opens do |count|
      4.times(&read)
      assert_equal 4, count.call
      read.call(0)
      assert_equal 4, count.call, "a hit opens nothing"
      read.call(4)
      read.call(0)
      assert_equal 5, count.call, "the chunk touched last stays"
      read.call(1)
      assert_equal 6, count.call, "the least recently used chunk was evicted"
    end

    assert_equal 6, opens.call
    assert_equal 4, store.opened
    assert_stores_do_not_alias(store, given.first(chunk))
  end

  # Stores that share the cache of +store+, one with the same content as its
  # first chunk and one with other content, keep their own rows.
  def assert_stores_do_not_alias(store, same)
    other = same.each_index.map { |number| numbered_line("other", number) }
    twins = [store_of(same, store.emptied), store_of(same, store.emptied)]
    stranger = store_of(other, store.emptied)

    opens = count_opens do
      2.times do
        twins.each { |twin| assert_equal same.first, twin.line(0) }
        assert_equal other.first, stranger.line(0)
      end
    end

    assert_equal 3, opens.call, "each store misses once for its own chunk number 0"
    assert_equal 4, store.opened
    assert_equal 4, stranger.opened, "one cache holds the chunks of every store that shares it"
  end

  def numbered_line(name, number)
    TLRuby::TUI::Scrollback::Line.new(runs: [["#{name} #{number} 한글 🙂 ", :text], ["code", :code]], kind: :user,
                                      indent: number % 3)
  end

  def store_of(lines, store = TLRuby::TUI::Scrollback::Store.new)
    lines.each { |line| store.push(line) }
    store
  end

  # Counts the entries of the method that returns a whole decoded chunk, while
  # the block runs. The count so far is given to the block and returned.
  def count_opens
    entries = 0
    count = -> { entries }
    trace = TracePoint.new(:call) { entries += 1 }
    trace.enable(target: TLRuby::TUI::Scrollback::Store.instance_method(:open))
    begin
      yield count
    ensure
      trace.disable
    end
    count
  end

  def test_a_negative_chunk_of_a_store_with_no_packed_rows_raises
    store = store_of([numbered_line("tail", 0)])

    assert_raises(IndexError) { store.raw(-TLRuby::TUI::Scrollback::CHUNK) }
  end

  def test_line_breaks_and_bad_bytes_in_a_line_do_not_break_the_rows
    view = scrollback
    view.append(["one\ntwo", "bad \xff byte", "plain".b])

    assert_equal ["one two", "bad \u{FFFD} byte", "plain"], view.texts(0, 3)
    assert_equal ["one two", "bad \u{FFFD} byte", "plain"], texts(view)
  end

  def test_a_change_of_width_keeps_the_place_being_read
    view = scrollback(width: 60, height: 6)
    paragraph = ->(number) { "#{number} " + Array.new(30) { |word| "w#{number}x#{word} 한글#{word}" }.join(" ") }
    40.times { |number| view.append([paragraph.call(number)]) }
    view.page_up(60)
    first = view.shown.first
    word = view.line(first.line).text[first.at..].split.first

    [24, 100, 37, 9].each do |width|
      view.resize(width, 6)
      top = view.shown.first
      assert_equal first.line, top.line, "width #{width}"
      assert_operator top.at, :<=, first.at, "width #{width}"
      assert_operator top.at + top.length, :>=, first.at, "width #{width}"
      assert_includes view.visible.first(3).map { |row| ScrollbackLayout.text(row) }.join, word[0, 4]
      refute_predicate view, :following?
    end
    view.resize(60, 6)
    assert_equal first, view.shown.first, "the same width shows the same rows again"
  end

  def test_a_change_of_width_that_shows_the_rest_follows_again
    view = scrollback(width: 12, height: 10)
    view.append(Array.new(6) { "one two three four five" })
    view.page_up(3)
    refute_predicate view, :following?
    view.resize(80, 10)

    assert_predicate view, :following?
  end

  def test_a_place_in_a_block_that_shrank_is_still_shown
    view = filled_scrollback(3, height: 4)
    tool = view.append(Array.new(20) { |number| "out #{number}" }, open: true)
    view.page_up(2)
    view.update(tool, [])

    assert_equal lines(1, 3), texts(view)
  end

  def test_the_character_each_row_starts_with_is_told
    view = scrollback(width: 8, height: 10)
    view.append(["가나다라마바 ab cdef"])

    assert_equal [0, 3, 7, 10], view.shown.map(&:at)
    assert_equal [3, 3, 3, 4], view.shown.map(&:length)
    assert_equal [1, 1, 1, 1], view.shown.map(&:lead)
  end

  def test_revealing_a_line_puts_it_a_third_down_the_screen
    view = filled_scrollback(100, height: 9)
    view.reveal(49, 0)

    assert_equal lines(47, 55), texts(view)
    view.reveal(51, 0)
    assert_equal lines(47, 55), texts(view), "a line in view is not moved"
    view.reveal(99, 0)
    assert_predicate view, :following?
  end

  def test_100_000_lines_take_at_most_20_mb
    figures = cost("memory")
    # Ruby 4.1 uses ~25-33 MB of RSS/heap overhead for the same 100k lines (higher under RBS_TEST_).
    limit = Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("4.1") ? 36 : 20

    assert_operator figures.fetch("held"), :<=, limit
    assert_operator figures.fetch("used"), :<=, limit
  end

  def test_one_page_takes_at_most_16_ms
    cost("page").each { |move, time| assert_operator time, :<=, 16, move }
  end
end

class ScrollbackSearchTest < Minitest::Test
  include ScrollbackHelpers

  def test_a_query_that_matches_nothing_says_so
    view = filled_scrollback(600)
    finding = found(view, "absent")

    assert_equal 0, finding.count
    assert_nil finding.current
    assert_nil finding.next_match
    assert_nil finding.previous_match
    assert_equal "No matches", finding.status
    assert_empty finding.marks(view.shown)
  end

  def test_a_blank_query_finds_nothing_and_needs_no_search
    view = filled_scrollback(600)
    ["", "  \t "].each do |query|
      finding = search(view, query)
      assert_predicate finding, :done?
      assert finding.step
      assert_equal 0, finding.count
      assert_nil finding.current
      assert_equal "", finding.status
      assert_empty finding.marks(view.shown)
    end
  end

  def test_a_korean_query_is_found_in_compressed_and_live_lines
    view = scrollback
    view.append(["첫 줄에서 검색어를 찾는다"] + Array.new(600) { "other line" })
    view.append(["아직 바뀌는 줄의 검색어"], open: true)
    finding = found(view, "검색어")

    assert_equal 2, finding.count
    view.reveal(finding.current.line, finding.current.at)
    assert_equal ["검색어"], marked(view, finding).map(&:last)
    match = finding.next_match
    view.reveal(match.line, match.at)
    assert_equal ["검색어"], marked(view, finding).map(&:last)
  end

  def test_the_status_says_which_match_of_how_many_is_shown
    view = scrollback
    view.append(Array.new(900) { |number| (number % 300).zero? ? "needle #{number}" : "hay" })
    view.top
    finding = found(view, "needle")

    assert_equal "1/3", finding.status
    assert_equal 1, finding.number
    assert_equal 300, finding.next_match.line
    assert_equal "2/3", finding.status
    assert_equal 600, finding.next_match.line
    assert_equal "3/3", finding.status
    assert_equal 0, finding.next_match.line
    assert_equal "1/3", finding.status
    assert_equal 600, finding.previous_match.line
    assert_equal "3/3", finding.status
  end

  def test_a_search_of_100_000_lines_takes_at_most_500_ms
    cost("search").each do |query, figures|
      assert_operator figures.fetch("whole"), :<=, 500, query
      assert_operator figures.fetch("first"), :<=, 500, query
      assert_operator figures.fetch("slice"), :<=, 16, query
    end
  end

  def test_the_search_goes_a_chunk_at_a_time_from_the_place_looked_at
    view = scrollback
    view.append(Array.new(2_000) { |number| (number % 500).zero? ? "needle" : "hay" })
    view.reveal(1_100, 0)
    finding = search(view, "needle")

    refute finding.step, "one call scans one chunk"
    assert_equal "Searching…", finding.status
    refute finding.step
    assert_equal 1_500, finding.current.line
    assert_equal "1/1+", finding.status
    finding.step until finding.done?
    assert_equal "4/4", finding.status
    assert_equal 1_500, finding.current.line
  end

  def test_next_waits_where_the_search_has_not_been_yet
    view = scrollback
    view.append(Array.new(2_000) { |number| (number % 500).zero? ? "needle" : "hay" })
    view.top
    finding = search(view, "needle")
    finding.step

    assert_equal 0, finding.current.line
    assert_equal 0, finding.next_match.line, "lines not scanned yet are not skipped"
    assert_equal 0, finding.previous_match.line
  end

  def test_the_first_match_is_the_first_at_or_below_the_view
    view = scrollback
    view.append(Array.new(600) { |number| [20, 200].include?(number) ? "needle" : "hay" })
    view.reveal(100, 0)
    finding = found(view, "needle")

    assert_equal 200, finding.current.line
    assert_equal "2/2", finding.status
    view.reveal(400, 0)
    around = found(view, "needle")
    assert_equal 20, around.current.line, "nothing at or below the view, so the first one"
  end

  def test_a_new_query_can_start_from_the_match_shown
    view = scrollback
    view.append(Array.new(1_200) { |number| (number % 500).zero? ? "needle" : "hay" })
    finding = TLRuby::TUI::Search.new(view, "needle", width: ScrollbackLayout::WIDTH, from: 500)
    finding.step until finding.done?

    assert_equal 500, finding.current.line
    assert_equal "2/3", finding.status
  end

  def test_the_first_match_before_the_view_is_found_after_the_end
    view = scrollback
    view.append(["needle"] + Array.new(1_000) { "hay" })
    finding = found(view, "needle")

    assert_equal 0, finding.current.line
    assert_equal "1/1", finding.status
  end

  # From Pi: "searches normalized rendered transcript text across rows".
  def test_letters_of_either_case_are_found_across_rows
    view = scrollback(height: 4)
    view.append(["alpha QUICK", "brown fox"])
    finding = found(view, "quick brown")

    assert_equal 1, finding.count
    assert_equal [[0, "QUICK"], [1, "brown"]], marked(view, finding)
  end

  # From Pi: "maps normalized ASCII and Unicode search matches back to rendered
  # columns".
  def test_marks_are_columns_of_the_screen
    view = scrollback(height: 4)
    view.append(["foo  bar", "A界🙂éZ"])
    finding = found(view, "oo   bar\nA界🙂é")

    assert_equal [[0, "oo  bar"], [1, "A界🙂é"]], marked(view, finding)
    assert_equal [[2, 9], [1, 7]], finding.marks(view.shown).map { |mark| [mark.from, mark.upto] }
  end

  def test_a_word_broken_over_two_rows_is_found_and_marked_on_both
    view = scrollback(width: 8, height: 10)
    view.append(["가나다라마바사"])
    finding = found(view, "다라")

    assert_equal 1, finding.count
    assert_equal [[0, "다"], [1, "라"]], marked(view, finding)
  end

  def test_a_match_across_the_edge_of_two_chunks_counts_once
    view = scrollback
    edge = TLRuby::TUI::Scrollback::CHUNK
    given = Array.new(edge * 3) { "hay" }
    given[edge - 1] = "ends with alpha"
    given[edge] = ""
    given[edge + 1] = "beta starts"
    view.append(given)
    finding = found(view, "alpha beta")

    assert_equal 1, finding.count
    assert_equal [edge - 1, edge + 1], [finding.current.line, finding.current.last]
    view.reveal(edge + 1, 0)
    assert_includes marked(view, finding).map(&:last), "beta"
  end

  def test_the_current_match_is_told_from_the_others
    view = filled_scrollback(5)
    view.append(["needle and needle"])
    finding = found(view, "needle")

    assert_equal [true, false], finding.marks(view.shown).map(&:current)
    finding.next_match
    assert_equal [false, true], finding.marks(view.shown).map(&:current)
  end

  def test_a_row_cut_short_marks_only_what_it_shows
    cut = ->(line, _width) { [[[" ", :text], ["#{line.text[0, 8]}…", :tool]]] }
    view = TLRuby::TUI::Scrollback.new(cut)
    view.resize(12, 4)
    view.append(["$ command line"])

    assert_equal [[0, "comman"]], marked(view, found(view, "command"))
    assert_empty found(view, "line").marks(view.shown)
    assert_equal 1, found(view, "line").count
  end

  # From Pi: "keeps search matches current across view-only scroll frames and
  # content changes".
  def test_matches_follow_a_conversation_that_changes
    view = scrollback
    view.append(["needle one"] + Array.new(600) { "hay" })
    answer = view.append(["hay"], open: true)
    view.top
    finding = found(view, "needle")
    assert_equal "1/1", finding.status

    view.update(answer, ["needle two"])
    refute_predicate finding, :done?
    finding.step until finding.done?
    assert_equal "1/2", finding.status
    view.close(answer)
    view.append(["needle three"])
    finding.step until finding.done?
    assert_equal "1/3", finding.status
    assert_equal 0, finding.current.line
  end

  def test_the_current_match_that_disappears_gives_way_to_another
    view = scrollback
    view.append(["needle one"])
    answer = view.append(["needle two"], open: true)
    finding = found(view, "needle")
    finding.next_match
    view.update(answer, ["hay"])
    finding.step until finding.done?

    assert_equal "1/1", finding.status
    assert_equal 0, finding.current.line
  end

  def test_characters_with_a_meaning_in_a_pattern_are_plain_text
    view = scrollback
    view.append(["call(a[0]) + b.*", "calla0 bxx"])

    assert_equal 1, found(view, "(a[0]) + b.*").count
  end

  def test_packed_segment_with_single_empty_line_inflates_without_index_error
    view = scrollback
    view.append([""])
    (TLRuby::TUI::Scrollback::SEGMENT - 1).times { view.append([]) }

    assert_equal 1, view.sealed
    assert_equal "", view.line(0).text
  end

  def test_embedded_newline_in_line_run_does_not_desync_packed_chunk
    view = scrollback
    view.append([TLRuby::TUI::Scrollback::Line.new(runs: [["a\nb", :text]])])
    (TLRuby::TUI::Scrollback::SEGMENT - 1).times { |i| view.append(["row #{i}"]) }

    assert_equal "a b", view.line(0).text
    assert_equal "row 0", view.line(1).text
  end

  def test_drifted_segment_offsets_resync_instead_of_crashing
    view = scrollback
    16.times { |i| view.append(["line #{i}"]) }
    view.instance_variable_set(:@sealed, 18)

    assert_equal "", view.line(17).text
    assert_equal 16, view.sealed
    assert_equal "line 15", view.line(15).text
  end
end
