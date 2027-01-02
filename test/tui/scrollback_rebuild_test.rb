# frozen_string_literal: true

require "test_helper"
require "tlruby/tui/scrollback"
require "tlruby/tui/selection"
require "support/scrollback_layout"

# Replacing blocks of a long conversation builds what is looked at first and the
# rest a little at a time. Nothing seen may differ from a rebuild done at once,
# and nor may the lines once all are built.
class ScrollbackRebuildTest < Minitest::Test
  SEGMENT = 32

  # What the blocks of a view hold: a block that folds has two renditions.
  class Model
    Item = Struct.new(:short, :long, :open)

    attr_reader :blocks, :expanded

    def initialize(random)
      @random = random
      @blocks = []
      @expanded = false
    end

    def add(open: false)
      id = @blocks.size
      short = Array.new(@random.rand(0..4)) { |line| "b#{id} l#{line} #{"word " * @random.rand(0..30)}" }
      fold = @random.rand < 0.5
      long = Array.new(@random.rand(1..40)) { |line| "b#{id} long #{line} #{"more " * @random.rand(0..12)}" } if fold
      @blocks << Item.new(short, long, open)
      id
    end

    def lines(id)
      block = @blocks.fetch(id)
      (@expanded && block.long) || block.short
    end

    def folding = @blocks.each_index.select { |id| @blocks[id].long }.to_h { [_1, true] }

    def toggle = @expanded = !@expanded

    def first_open = @blocks.index(&:open)
  end

  def view(width = 40, height = 12)
    view = TLRuby::TUI::Scrollback.new(ScrollbackLayout)
    view.resize(width, height)
    view
  end

  def filled(model, *views, count:)
    count.times do
      id = model.add
      views.each { _1.append(model.lines(id)) }
    end
  end

  # Each waited inside the one after it, and a long conversation filled the stack.
  def test_any_number_of_replacings_may_wait
    view = view()
    (SEGMENT * 4).times { |id| view.append(["block #{id}"]) }
    20_000.times { |number| view.replace({ number % 31 => true }) { |id| ["block #{id} by #{number}"] } }
    view.catch_up

    assert_equal "block 4 by 19999", view.texts(4, 1).first
    assert_equal "block 31", view.texts(31, 1).first
  end

  def toggle(model, view)
    model.toggle
    view.replace(model.folding) { |id| model.lines(id) }
  end

  # What is on the screen, without the global numbers of the lines, which differ
  # while blocks above are still to be built.
  def seen(view)
    places = view.places(view.shown).map do |place|
      [place.block, place.offset, place.shown.row, place.shown.at, ScrollbackLayout.text(place.shown.runs)]
    end
    [places, view.following?, view.unseen?]
  end

  def assert_built(model, view)
    fresh = view(40)
    model.blocks.each_index { |id| fresh.append(model.lines(id), open: model.blocks[id].open) }

    assert_predicate view, :settled?
    assert_equal fresh.size, view.size
    assert_equal (0...fresh.size).map { fresh.line(_1) }, (0...view.size).map { view.line(_1) }
    assert_equal fresh.texts(0, fresh.size), view.texts(0, view.size)
    assert_equal(model.blocks.each_index.map { fresh.lines_of(_1) }, model.blocks.each_index.map { view.lines_of(_1) })
  end

  # One act of the user or of the run, done to both views.
  def act(random, model, lazy, eager)
    both = [lazy, eager]
    case random.rand(14)
    when 0
      id = model.add(open: random.rand < 0.4)
      both.each { _1.append(model.lines(id), open: model.blocks[id].open) }
    when 1
      id = model.first_open or return
      model.blocks[id].open = false
      both.each { _1.close(id, model.lines(id)) }
    when 2
      id = model.first_open or return
      model.blocks[id].short = ["b#{id} again #{random.rand(1000)}"] * random.rand(1..3)
      both.each { _1.update(id, model.lines(id)) }
    when 3, 4
      toggle(model, lazy)
      eager.replace(model.folding) { |id| model.lines(id) }
      eager.catch_up
    when 5
      width = random.rand(20..70)
      height = random.rand(3..20)
      both.each { _1.resize(width, height) }
    when 6, 7
      count = random.rand(1..60)
      both.each { _1.page_up(count) }
    when 8
      count = random.rand(1..60)
      both.each { _1.page_down(count) }
    when 9 then both.each(&:top)
    when 10 then both.each(&:bottom)
    else
      random.rand(1..6).times { lazy.catch_up(0.0) }
    end
  end

  # Forty orders of actions, each from its own seed. Under the runtime check this
  # takes many minutes, so it is eight tests, which processes share between them.
  def assert_matches_a_rebuild(seeds)
    seeds.each do |seed|
      random = Random.new(seed)
      model = Model.new(random)
      lazy = view
      eager = view
      filled(model, lazy, eager, count: random.rand(0..(SEGMENT * 6)))
      80.times do |step|
        act(random, model, lazy, eager)

        assert_equal seen(eager), seen(lazy), "seed #{seed}, step #{step}"
      end
      lazy.catch_up
      assert_built(model, lazy)
      assert_equal seen(eager), seen(lazy), "seed #{seed}, after all is built"
    end
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_00_to_04
    assert_matches_a_rebuild(0..4)
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_05_to_09
    assert_matches_a_rebuild(5..9)
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_10_to_14
    assert_matches_a_rebuild(10..14)
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_15_to_19
    assert_matches_a_rebuild(15..19)
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_20_to_24
    assert_matches_a_rebuild(20..24)
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_25_to_29
    assert_matches_a_rebuild(25..29)
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_30_to_34
    assert_matches_a_rebuild(30..34)
  end

  def test_the_screen_and_the_lines_match_a_rebuild_done_at_once_for_any_order_of_actions_seeds_35_to_39
    assert_matches_a_rebuild(35..39)
  end

  # The ids that were asked for, in the order asked.
  def counted_toggle(model, view)
    asked = []
    model.toggle
    view.replace(model.folding) do |id|
      asked << id
      model.lines(id)
    end
    asked
  end

  def long_conversation(count = SEGMENT * 20)
    model = Model.new(Random.new(3))
    view = view()
    filled(model, view, count: count)
    [model, view]
  end

  def test_only_what_the_screen_shows_is_built_at_once_and_the_rest_nearest_first
    model, view = long_conversation
    asked = counted_toggle(model, view)
    view.shown

    refute_predicate view, :settled?
    at_once = asked.dup
    assert_operator at_once.size, :<, SEGMENT * 3
    assert_operator at_once.min, :>=, SEGMENT * 17

    view.catch_up
    assert_built(model, view)
    assert_equal model.folding.keys.sort, asked.sort, "each folding block is made once"
    nearness = asked.drop(at_once.size).map { _1 / SEGMENT }.uniq
    assert_equal nearness.sort.reverse, nearness
  end

  def test_a_slice_of_no_time_builds_one_block_and_goes_on_from_there
    model, view = long_conversation
    asked = counted_toggle(model, view)
    view.shown
    before = asked.size

    view.catch_up(0.0)
    assert_operator asked.size - before, :<=, 1
    view.catch_up(0.0) until view.settled?

    assert_built(model, view)
    assert_equal model.folding.keys.sort, asked.sort
  end

  def test_the_place_read_stays_while_blocks_above_it_are_built
    model, view = long_conversation
    view.page_up(400)
    before = seen(view).first.map { _1.first(2) }
    toggle(model, view)
    shown = seen(view)

    until view.settled?
      view.catch_up(0.0)
      assert_equal shown, seen(view)
    end
    assert_equal before.first.first, shown.first.first.first, "the block at the top stays"
  end

  def test_a_second_toggle_before_all_is_built_gives_back_the_first_rendition
    model, view = long_conversation
    toggle(model, view)
    view.shown
    5.times { view.catch_up(0.0) }
    toggle(model, view)
    view.catch_up

    assert_built(model, view)
  end

  # As when a few blocks unfold while the rest of a conversation is opened.
  def test_replacing_a_few_blocks_while_others_wait_loses_none_of_them
    model, view = long_conversation(SEGMENT * 6)
    toggle(model, view)
    last = model.blocks.size - 1
    3.times do |step|
      view.shown
      view.replace({ last => true }) { |_| ["step #{step}"] }
      refute_predicate view, :settled?
      view.catch_up(0.0)
    end
    view.replace({ last => true }) { |id| model.lines(id) }
    view.catch_up

    assert_built(model, view)
  end

  def test_blocks_that_are_finished_while_others_wait_are_kept_as_they_came
    model, view = long_conversation(SEGMENT * 4 + 7)
    toggle(model, view)
    view.shown
    40.times do
      id = model.add(open: true)
      view.append(model.lines(id), open: true)
      view.close(id)
      model.blocks[id].open = false
      view.catch_up(0.0)
    end
    view.catch_up

    assert_built(model, view)
  end

  def test_a_new_greeting_and_a_new_conversation_leave_nothing_waiting
    model, view = long_conversation(SEGMENT * 3)
    toggle(model, view)
    view.replace_first(["banner"], ["hint"])

    assert_predicate view, :settled?
    assert_equal "banner", view.line(0).text
    assert_equal ["hint", *(1...model.blocks.size).flat_map { model.lines(_1) }], view.texts(1, view.size)

    toggle(model, view)
    view.clear
    assert_predicate view, :settled?
    assert_equal 0, view.size
    view.append(["new talk"])
    assert_equal ["new talk"], view.texts(0, 9)
  end

  def test_the_first_and_last_lines_are_built_when_jumped_to
    model, view = long_conversation
    toggle(model, view)
    view.top

    first = (0...model.blocks.size).flat_map { model.lines(_1) }.first
    assert_equal first, view.line(view.shown.first.line).text
    view.bottom
    last = (0...model.blocks.size).flat_map { model.lines(_1) }.last
    assert_equal last, view.line(view.shown.last.line).text
  end

  def test_the_blocks_asked_for_by_name_are_built
    model, view = long_conversation
    toggle(model, view)
    view.renew(SEGMENT * 2, SEGMENT * 4)

    (SEGMENT * 2..SEGMENT * 4).each do |id|
      texts = view.lines_of(id).times.map { view.line(view.line_of(id, _1)).text }
      assert_equal model.lines(id), texts
    end
  end

  def test_reading_every_block_of_many_segments_keeps_few_chunks_inflated
    model, view = long_conversation
    toggle(model, view)
    view.catch_up
    0.step(view.size - 1, 97) { view.line(_1) }

    assert_operator view.opened, :<=, TLRuby::TUI::Scrollback::Store::OPENED
  end

  def test_a_selection_that_reaches_into_blocks_still_waiting_copies_them_as_they_now_are
    model, view = long_conversation
    toggle(model, view)
    selection = TLRuby::TUI::Selection.new(view, width: ScrollbackLayout::WIDTH)
    rows = view.places(view.shown)
    selection.press(39, 11, 0.0, rows, 12)
    view.top
    selection.scrolled(view.places(view.shown))
    refute_predicate view, :settled?
    selection.drag(0, 0, 1.0)
    text = selection.release

    all = (0...model.blocks.size).flat_map { model.lines(_1) }.map(&:rstrip)
    copied = text.lines.map(&:rstrip)
    assert_equal all.first(20), copied.first(20)
    assert_equal all.size, copied.size
  end
end
