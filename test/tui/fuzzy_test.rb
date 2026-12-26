# frozen_string_literal: true

# The cases marked "Pi" are adapted from Pi (packages/tui/test/fuzzy.test.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "json"
require "rbconfig"
require "tlruby"
require "support/session_files"
require "support/timing"
require "support/tui_session"
require "tlruby/fuzzy"
require "tlruby/tui/pickers"

class FuzzyTest < Minitest::Test
  include Timing

  Fuzzy = TLRuby::Fuzzy

  # Pi's matcher written out plainly, restarting at every place the leading run
  # occurs, to check that the shorter way gives the same scores.
  module Plain
    def self.score(text, places)
      total = 0.0
      last = -1
      run = 0
      places.each do |place|
        if last == place - 1
          run += 1
          total -= run * 5
        else
          run = 0
          total += (place - last - 1) * 2 if last >= 0
        end
        total -= 10 if place.zero? || text[place - 1].match?(%r{[[:space:]\-_./:]})
        total += place * 0.1
        last = place
      end
      total
    end

    def self.align(query, text, from)
      query.each_char.map do |char|
        found = text.index(char, from) or return nil
        from = found + 1
        found
      end
    end

    def self.word(query, text)
      return 0.0 if query.empty?
      return if query.length > text.length

      places = align(query, text, 0) or return
      best = score(text, places)
      anchor = query[/\A(?:[a-z]{2,}|[0-9]{2,})/] || query
      start = text.index(anchor, places.first + 1)
      while start
        later = align(query, text, start) or break
        best = [best, score(text, later)].min
        start = text.index(anchor, start + 1)
      end
      query == text ? best - 100 : best
    end

    def self.token(query, text)
      primary = word(query, text)
      parts = query.match(/\A([a-z]+)([0-9]+)\z/) || query.match(/\A([0-9]+)([a-z]+)\z/)
      return primary unless parts

      swapped = word(parts[2] + parts[1], text) or return primary
      primary && primary <= swapped + 5 ? primary : swapped + 5
    end
  end

  def score(query, text)
    found = Fuzzy.match(query, text)
    refute_nil found, "#{query.inspect} should match #{text.inspect}"
    found.score
  end

  def search(items, &) = Fuzzy::Search.new(items, &)

  def filtered(items, query) = search(items, &:itself).filter(query).map(&:item)

  # What looking at every item afresh gives, by Pi's rules written out plainly:
  # the score and the place of each item that matches, the best first.
  def afresh(items, query)
    words = query.split(%r{[[:space:]/]+}).reject(&:empty?).map(&:downcase)
    found = items.each_with_index.filter_map do |item, place|
      scores = words.map { |word| Plain.token(word, item.downcase) }
      [scores.inject(0.0, :+), place] unless scores.include?(nil)
    end
    found.sort
  end

  def assert_as_afresh(searching, items, query)
    found = searching.filter(query)
    expected = afresh(items, query)

    assert_equal expected.map(&:last), found.map(&:item), query.inspect
    expected.zip(found) { |(score, _), one| assert_in_delta score, one.score, 0.0001, query.inspect }
    found.first(3).each do |one|
      assert_equal Fuzzy.match(query, items[one.item]).positions, one.positions, query.inspect
    end
  end

  def over(items) = search((0...items.size).to_a) { |place| items[place] }

  # Pi
  def test_an_empty_query_matches_anything_with_score_zero
    found = Fuzzy.match("", "anything")

    assert_equal 0, found.score
    assert_empty found.positions
  end

  def test_a_blank_query_keeps_every_item_in_its_order
    items = %w[banana apple cherry]

    ["", "   "].each do |query|
      assert_equal items, filtered(items, query)
      assert_equal [[]] * 3, search(items, &:itself).filter(query).map(&:positions)
    end
  end

  # Pi
  def test_a_query_longer_than_the_text_does_not_match
    assert_nil Fuzzy.match("longquery", "short")
  end

  # Pi: an exact match scores below zero. The number follows Pi's rules: -10 for
  # the start, -5, -10 and -15 for the run, 0.1 a place and -100 for being equal.
  def test_an_exact_match_scores_far_below_zero
    assert_in_delta(-139.7, score("abc", "abc"), 0.0001)
  end

  def test_scattered_characters_match_in_order_and_report_their_places
    found = Fuzzy.match("abc", "aXbXc")

    assert_equal [0, 2, 4], found.positions
    assert_nil Fuzzy.match("abc", "cba")
    # -5 and -10 for the start, a gap of 6 and -10 at the word boundary, +0.4.
    assert_in_delta(-18.6, score("fb", "foo-bar"), 0.0001)
    assert_equal [0, 4], Fuzzy.match("fb", "foo-bar").positions
  end

  # Pi
  def test_case_is_ignored_both_ways
    assert Fuzzy.match("ABC", "abc")
    assert Fuzzy.match("abc", "ABC")
  end

  # Pi
  def test_consecutive_characters_score_better_than_scattered_ones
    assert_operator score("foo", "foobar"), :<, score("foo", "f_o_o_bar")
  end

  # Pi
  def test_matches_at_word_boundaries_score_better
    assert_operator score("fb", "foo-bar"), :<, score("fb", "afbx")
  end

  # Pi
  def test_a_contiguous_match_later_in_the_text_counts
    opus = "openrouter openrouter/anthropic/claude-opus-4.1"

    assert_operator score("opus", opus), :<, score("opus", "openrouter openrouter/anthropic/claude-sonnet-4.5")
    assert_operator score("opus", opus), :<, score("opus", "openrouter openrouter/openai/gpt-oss-120b")
    assert_in_delta score("opus", "xxopus opus"), score("opus", "xxxxxx opus"), 0.0001
  end

  # Pi
  def test_letters_and_digits_may_be_typed_the_other_way_round
    opus = "anthropic anthropic/claude-opus-5-5 anthropic claude-opus-5-5 Claude Opus 5.5"
    sonnet = "anthropic anthropic/claude-sonnet-5-5 anthropic claude-sonnet-5-5 Claude Sonnet 5.5"

    assert Fuzzy.match("codex52", "gpt-5.2-codex")
    ["opus55", "opus5", "55opus"].each { |query| assert_operator score(query, opus), :<, score(query, sonnet) }
    assert_in_delta score("opus55", opus) + 5, score("55opus", opus), 0.0001
  end

  # Pi
  def test_filtering_drops_what_does_not_match_and_ranks_the_rest
    assert_equal ["banana"], filtered(%w[apple banana cherry], "an")
    assert_equal "app", filtered(%w[a_p_p app application], "app").first
    assert_equal %w[cl clone], filtered(%w[clone cl], "cl")
  end

  # Pi
  def test_the_text_of_an_item_comes_from_the_block
    items = [{ name: "foo" }, { name: "bar" }, { name: "foobar" }]

    found = search(items) { |item| item[:name] }.filter("foo")

    assert_equal [items[0], items[2]], found.map(&:item)
    assert_equal [[0, 1, 2], [0, 1, 2]], found.map(&:positions)
  end

  # Pi
  def test_a_whole_word_beats_scattered_letters_in_a_long_list
    items = ["radius radius/gpt-5.4 radius gpt-5.4 GPT 5.4", "radius radius/agentic radius agentic Agentic",
             "radius radius/gpt-6-sol radius gpt-6-sol GPT 6 Sol",
             "radius radius/gpt-6-astra radius gpt-6-astra GPT 6 Astra"]

    assert_equal items[3], filtered(items, "astra").first
  end

  # Pi
  def test_a_slash_separates_words
    found = search([%w[gpt-5.5 openai-codex]]) { |id, provider| "#{id} #{provider}" }.filter("openai-codex/gpt-5.5")

    assert_equal 1, found.size
  end

  # Pi
  def test_equal_scores_keep_the_order_of_the_items
    assert_equal %w[qwen3.8-27b-draft qwen3.8-27b], filtered(%w[qwen3.8-27b-draft qwen3.8-27b llama-3b], "qwen")
    assert_equal (0...50).to_a, search((0...50).to_a) { "the same text" }.filter("same").map(&:item)
  end

  def test_every_word_of_a_query_must_match_in_any_order
    items = ["git push origin main", "git pull --rebase", "bundle exec rake test"]

    found = search(items, &:itself).filter("main  git")

    assert_equal ["git push origin main"], found.map(&:item)
    assert_equal [0, 1, 2, 16, 17, 18, 19], found.first.positions
    assert_equal found.first.positions, Fuzzy.match("main git", items[0]).positions
    assert_nil Fuzzy.match("main nothing", items[0])
  end

  def test_korean_queries_match_and_report_character_places
    items = ["커밋 메시지를 고쳐 줘", "테스트를 먼저 돌려 줘", "메모리 누수를 찾아 줘"]

    assert_equal ["커밋 메시지를 고쳐 줘"], filtered(items, "메시지")
    assert_equal [3, 4, 5], Fuzzy.match("메시지", items[0]).positions
    assert_equal ["테스트를 먼저 돌려 줘"], filtered(items, "테 돌")
    assert_equal [0, 8], Fuzzy.match("테돌", items[1]).positions
  end

  def test_nothing_matching_gives_an_empty_list
    assert_empty filtered(%w[apple banana], "zzz")
    assert_empty filtered([], "a")
  end

  def test_places_count_characters_of_the_text_even_when_lowercasing_would_add_one
    assert_equal [1, 2], Fuzzy.match("ab", "İAB").positions
  end

  def test_an_item_that_is_not_valid_utf8_is_searched_and_does_not_stop_the_list
    items = ["ab\xFFcd", "abcd"]

    assert_equal ["abcd", items[0]], filtered(items, "abcd")
  end

  def test_scores_and_order_are_the_same_as_pi_computes_them
    random = Random.new(38)
    letters = ["a", "a", "a", "b", "c", "1", "2", " ", "-", "_", ".", "/", ":", "가", "나"]
    word = ->(range) { Array.new(random.rand(range)) { letters.sample(random: random) }.join }
    20_000.times do
      query = word.call(1..5).delete(" /")
      text = word.call(0..30)
      next if query.empty?

      expected = Plain.token(query, text)
      found = Fuzzy.match(query, text)
      message = "#{query.inspect} in #{text.inspect}"
      expected ? assert_in_delta(expected, found&.score, 0.0001, message) : assert_nil(found, message)
    end
  end

  def test_a_query_typed_deleted_and_edited_finds_what_looking_afresh_finds
    random = Random.new(38)
    typed = ["a", "a", "b", "c", "o", "A", "1", "2", "5", "-", ".", "가", "나", "é", "\u0001"]
    between = [" ", " ", "/", "_", ":", "\u3000", "\u00A0", "😀"]
    40.times do
      items = Array.new(30) { Array.new(random.rand(0..25)) { (typed + between).sample(random: random) }.join }
      searching = over(items)
      query = +""
      60.times do
        case random.rand(10)
        when 0..4 then query << typed.sample(random: random)
        when 5 then query << [" ", "/"].sample(random: random)
        when 6, 7 then query.chop!
        when 8 then query.insert(random.rand(query.length + 1), typed.sample(random: random))
        else
          words = query.split
          words.delete_at(random.rand(words.size)) unless words.empty?
          query = words.join(" ")
        end
        query = +"" if query.length > 14
        assert_as_afresh(searching, items, query)
      end
    end
  end

  def test_a_word_that_gains_its_other_reading_while_typed_keeps_what_it_finds
    items = ["gpt-5.2-codex", "codex 52", "52 codex", "5 codex 2", "codex", "서버 5codex", "2codex5"]
    searching = over(items)

    ["codex52", "52codex", "codex 52 서버", "5codex codex5"].each do |query|
      lengths = (0..query.length).to_a
      (lengths + lengths.reverse).each { |length| assert_as_afresh(searching, items, query[0, length]) }
    end
  end

  def test_each_text_is_read_once_however_long_the_search
    read = [] #: Array[String]
    searching = search(%w[alpha beta]) do |item|
      read << item
      item
    end

    ["a", "al", "al p", "al", "b", ""].each { |query| searching.filter(query) }

    assert_equal %w[alpha beta], read
  end

  # The first "a" matches -1.8. Starting again at 3, a word start, gives -10 and
  # -5 for the run, a gap of 6 and 1.5 for the places: -7.5. Starting at 5 has
  # the smaller gap but no word start: -1.1.
  def test_a_restart_at_a_word_start_counts_although_a_later_one_is_nearer
    found = Fuzzy.match("ab1", "ax ababx1")

    assert_in_delta(-7.5, found.score, 0.0001)
    assert_equal [3, 4, 8], found.positions
  end

  def test_the_plain_copy_keeps_every_place_and_every_word_start
    characters = (0x80..0x10FFFF).reject { |code| code.between?(0xD800, 0xDFFF) }.map { |code| code.chr(Encoding::UTF_8) }
    spaces = characters.grep(/[[:space:]]/)

    assert_operator spaces.size, :>=, 15
    spaces.each { |space| assert_equal "a b", Fuzzy.plain("a#{space}b"), format("U+%04X", space.ord) }
    others = (characters - spaces).join
    assert_equal Fuzzy::MASK * others.length, Fuzzy.plain(others)
  end

  # One key is one search of the whole list with what has been typed so far.
  def test_a_thousand_long_items_filter_within_ten_milliseconds_of_cpu_a_key
    script = File.expand_path("../support/fuzzy_times.rb", __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), script)
    assert_predicate status, :success?, output

    rows = JSON.parse(output.lines.last)
    # The limit is for keys typed one at a time. A whole query given at once, and
    # a first word put right under later ones, are measured and not judged.
    keys = rows.select { |kind, _, _| ["cold", "typed", "deleted"].include?(kind) }
    ["cold", "typed", "deleted", "pasted", "corrected"].each do |kind|
      timing("fuzzy search, 1000 items of 200 characters, CPU, #{kind}", rows.filter_map { |row| row[2] if row[0] == kind })
    end
    hardest = keys.max_by { |row| row[2] }
    puts "hardest key: #{hardest[1].inspect}, #{hardest[0]}, #{hardest[2].round(1)} ms"

    assert_operator hardest[2], :<=, 10, hardest.inspect
  end
end

# Ctrl+R: the window of earlier input that the search narrows.
class FuzzyHistoryTest < Minitest::Test
  include TUISession
  include SessionFiles

  LIST = "Search history"

  # The list over +entries+, the latest first, after +query+ was typed.
  def window(entries, query = "")
    picker = TLRuby::TUI::Pickers.history(entries)
    picker.type(query) unless query.empty?
    picker.resize(80, 20)
    picker
  end

  # The rows of the items, without the heading and the search line.
  def listed(picker) = picker.rows.drop(2)

  def read(row) = row.map(&:first).join.rstrip

  def marked(row) = row.filter_map { |text, style| text if style == :match }.join

  def test_the_history_window_lists_matches_best_first_with_the_matched_letters_marked
    picker = window(["sort all the data", "git push", "git status"], "stat")

    assert_equal ["→ git status", "  sort all the data"], listed(picker).map { read(_1) }
    assert_equal "stat", marked(listed(picker).first)
    assert_equal "git status", picker.selected.value
  end

  def test_before_anything_is_typed_every_earlier_input_is_listed_the_latest_first
    picker = window(["the latest", "the one before", "the first"])

    assert_equal ["→ the latest", "  the one before", "  the first"], listed(picker).map { read(_1) }
  end

  def test_an_input_of_several_lines_is_one_row_with_its_breaks_marked_and_comes_back_whole
    picker = window(["첫 줄\n둘째 줄\n\n넷째"], "둘")

    assert_equal ["→ 첫 줄 ⏎ 둘째 줄 ⏎  ⏎ 넷째"], listed(picker).map { read(_1) }
    assert_equal "둘", marked(listed(picker).first)
    assert_equal "첫 줄\n둘째 줄\n\n넷째", picker.selected.value
  end

  def test_a_very_long_input_is_shown_by_its_start_and_searched_in_full
    long = "#{"a" * 5_000} needle"
    picker = window([long], "needle")

    assert_operator read(listed(picker).first).length, :<=, 80
    assert_equal long, picker.selected.value
  end

  # The real program, going on with a session in which +texts+ were sent.
  def with_earlier(*texts)
    Dir.mktmpdir("tlruby-history") do |made|
      project = File.realpath(made)
      records = texts.each_with_index.flat_map do |text, at|
        [said("u#{at}", at.zero? ? nil : "a#{at - 1}", "user", text), said("a#{at}", "u#{at}", "assistant", "ok")]
      end
      path = write_session(File.join(project, "talk.jsonl"), header(project, id: "talk"), *records)
      with_screen(args: ["--session", path], project: project) do |screen, server|
        ready(screen)
        yield screen, server
      end
    end
  end

  def open_list(screen)
    screen.type("\x12")
    screen.wait_for(LIST, "ctrl+r did not open the list")
  end

  def test_an_input_with_a_paste_is_listed_by_the_name_of_the_paste_and_comes_back_with_it
    with_screen do |screen, server|
      ready(screen)
      screen.type("see \e[200~#{(1..11).map { "line #{_1}" }.join("\n")}\e[201~")
      input_shows(screen, "see [paste #1 +11 lines]")
      screen.key(:enter)
      answered(screen, "ok")
      open_list(screen)
      screen.wait_for("→ see [paste #1 +11 lines]", "the list did not name the paste")
      screen.key(:enter)
      screen.wait_until("the input did not come back with its paste") do
        screen.input_lines == ["see [paste #1 +11 lines]"] && !screen.text.include?(LIST)
      end

      assert_equal 1, server.requests.size
    end
  end

  # ledger: REQ-FUZZY-1 "Esc로 닫으면 쓰던 글이 돌아옴"
  def test_escape_closes_the_history_window_and_brings_the_draft_back
    with_earlier("deploy the database", "git status") do |screen, server|
      screen.type("half written")
      input_shows(screen, "half written")
      open_list(screen)
      screen.type("dtb")
      screen.wait_for("> dtb")
      screen.key(:esc)
      screen.wait_until("esc did not bring the draft back") do
        screen.input_lines == ["half written"] && !screen.text.include?(LIST)
      end

      assert_empty server.requests
    end
  end

  def test_ctrl_r_again_moves_on_and_enter_puts_the_choice_in_the_box_without_sending_it
    with_earlier("first\nsecond line", "git status") do |screen, server|
      open_list(screen)
      screen.wait_for("→ git status", "the latest input was not chosen first")
      screen.type("\x12")
      screen.wait_for("→ first ⏎ second line", "ctrl+r did not move to the next input")
      screen.key(:enter)
      screen.wait_until("enter did not put the input in the box") do
        screen.input_lines == ["first", "second line"] && !screen.text.include?(LIST)
      end

      assert_empty server.requests
    end
  end
end
