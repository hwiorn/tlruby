# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"
require "tlruby/tui/editor"
require "tlruby/tui/unwrap"
require "support/timing"
require "support/held_screen"
require "support/unwrap_dev"
require "support/unwrap_heldback"

class UnwrapTest < Minitest::Test
  include Timing
  include HeldScreen

  Unwrap = TLRuby::TUI::Unwrap
  S = WrapSamples

  def joined(text, **options) = Unwrap.join(text, **options)&.text

  # ledger: REQ-SH-2 "폭에 맞춰 잘린 영어 문장"
  def test_joins_an_english_sentence_cut_at_the_width
    text = "Every pull request is built on a clean machine, and the build fails when a test\n" \
           "leaves a file behind in the working folder, so that nothing depends on what ran\n" \
           "before it."
    found = Unwrap.join(text)

    assert_equal "Every pull request is built on a clean machine, and the build fails when a test " \
                 "leaves a file behind in the working folder, so that nothing depends on what ran " \
                 "before it.", found.text
    assert_equal 2, found.breaks
  end

  # ledger: REQ-SH-2 "낱말 중간에서 잘린 한글"
  def test_joins_a_korean_word_cut_in_the_middle_without_a_space
    original = "데이터베이스연결설정파일을다시읽도록수정했으며이제는서버를다시시작하지않아도바뀐값이" \
               "곧바로적용되는것을확인했습니다"
    original = original.sub("수정했으며", "수정했으며 ")
    pasted = S.terminal(original, 40).join("\n")

    assert_operator pasted.count("\n"), :>=, 2
    assert_equal original, joined(pasted)
  end

  def test_joins_korean_words_that_a_terminal_cut_at_the_column
    original = "서버를 다시 시작하면 마지막 저장 지점부터 기록을 다시 읽어들이기 때문에 장애 직후에는 시작하는 데 " \
               "평소보다 오래걸릴 수 있고 그동안 들어온 요청들은 잠시 대기하게 됩니다."

    # Every break of these widths falls inside a word.
    [45, 52].each { |width| assert_equal original, joined(S.terminal(original, width).join("\n")), width }
  end

  # At this width each row ended at a space, which a terminal does not copy,
  # so the rows look full: the particle that ends one still keeps the words
  # apart.
  def test_keeps_words_apart_when_each_cut_row_lost_its_space
    original = "서버를 다시 시작하면 마지막 저장 지점부터 기록을 다시 읽어들이기 때문에 장애 직후에는 시작하는 데 " \
               "평소보다 오래걸릴 수 있고 그동안 들어온 요청들은 잠시 대기하게 됩니다."
    found = joined(S.terminal(original, 49).join("\n"))

    assert_includes found, "기록을 다시"
    assert_includes found, "요청들은 잠시"
  end

  def test_joins_a_korean_line_broken_between_words_with_one_space
    original = "이번 주에는 알림 설정 화면을 고치고 다음 주에는 검색 결과 화면을 고칠 예정이며 두 화면은 따로 " \
               "배포해서 문제가 생기면 어느 쪽인지 바로 알 수 있게 하겠습니다."

    assert_equal original, joined(S.screen(original, 60).join("\n"))
  end

  # ledger: REQ-SH-2 "나뉜 셸 명령과 긴 주소"
  def test_joins_a_command_and_an_address_that_were_cut
    command = "docker run --rm -v /srv/reports:/data:ro -e REPORT_DATE=2026-12-25 example.com/report:4.2 --verbose"
    address = "https://docs.example.com/platform/reference/configuration/environment-variables?section=network"

    assert_equal command, joined(S.terminal(command, 60).join("\n"))
    assert_equal address, joined(S.terminal(address, 60).join("\n"))
    assert_equal command, joined(S.terminal(command, 70).join("\n"), command: true)
  end

  def test_joins_a_command_cut_once_after_a_bang
    # Copied from after a prompt of 20 cells in a terminal of 80, so the first
    # row is shorter than the width.
    pasted = "kubectl get pods --namespace billing --selector app=invoic\ne-worker --output wide"

    assert_equal "kubectl get pods --namespace billing --selector app=invoice-worker --output wide",
                 joined(pasted, command: true)
  end

  def test_keeps_the_commands_of_a_script_pasted_after_a_bang
    script = "bundle exec rake assets:precompile RAILS_ENV=production SECRET_KEY_BASE=1\n" \
             "echo finished the precompile step\nls -la public/assets"

    assert_nil Unwrap.join(script, command: true)
  end

  def test_keeps_a_backslash_at_the_end_of_a_line
    script = "curl --request POST https://api.example.com/v1/reports/weekly/regions/all/now \\\n" \
             "  --header 'Content-Type: application/json'"

    assert_nil Unwrap.join(script, command: true)
    assert_nil Unwrap.join(script)
  end

  # ledger: REQ-SH-2 "빈 줄로 나뉜 문단"
  def test_keeps_the_blank_lines_between_paragraphs
    first = "The first paragraph is long enough to be cut twice by a terminal that is sixty cells wide, " \
            "which is what happens here."
    second = "The second paragraph is separated from it by an empty line and is cut in the same way by " \
             "the very same terminal."
    pasted = [first, second].map { |text| S.screen(text, 60).join("\n") }.join("\n\n")

    assert_equal "#{first}\n\n#{second}", joined(pasted)
  end

  # Lines that are joined as prose, and are code inside a fence.
  CUT = "Every pull request is built on a clean machine, and the build fails when a test\n" \
        "leaves a file behind in the working folder, so that nothing depends on what ran\n" \
        "before it."

  def test_a_code_block_ends_only_at_marks_of_its_kind_as_on_the_screen
    assert joined(CUT), "these lines are not joined even outside a block"

    { "shorter marks" => %w[```` ``` ````], "marks of the other kind" => %w[``` ~~~ ```],
      "marks with an info string" => %w[``` ```ruby ```], "marks set in further" => ["```", "    ```", "```"],
      "tildes in backticks of the same length" => %w[~~~~ ```` ~~~~] }.each do |name, (open, inner, close)|
      assert_nil Unwrap.join("#{open}\n#{inner}\n#{CUT}\n#{close}"), "#{name} ended the block"
    end
  end

  def test_the_prose_after_a_closed_block_is_joined_again
    { "the same marks" => %w[``` ```], "longer marks" => %w[``` `````], "blanks behind them" => ["~~~", "~~~  "],
      "an opening with an info string" => %w[```ruby ```], "a set-in block" => ["  ```", "  ```"] }
      .each do |name, (open, close)|
        pasted = "#{open}\nx = 1\n#{close}\n\n#{CUT}"

        assert_equal "#{open}\nx = 1\n#{close}\n\n#{CUT.tr("\n", " ")}", joined(pasted), name
      end
  end

  # ledger: REQ-SH-2 "목록과 들여쓴 코드"
  def test_keeps_list_items_and_indented_code
    list = "- the first item of this list is long and has nothing after it that could belong\n" \
           "- the second item of this list is long and has nothing after it that could belong\n" \
           "1. a numbered item that is long enough to reach the edge of the screen or nearly so"
    code = "Run this:\n\n    for name in alpha beta gamma delta epsilon zeta eta theta iota kappa\n" \
           "    do echo \"$name\"\n    done"

    assert_nil Unwrap.join(list)
    assert_nil Unwrap.join(code)
  end

  def test_joins_the_wrapped_text_of_one_list_item_and_keeps_the_next_item_apart
    first = "keep the old endpoint until every client has moved to the new one, which we expect by spring"
    pasted = "- #{S.screen(first, 58).join("\n  ")}\n- then remove it"

    assert_equal "- #{first}\n- then remove it", joined(pasted)
  end

  # ledger: REQ-SH-2 "짧은 줄 여러 개"
  def test_keeps_short_lines
    assert_nil Unwrap.join("alpha\nbeta\ngamma\ndelta")
    assert_nil Unwrap.join("하나\n둘\n셋")
    assert_nil Unwrap.join("Best regards,\nJordan\nPlatform Operations")
  end

  # ledger: REQ-SH-2 "한 줄짜리 글"
  def test_leaves_one_line_alone
    assert_nil Unwrap.join("one line of text, however long it may be, has nothing to join it with at all here")
    assert_nil Unwrap.join("one line that ends with a break after its last word, as a copied line often does\n")
    assert_nil Unwrap.join("")
    assert_nil Unwrap.join("\n\n\n")
  end

  # ledger: REQ-SH-2 "이어 붙인 뒤 실행 취소"
  def test_one_undo_brings_the_pasted_text_back_and_the_next_takes_the_paste_away
    pasted = "I will be out on Thursday afternoon, so please send anything urgent to the\n" \
             "on-call address instead of to me."
    editor = TLRuby::TUI::Editor.new("Note: ")
    editor.perform("tui.editor.cursorLineStart")
    6.times { editor.perform("tui.editor.cursorRight") }
    editor.insert_joined(pasted, Unwrap.join(pasted).text)

    assert_equal "Note: #{pasted.tr("\n", " ")}", editor.text
    editor.perform("tui.editor.undo")
    assert_equal "Note: #{pasted}", editor.text, "one undo must bring back the breaks as pasted"
    editor.perform("tui.editor.undo")
    assert_equal "Note: ", editor.text, "the second undo must take the paste away"
  end

  def test_typing_after_a_joined_paste_is_undone_on_its_own
    pasted = "I will be out on Thursday afternoon, so please send anything urgent to the\n" \
             "on-call address instead of to me."
    editor = TLRuby::TUI::Editor.new
    editor.insert_joined(pasted, Unwrap.join(pasted).text)
    editor.type("!")
    editor.perform("tui.editor.undo")

    assert_equal pasted.tr("\n", " "), editor.text
    editor.perform("tui.editor.undo")
    assert_equal pasted, editor.text
  end

  # A text of ASCII and Korean alone is not looked through for the lines of a
  # box. A text that has them is.
  def test_rows_of_a_box_around_korean_text_stay_apart
    row = "│ 설정 파일을 다시 읽도록 고친 뒤에는 값이 바로 바뀌었습니다 │"

    assert_nil Unwrap.join([row, row, row].join("\n"))
  end

  # ledger: REQ-SH-2 "1MB 글"
  def test_takes_a_megabyte_of_any_text
    paragraph = "A sentence that is long enough to be cut by the screen is repeated many times over here. " * 3
    wrapped = "#{S.screen(paragraph, 80).join("\n")}\n\n" * (1_048_576 / paragraph.bytesize)
    found = Unwrap.join(wrapped)

    assert_equal paragraph.strip, found.text.lines.first.chomp
    assert_equal wrapped.scan("\n\n").size, found.text.scan("\n\n").size
    assert_nil Unwrap.join("short\n" * 200_000)
    assert_nil Unwrap.join(wrapped * 9), "a text of so many lines is left alone"
    assert_nil Unwrap.join("x" * 1_048_576)
    assert_nil Unwrap.join("#{"|" * 1_000_000}\n#{"|" * 48_000}")
    assert_nil Unwrap.join(" " * 1_048_576)
    assert_nil Unwrap.join("\n" * 1_048_576)
    odd = "\u{100000}\u200D\u0301 \u{1F600}" * 40_000
    assert_kind_of String, Unwrap.join("#{odd}\n#{odd}")&.text || odd
  end

  # ledger: REQ-SH-2 "1MB를 100ms 이하로 처리"
  def test_handles_a_megabyte_within_a_tenth_of_a_second
    rounds = Array.new(Timing::ROUNDS) { measured }
    rounds.first.each_key do |shape|
      best = rounds.each_with_index.map { |times, round| timing("1MB #{shape}, round #{round + 1}", times[shape]).p95 }

      assert_operator best.min, :<, 100, "#{shape} takes too long"
    end
  end

  # ledger: REQ-SH-2 "이어 붙였음을 알림"
  def test_says_that_lines_were_joined_and_how_to_undo_it
    assert_equal "Joined 1 line cut by the screen width. Press ctrl+- to undo.", Unwrap.notice(1, "ctrl+-")
    assert_equal "Joined 12 lines cut by the screen width. Press alt+z to undo.", Unwrap.notice(12, "alt+z")
    assert_equal "Joined 2 lines cut by the screen width.", Unwrap.notice(2, nil)
  end

  Development::SAMPLES.each do |sample|
    define_method("test_development_sample_#{sample.name.tr("-", "_")}") { assert_sample(sample) }
  end

  # ledger: REQ-FOLLOW-9
  PREFIX = "화면 사용량이 처음과 같은지 확인하고 다시 기록한 다음 사"
  TAIL = "용량이 줄었습니다."

  def test_a_repeated_korean_word_distinguishes_a_column_cut_from_a_word_gap
    original = PREFIX + TAIL
    assert_equal original, joined(S.terminal(original, S.cells(PREFIX)).join("\n"))
    assert_equal "#{PREFIX} #{TAIL}", joined("#{PREFIX}\n #{TAIL}")
    assert_equal "#{PREFIX} #{TAIL}", joined("#{PREFIX} \n#{TAIL}")
    apart = PREFIX.sub("사용량이", "사 용량이")
    assert_equal "#{apart} #{TAIL}", joined("#{apart}\n#{TAIL}")
    assert_equal "#{PREFIX}를 확인", joined("#{PREFIX}\n를 확인")
  end

  def test_ambiguous_korean_breaks_keep_the_original_lines_without_a_width_clue
    unknown = PREFIX.sub("사용량이", "처리량이")
    assert_nil joined("#{unknown}\n#{TAIL}")
    assert_nil joined("사용량이\n\n#{unknown}\n#{TAIL}")
    assert_nil joined("A1 사 용량이 #{PREFIX}\n#{TAIL}")
    assert_nil joined("사\n용량이")
  end

  def test_two_uncertain_cuts_are_not_evidence_for_each_other
    first = PREFIX.sub("사용량이", "처리량이")
    second = "용량이 다시 한번 이전과 같은지 확인하고 기록한 다음 정"
    assert_nil joined([first, second, "리합니다."].join("\n"))
  end

  def test_an_uncertain_cut_stays_literal_after_an_equally_wide_line
    first = PREFIX.sub("사용량이", "처리량이")
    previous = first.sub("화면", "출력").delete_suffix("사") + "정"
    assert_nil joined([previous, first, TAIL].join("\n"))
  end

  def test_structured_or_disabled_korean_pastes_keep_their_line_breaks
    raw = "#{PREFIX}\n#{TAIL}"
    ["```\n#{raw}\n```", "diff --git a/a b/a\n#{raw}", "- #{PREFIX}\n- #{TAIL}",
     "#{PREFIX}\n    #{TAIL}", "#{PREFIX}\n\n#{TAIL}"].each { |text| assert_nil joined(text) }

    with_held(settings: { "joinPastedLines" => false }) do |screen, server|
      screen.type("\e[200\u007e#{raw}\e[201\u007e")
      input_shows(screen, TAIL)
      refute_includes screen.text, "cut by the screen width"
      screen.key(:enter)
      answered(screen, "ok")
      assert_equal raw, server.requests.last.last_said
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end

  def test_a_korean_bracketed_paste_reports_actual_joins_and_one_undo_restores_the_lines
    paste = "\e[200\u007e#{PREFIX}\r\n#{TAIL}\e[201\u007e"
    with_screen(cols: 120) do |screen, server|
      ready(screen)
      screen.type(paste)
      screen.wait_for("Joined 1 line cut by the screen width. Press ctrl+- to undo.")
      screen.type("!")
      input_shows(screen, "!")
      screen.type("\x1f")
      screen.wait_until("typing not undone") { screen.input_lines == [PREFIX + TAIL] }
      screen.type("\x1f")
      screen.wait_until("lines not restored") { screen.input_lines == [PREFIX, TAIL] }
      screen.type("\x1f")
      screen.wait_until("paste not undone") { screen.input_lines.join.empty? }
      screen.type(paste)
      input_shows(screen, PREFIX + TAIL)
      screen.key(:enter)
      answered(screen, "ok")
      assert_equal PREFIX + TAIL, server.requests.last.last_said
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end

  # Only the English terminal cut is still ambiguous.
  KNOWN_MISSES = %w[b-en-terminal-132].freeze

  def test_held_back_samples
    wrong = (HeldBack::A + HeldBack::B).reject { |sample| right?(sample) }

    (HeldBack::A + HeldBack::B).each do |sample|
      next unless sample.name.match?(/-ko-(terminal|syllables)-/)

      assert_equal sample.expected, joined(sample.pasted), sample.name
    end
    assert_equal KNOWN_MISSES, wrong.map(&:name)
    wrong.each do |sample|
      assert_equal sample.expected.delete(" "), joined(sample.pasted).delete(" "), "#{sample.name}: more than a space"
    end
  end

  private

  def right?(sample)
    found = Unwrap.join(sample.pasted)
    return found.nil? unless sample.expected

    !found.nil? && S.rows_of(found.text) == S.rows_of(sample.expected)
  end

  def assert_sample(sample)
    found = Unwrap.join(sample.pasted)
    return assert_nil(found&.text, "#{sample.name} must be left alone") unless sample.expected

    refute_nil found, "#{sample.name} was not joined:\n#{sample.pasted}"
    assert_equal S.rows_of(sample.expected), S.rows_of(found.text), sample.name
  end

  # Milliseconds of processor time for each shape, from a process of its own
  # with no runtime type check.
  def measured
    script = File.join(__dir__, "..", "support", "unwrap_times.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, *$LOAD_PATH.flat_map { |path| ["-I", path] }, script)
    assert_predicate status, :success?, err
    JSON.parse(out)
  end
end
