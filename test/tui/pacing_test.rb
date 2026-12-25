# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/pacing"

# How much of an answer that has arrived is shown at a given time.
class PacingTest < Minitest::Test
  FRAME = 1.0 / 60
  FAMILY = "👨‍👩‍👧‍👦"

  def pacing(even: true) = TLRuby::TUI::Pacing.new(even: even)

  def lines(count) = (1..count).map { |number| "line #{number}\n" }.join

  # What is shown at each millisecond from +first+ to +last+.
  def every_millisecond(pacing, first, last)
    ((first * 1000).round..(last * 1000).round).map { |millisecond| pacing.shown(millisecond / 1000.0) }
  end

  # Pushes +lumps+, each the text that is new, +apart+ seconds from each other.
  def stream(pacing, lumps, apart:)
    text = +""
    lumps.each_with_index { |lump, number| pacing.push(text << lump, at: number * apart) }
    text
  end

  # ledger: REQ-FX-5 "한 줄"
  def test_one_line_appears_evenly_and_is_whole_within_120_ms
    paced = pacing
    line = "abcdefghij" * 6
    paced.push(line, at: 1.0)

    steps = (0..7).map { |frame| paced.shown(1.0 + (frame * FRAME)).bytesize }
    grown = steps.each_cons(2).map { |before, after| after - before }

    assert_equal 0, steps.first
    assert(grown.all? { |step| step.between?(8, 9) }, "uneven: #{steps.inspect}")
    assert_equal line, paced.shown(1.12)
  end

  # ledger: REQ-FX-5 "1만 줄이 한 번에 도착"
  def test_ten_thousand_lines_at_once_are_shown_at_once_in_order
    paced = pacing
    text = lines(10_000)
    paced.push(text, at: 0.0)

    assert_equal text, paced.shown(0.0)
    assert_in_delta 0.0, paced.settles
  end

  def test_eight_waiting_lines_are_paced_and_nine_are_not
    eight = pacing
    eight.push(lines(8), at: 0.0)
    nine = pacing
    nine.push(lines(9), at: 0.0)

    assert_operator eight.shown(0.06).bytesize, :<, lines(8).bytesize
    assert_equal lines(9), nine.shown(0.0)
  end

  def test_catches_up_without_losing_lines
    paced = pacing
    text = +""
    50.times { |number| paced.push(text << "#{number}\n", at: 0.0) }

    assert_equal text, paced.shown(0.05)
  end

  # ledger: REQ-FX-5 "따라잡는 중에 답변이 끝남"
  def test_an_answer_that_ends_while_catching_up_shows_everything_at_once
    paced = pacing
    paced.push("The first part of the answer, ", at: 0.0)
    final = "The first part of the answer, and the rest of it."
    paced.push(final, at: 0.02)

    assert_operator paced.shown(0.03).bytesize, :<, final.bytesize
    assert_equal final, paced.finish
    assert_equal final, paced.shown(0.03)
    assert_in_delta 0.0, paced.settles
  end

  def test_the_final_message_replaces_what_was_streamed
    paced = pacing
    paced.push("Streamed text that is still on its way", at: 0.0)

    assert_equal "Short.", paced.finish("Short.")
    assert_equal "Short.", paced.shown(5.0)
  end

  def test_text_replaced_by_something_shorter_is_never_read_past_its_end
    paced = pacing
    paced.push("a long text that will be replaced", at: 0.0)
    paced.shown(0.1)
    paced.push("새 글", at: 0.1)

    every_millisecond(paced, 0.1, 0.25).each { |shown| assert_predicate shown, :valid_encoding? }
    assert_equal "새 글", paced.shown(0.25)
  end

  # ledger: REQ-FX-5 "중간에 취소"
  def test_cancelling_shows_all_that_had_arrived_and_nothing_else
    paced = pacing
    text = stream(paced, ["Cancelled in the ", "middle of a ", "sentence"], apart: 0.01)

    assert_operator paced.shown(0.025).bytesize, :<, text.bytesize
    assert_equal "Cancelled in the middle of a sentence", paced.finish
  end

  # ledger: REQ-FX-5 "답변이 끝난 뒤 300ms 안에 모두 표시"
  def test_everything_is_shown_within_300_ms_of_the_last_arrival
    [["x"], ["word "] * 200, [lines(3)] * 20, ["ㄱ" * 4000]].each do |lumps|
      paced = pacing
      text = stream(paced, lumps, apart: 0.005)
      ended = (lumps.size - 1) * 0.005

      assert_operator paced.settles, :<=, ended + 0.3
      assert_equal text, paced.shown(ended + 0.3)
      assert_equal text, paced.finish
    end
  end

  def test_no_text_waits_longer_than_120_ms
    [0.001, 0.01, 0.033, 0.119, 0.2, 0.7].each do |apart|
      paced = pacing
      text = +""
      sizes = []
      40.times do |number|
        now = number * apart
        paced.push(text << ("word#{number} " * ((number % 7) + 1)), at: now)
        sizes << text.bytesize
        older = (0..number).select { |earlier| (earlier * apart) + 0.12 <= now }.max

        assert_operator paced.shown(now).bytesize, :>=, sizes[older], "apart #{apart}" if older
      end
      assert_equal text, paced.shown((39 * apart) + 0.12)
    end
  end

  def test_lumps_that_follow_closely_appear_at_an_even_speed
    paced = pacing
    text = +""
    frames = []
    now = 0.0
    12.times do |number|
      paced.push(text << ("abcd " * 8), at: number * 0.1)
      while now < (number + 1) * 0.1
        frames << paced.shown(now).bytesize
        now += FRAME
      end
    end
    grown = frames.drop(12).each_cons(2).map { |before, after| after - before }

    assert_operator grown.max, :<=, 2 * 40 * FRAME / 0.1
    assert_operator grown.min, :>, 0
  end

  def test_the_same_time_gives_the_same_text_however_many_frames_were_drawn
    one = pacing
    other = pacing
    text = +""
    20.times do |number|
      text << "more words #{number} "
      one.push(text, at: number * 0.03)
      every_millisecond(one, number * 0.03, (number * 0.03) + 0.029)
      other.push(text, at: number * 0.03)

      assert_equal one.shown((number * 0.03) + 0.029), other.shown((number * 0.03) + 0.029)
    end
    assert_equal one.shown(0.63), other.shown(0.63)
  end

  def test_what_is_shown_only_grows_and_is_always_the_start_of_what_arrived
    random = Random.new(18)
    pieces = ["word ", "\n", "`", "## ", "- ", "1. ", "한글", FAMILY, "```ruby\n", " ", "x = 1\n\n\n\n\n\n\n\n\n\n"]
    30.times do
      paced = pacing
      text = +""
      before = ""
      at = 0.0
      25.times do
        at += random.rand(1..150) / 1000.0
        assert paced.shown(at).start_with?(before), "shrunk before a push"
        before = paced.shown(at)
        paced.push(text << pieces.sample(random: random), at: at)
        [0.0, 0.01, 0.05].each do |later|
          shown = paced.shown(at + later)

          assert shown.start_with?(before), "#{before.inspect} then #{shown.inspect}"
          assert text.start_with?(shown)
          before = shown
        end
        at += 0.05
      end
    end
  end

  def test_no_character_is_ever_cut
    text = "한글과 English, #{FAMILY} 🇰🇷🇺🇸 e\u0301 ㅋㅋ👍🏽끝"
    boundaries = text.each_grapheme_cluster.each_with_object([""]) { |cluster, found| found << (found.last + cluster) }
    paced = pacing
    paced.push(text, at: 0.0)

    every_millisecond(paced, 0.0, 0.13).each { |shown| assert_includes boundaries, shown }
    assert_equal text, paced.shown(0.12)
  end

  def test_bytes_that_end_inside_a_character_are_held_back
    paced = pacing(even: false)
    paced.push("가나".byteslice(0, 4).to_s.b, at: 0.0)

    assert_equal "가".b, paced.shown(0.0)

    paced.push("가나".b, at: 0.01)

    assert_equal "가나".b, paced.shown(0.01)
  end

  def test_a_mark_that_has_only_half_arrived_is_not_shown
    ["## ", "- ", "1. ", "``", "> a `"].zip(%w[Title item first ` code`]).each do |mark, rest|
      paced = pacing
      paced.push("Intro.\n#{mark}", at: 0.0)
      seen = every_millisecond(paced, 0.0, 0.05)
      paced.push("Intro.\n#{mark}#{rest}", at: 0.05)
      seen += every_millisecond(paced, 0.05, 0.11)
      bare = "Intro.\n#{mark}".delete_prefix("Intro.\n> a ")

      seen.each { |shown| refute shown.end_with?(bare), "#{shown.inspect} ends in half a mark" }
    end
  end

  def test_inline_code_appears_whole_or_not_at_all
    paced = pacing
    text = "#{"A long paragraph. " * 30}Run `bundle exec rake` now."
    paced.push(text, at: 0.0)

    every_millisecond(paced, 0.0, 0.119).each do |shown|
      assert_predicate shown.count("`"), :even?, "half a code span in #{shown[-30..].inspect}"
    end
    assert_equal text, paced.shown(0.12)
  end

  def test_the_lines_of_a_code_block_are_not_held_back_by_its_fence
    paced = pacing
    text = "```ruby\nputs 1\n```\ndone"
    paced.push(text, at: 0.0)
    seen = every_millisecond(paced, 0.0, 0.12)

    assert(seen.any? { |shown| shown.start_with?("```ruby\nput") && shown.bytesize < text.bytesize })
    assert_equal text, seen.last
  end

  def test_a_mark_that_stays_alone_is_shown_after_120_ms
    paced = pacing
    paced.push("Intro.\n## ", at: 0.0)

    assert_equal "Intro.\n", paced.shown(0.119)
    assert_equal "Intro.\n## ", paced.shown(0.12)
    assert_in_delta 0.12, paced.settles
  end

  def test_without_even_pacing_everything_is_shown_as_it_arrives
    paced = pacing(even: false)
    paced.push("## ", at: 0.0)

    assert_equal "## ", paced.shown(0.0)
    assert_in_delta 0.0, paced.settles
  end

  def test_a_push_without_new_text_does_not_put_off_the_end
    paced = pacing

    assert paced.push("the same text", at: 0.0)
    11.times { |number| refute paced.push("the same text", at: number * 0.01) }

    assert_in_delta 0.12, paced.settles
    assert_equal "the same text", paced.shown(0.12)
  end

  def test_nothing_waits_before_anything_has_arrived
    assert_equal "", pacing.shown(3.0)
    assert_in_delta 0.0, pacing.settles
    assert_equal "", pacing.finish
  end
end
