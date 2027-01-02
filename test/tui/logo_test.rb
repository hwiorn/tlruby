# frozen_string_literal: true

require "test_helper"
require "digest"
require "json"
require "open3"
require "rbconfig"
require "support/clocked_app"
require "support/system_motion"
require "support/tui_session"
require "tlruby/tui/gem_art"
require "tlruby/tui/logo"
require "tlruby/tui/motion"

# The banner at the top of a new conversation: the large cut ruby beside the
# name, and the light that passes over it.
class LogoTest < Minitest::Test
  include SystemMotion
  include TUISession

  Logo = TLRuby::TUI::Logo
  TRUECOLOR = { "COLORTERM" => "truecolor" }.freeze
  TEXT = { version: "0.1.0", model: "claude-opus-5-5", folder: "~/work/tlruby" }.freeze
  # The screen opened at this time of the clock.
  OPENED = 100.0
  # The columns of the large ruby and where the words beside it begin.
  GEM_COLUMNS = (2..27)
  WORDS_AT = 31
  # How wide each row is on a wide screen: blank, the ruby alone, five rows of
  # the name, a space, version, model, folder, the ruby alone, blank.
  WIDTHS = [0, 28, 56, 56, 56, 56, 56, 28, 36, 46, 44, 28, 0].freeze

  # ledger: REQ-LOGO-2 observation: the large ruby, the name and the version
  def test_a_wide_screen_shows_the_large_ruby_beside_the_name_version_model_and_folder
    lines = banner

    assert_equal 13, lines.size
    assert_equal ["", ""], [text_of(lines.first), text_of(lines.last)]
    stone = lines[1, 11].map { |line| cells(line).take(GEM_COLUMNS.end + 1).map(&:first) }
    assert(stone.all? { |row| row.any? { |glyph| glyph != " " } }, "eleven rows of ruby")
    columns = stone.flat_map { |row| row.each_index.reject { |x| row[x] == " " } }
    assert_equal [GEM_COLUMNS.begin, GEM_COLUMNS.end], columns.minmax, "26 cells across"

    words = lines[1, 11].map { |line| cells(line).drop(WORDS_AT).map(&:first).join }
    assert_equal ["0.1.0", "claude-opus-5-5", "~/work/tlruby"], words[7, 3]
    assert(words[1, 5].all? { |row| row.match?(/\A[▀▄█ ]+\z/) }, "the name is drawn in half blocks")
    assert_equal ["", "", ""], words.values_at(0, 6, 10), "the words stand in the middle of the ruby's height"
    dim = TLRuby::TUI::STYLES.fetch(:dim)
    lines[8, 3].each { |line| assert_equal dim, line.spans.last.style }
  end

  def test_the_ruby_is_wine_red_and_no_background_is_painted
    [banner, banner(at: OPENED + 0.8)].each do |lines|
      lines.each do |line|
        cells(line).each_with_index do |(glyph, fg, bg), x|
          assert_empty bg, "a background where nothing lies over it, column #{x}" unless glyph == "▀"
          next unless GEM_COLUMNS.cover?(x) && glyph != " "

          [fg, bg].reject(&:empty?).each do |color|
            red, green, blue = color.delete("#").scan(/../).map { |part| part.to_i(16) }
            assert red > green && red > blue, "#{color} at column #{x} is not a red"
          end
        end
      end
    end
  end

  def test_every_row_has_its_exact_width
    [[60, 20], [61, 24], [80, 24], [200, 60]].each do |width, height|
      assert_equal WIDTHS, banner(width: width, height: height).map(&:width), "at #{width}x#{height}"
      assert_equal WIDTHS, banner(width: width, height: height, at: OPENED + 0.8).map(&:width)
    end
  end

  def test_no_row_is_wider_than_the_screen_at_any_size
    folder = "~/자료/프로젝트/아주 긴 폴더 이름/루비"

    (1..90).each do |width|
      [1, 10, 19, 20, 40].each do |height|
        lines = banner(width: width, height: height, folder: folder, at: OPENED + 0.8)
        assert lines.all? { |line| line.width <= width }, "at #{width}x#{height}: #{lines.map(&:width)}"
        refute_empty lines
      end
    end
  end

  def test_long_and_korean_names_are_cut_by_cells_and_the_folder_keeps_its_end
    folder = "~/문서/프로젝트/아주긴폴더이름을가진곳/루비에이전트"
    lines = banner(width: 60, folder: folder, model: "모델" * 40)

    model = text_of(lines[9])
    shown = text_of(lines[10])
    assert model.end_with?("…"), model
    assert shown.end_with?("루비에이전트"), shown
    assert_includes shown, "…"
    assert_includes 59..60, lines[10].width, "cut to the cells there are, not to the letters"
    assert_operator lines[9].width, :<=, 60
  end

  def test_only_the_given_text_is_shown_and_without_control_characters
    lines = banner(version: "0.1\e[31m.0", model: "claude\nopus", folder: "a\e]0;title\a\tb\r")

    words = lines[8, 3].map { |line| cells(line).drop(WORDS_AT).map(&:first).join }
    assert_equal ["0.1.0", "claude opus", "a   b"], words
  end

  # ledger: REQ-LOGO-2 "좁은 화면에서는 한 줄 표시"
  def test_a_narrow_or_low_screen_shows_one_line_with_the_small_icon
    icon = TLRuby::TUI::GemIcon.spans(:working, at: nil, truecolor: true)
    line = "▀▀▀▀▀ tlruby 0.1.0 · claude-opus-5-5 · ~/work/tlruby"

    [[59, 24], [80, 19]].each do |width, height|
      lines = banner(width: width, height: height)
      assert_equal [line], lines.map { |row| text_of(row) }, "at #{width}x#{height}"
      assert_equal glyphs(icon), cells(lines.fetch(0)).take(5)
      assert_equal line.length, lines.fetch(0).width
    end
    assert_equal 13, banner(width: 60, height: 20).size

    cut = banner(width: 30).fetch(0)
    assert_equal 30, cut.width
    assert text_of(cut).start_with?("▀▀▀▀▀ tlruby 0.1.0"), text_of(cut)
    assert text_of(cut).end_with?("…"), text_of(cut)
  end

  def test_the_light_passes_over_the_small_icon_too
    still = banner(width: 40)
    glinting = banner(width: 40, at: OPENED + 0.8)

    refute_equal still, glinting
    assert_equal text_of(still.fetch(0)), text_of(glinting.fetch(0))
    assert_equal still, banner(width: 40, at: OPENED + 2.0)
  end

  # ledger: REQ-LOGO-2 "트루컬러가 없는 터미널"
  def test_without_true_colour_the_ruby_is_a_still_cut_stone_in_the_terminals_own_red
    [{ "TERM" => "xterm-256color" }, TRUECOLOR.merge("NO_COLOR" => "1")].each do |env|
      plain = motion(env)
      still = banner(motion: plain)

      assert_equal WIDTHS, still.map(&:width)
      still.flat_map(&:spans).each do |span|
        refute_match(/#/, span.style.fg.to_s, "a 24 bit colour")
        assert_nil span.style.bg
      end
      stone = still[1, 11].map { |line| text_of(line)[0, GEM_COLUMNS.end + 1] }.join
      assert_operator stone.delete(" ▀▄").chars.uniq.size, :>=, 3, "the facets must read with no colour at all"
      assert_equal still, banner(motion: plain, at: OPENED + 0.8), "no light moves"
      assert_nil due(motion: plain, at: OPENED + 0.8)
      assert_equal "⬥ tlruby 0.1.0 · claude-opus-5-5 · ~/work/tlruby", text_of(banner(width: 59, motion: plain).fetch(0))
    end
  end

  # ledger: REQ-LOGO-2 observation: the light passes with the default setting
  def test_the_default_setting_moves_the_light_across_the_large_ruby
    [TLRuby::TUI::Motion.new(TRUECOLOR), motion(strength: "full")].each do |moving|
      still = banner(motion: moving)

      refute_equal still, banner(motion: moving, at: OPENED + 0.8)
      assert_equal still, banner(motion: moving, at: OPENED + 2.5), "between passes it is the still picture"
    end
  end

  def test_a_glint_crosses_from_left_to_right_every_three_seconds_from_the_opening
    still = banner
    places = [0.4, 0.8, 1.2].map do |into|
      lit = changed_columns(still, banner(at: OPENED + into))
      refute_empty lit, "nothing lit #{into} s into a pass"
      assert lit.all? { |x| GEM_COLUMNS.cover?(x) }, "the light left the ruby: #{lit}"
      lit.sum.fdiv(lit.size)
    end

    assert_equal places.sort, places
    assert_operator places.last - places.first, :>, 6
    (1..5).each do |pass|
      assert_equal banner(at: OPENED + 0.8), banner(at: OPENED + (3 * pass) + 0.8), "pass #{pass}"
    end
    assert_equal still, banner(at: OPENED), "a pass begins outside the stone"
    assert_equal still, banner(at: OPENED + 1.65), "and is over after 1.6 s"
  end

  # ledger: REQ-LOGO-2 "off에서는 멈춰 있음"
  def test_off_and_reduced_motion_keep_the_ruby_still
    reduced = motion
    with_system_command('echo "$LESS"') do |path|
      before = ENV.fetch("PATH")
      begin
        ENV["PATH"] = path
        reduced.ask_system
      ensure
        ENV["PATH"] = before
      end
    end

    [motion(strength: "off"), reduced].each do |still_motion|
      [0.0, 0.4, 0.8, 1.2, 3.8].each do |later|
        assert_equal banner, banner(motion: still_motion, at: OPENED + later)
        assert_nil due(motion: still_motion, at: OPENED + later)
      end
      assert_equal banner(width: 40), banner(width: 40, motion: still_motion, at: OPENED + 0.8)
    end
  end

  def test_between_passes_no_frame_is_due
    assert_in_delta OPENED + 0.5, due(at: OPENED + 0.5)
    assert_in_delta OPENED + 3.0, due(at: OPENED + 1.7)
    assert_in_delta OPENED + 3.0, due(at: OPENED + 2.99)
    assert_in_delta OPENED + 6.0, due(at: OPENED + 4.8)

    drawn = frames(motion, seconds: 30.0)
    # The frame that draws the still picture again may follow the pass.
    late = drawn.map { |at| (at - OPENED) % 3.0 }.select { |into| into > 1.6 + (1.0 / TLRuby::TUI::Motion::FRAMES_PER_SECOND) + 0.001 && into < 2.999 }
    assert_empty late, "frames between the passes"
    a_pass = 1.6 * TLRuby::TUI::Motion::FRAMES_PER_SECOND
    assert_in_delta 10 * (a_pass + 1), drawn.size, 12, "ten passes of 1.6 s"
  end

  def test_over_ssh_it_draws_at_most_15_frames_a_second
    drawn = frames(motion(TRUECOLOR.merge("SSH_TTY" => "/dev/pts/1")), seconds: 12.0)

    most = drawn.map { |from| drawn.count { |at| at >= from && at < from + 0.999 } }.max
    assert_operator most, :<=, 15
    assert_operator drawn.size, :>=, 4 * (1.6 * TLRuby::TUI::Motion::SSH_FRAMES_PER_SECOND).to_i
  end

  # ledger: REQ-LOGO-2 "첫 메시지를 보내면 빛이 멈춤"
  def test_after_the_first_message_no_time_is_given_and_the_light_stops
    still = banner(at: nil)

    assert_equal banner, still
    assert_nil due(at: nil)
    refute_equal still, banner(at: OPENED + 0.8)
  end

  # ledger: REQ-LOGO-2 "60초 동안 입력이 없으면 쉬고 키를 누르면 다시 지나감"
  def test_the_glint_rests_after_a_minute_without_a_key_and_a_key_starts_it_again
    still = banner

    # The pass that begins 57 s after the last key is the last one.
    refute_equal still, banner(at: OPENED + 57.8)
    assert_nil due(at: OPENED + 58.7)
    [60.8, 63.8, 600.8].each do |later|
      assert_equal still, banner(at: OPENED + later), "#{later} s after the last key"
      assert_nil due(at: OPENED + later)
    end

    # A pass that had begun is finished, though the minute ends during it.
    keyed = OPENED + 0.5
    refute_equal still, banner(at: OPENED + 61.0, keyed: keyed)
    assert_nil due(at: OPENED + 61.7, keyed: keyed)

    # The next key starts it again, from the left.
    pressed = OPENED + 200.7
    since = Logo.woken(at: pressed, since: OPENED, keyed: OPENED)
    assert_in_delta pressed, since
    assert_in_delta pressed, due(at: pressed, since: since, keyed: pressed)
    assert_equal still, banner(at: pressed, since: since, keyed: pressed)
    refute_equal still, banner(at: pressed + 0.8, since: since, keyed: pressed)

    # A key while it still passes leaves the passes where they were, also one
    # that comes during the last pass.
    assert_in_delta OPENED, Logo.woken(at: OPENED + 10.0, since: OPENED, keyed: OPENED + 5.0)
    assert_in_delta OPENED, Logo.woken(at: OPENED + 58.0, since: OPENED, keyed: OPENED)
    assert_in_delta OPENED, Logo.woken(at: OPENED + 60.2, since: OPENED, keyed: OPENED + 0.5)
  end

  def test_the_picture_depends_only_on_what_is_passed_in
    first = banner(at: OPENED + 0.8)
    banner(width: 40, at: OPENED + 1.1, model: "other")
    banner(motion: motion({ "TERM" => "dumb" }))

    assert_equal first, banner(at: OPENED + 0.8)
    assert_equal banner, banner
  end

  # The frames of one pass, and the still one, of three gems: the ruby, one of
  # the largest size, and one with holes and an odd number of half rows. With 24
  # bit colour on each background and without it. The reference includes the
  # readable dark wordmark; restoring its previous levels reproduces the old frames.
  DRAWN = "62134af61031aed127219b9f51e0923ca6858efc719df8511c59a9c04c0b798f"

  def test_every_frame_is_drawn_cell_for_cell_as_before
    large = art_of(Array.new(24) { |y| Array.new(32) { |x| ((x + y) % 7) / 7.0 } })
    holed = art_of(Array.new(7) { |y| Array.new(12) { |x| ((x + y) % 5).zero? ? nil : ((x * y) % 9) / 9.0 } })
    seen = [TRUECOLOR, TRUECOLOR.merge("COLORFGBG" => "0;15"), TRUECOLOR.merge("COLORFGBG" => "15;0"),
            { "TERM" => "xterm-256color" }]
    times = [nil, *Array.new(60) { |frame| OPENED + (frame / 30.0) }]
    digest = Digest::SHA256.new
    # The words take the styles of the theme in use, which another test sets.
    theme = TLRuby::TUI::Theme
    used = theme.current
    theme.use(theme.of(nil, :truecolor))
    [Logo::RUBY, large, holed].product(seen, times) do |art, env, at|
      banner(width: 80, height: 40, art: art, motion: motion(env), at: at).each do |line|
        line.spans.each { |span| digest << span.content << span.style.inspect << "\0" }
        digest << "\n"
      end
    end

    assert_equal DRAWN, digest.hexdigest
  ensure
    theme.use(used) if used
  end

  # The frames of one round, as support/frame_times.rb draws them.
  FRAMES = 480

  # The lowest mean of three rounds of the frames of +scene+, timed in a
  # process of their own with no runtime type check.
  def lowest_mean(name, scene)
    scene_times(scene).each_slice(FRAMES).with_index.map do |times, round|
      timing("#{name}, round #{round + 1} of #{Timing::ROUNDS}", times)
      times.sum / times.size
    end.min
  end

  def test_a_frame_costs_at_most_1_ms_of_cpu
    assert_operator lowest_mean("a frame of the banner", "banner"), :<=, 1.0
  end

  # ledger: REQ-LOGO-2 "시작 시간이 20ms 넘게 늘지 않음"
  def test_loading_the_logo_takes_at_most_20_ms
    script = <<~RUBY
      require "test_helper"
      require "tlruby/tui/transcript"
      require "tlruby/tui/gem_icon"
      clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      began = clock.call
      require "tlruby/tui/logo"
      puts clock.call - began
      $stdout.flush
      exit!(true)
    RUBY
    paths = $LOAD_PATH.flat_map { |path| ["-I", path.to_s] }
    spent = Array.new(3) do
      out, status = Open3.capture2(RbConfig.ruby, *paths, "-e", script)
      assert status.success?, out
      Float(out)
    end

    assert_operator spent.min, :<=, 0.020
  end

  def test_another_colour_set_draws_the_same_shape_in_those_colours
    wine = Logo::RUBY
    blue = TLRuby::TUI::GemArt.new(grid: wine.grid,
                                   palette: wine.palette.map { |level, color| [level, color.reverse] },
                                   highlight: wine.highlight.reverse)

    [nil, OPENED + 0.8].each do |at|
      one = banner(at: at)
      other = banner(at: at, art: blue)
      assert_equal one.map { |line| text_of(line) }, other.map { |line| text_of(line) }
      cells(other.fetch(4)).take(GEM_COLUMNS.end + 1).each do |glyph, fg, _|
        next if glyph == " "

        red, green, deep = fg.delete("#").scan(/../).map { |part| part.to_i(16) }
        assert deep > red && deep > green, "#{fg} is not a blue"
      end
    end
  end

  def test_another_shape_and_size_is_drawn_and_lit
    square = art_of(Array.new(8) { Array.new(12, 0.5) })
    lines = banner(art: square)

    # Four rows of stone in the middle of the nine rows of words.
    assert_equal 11, lines.size
    stone = lines.map { |line| text_of(line)[2, 12].to_s }
    assert_equal ["▀" * 12] * 4, stone.values_at(3, 4, 5, 6)
    assert(stone.values_at(1, 2, 7, 8, 9).all? { |row| row.strip.empty? })
    refute_equal lines, banner(art: square, at: OPENED + 0.8)
  end

  def test_a_gem_of_the_largest_size_fits_and_costs_at_most_1_ms_a_frame
    large = art_of(Array.new(24) { |y| Array.new(32) { |x| ((x + y) % 7) / 7.0 } })

    (60..90).each do |width|
      assert(banner(width: width, height: 40, art: large).all? { |line| line.width <= width }, "at #{width}")
    end
    assert_equal 1, banner(width: 61, height: 40, art: large).size, "no room beside a stone this wide"
    assert_equal 1, banner(width: 80, height: 20, art: large).size, "nor under one this tall"
    assert_equal 14, banner(width: 80, height: 40, art: large).size
    assert_time(lowest_mean("a frame of the largest banner", "banner_large"), :<=, 1.0)
  end

  def stone?(lines) = lines.any? { |line| line.include?("\u2580" * 12) }

  def greeted(env = TRUECOLOR, **options)
    clocked = ClockedApp.new(env, **options)
    clocked.app.greet
    clocked.draw
    clocked
  end

  def press(clocked, key)
    clocked.app.handle({ type: :key, key: key, modifiers: [], kind: :press })
  end

  def user_says(clocked, text)
    message = TLRuby::LLM::UserMessage.new(content: text)
    clocked.app.receive(TLRuby::Agent::Event.new(type: "message_start", message: message))
  end

  def test_many_warnings_leave_room_for_one_line_only
    clocked = greeted
    assert stone?(clocked.lines), "banner is missing"
    4.times { |number| clocked.app.notice("warning #{number}") }
    clocked.draw

    refute stone?(clocked.lines)
    assert(clocked.lines.any? { |line| line.include?("tlruby #{TLRuby::VERSION} · claude-opus-5-5") })
    4.times { |number| assert clocked.row_of("warning #{number}"), "warning #{number} is gone" }
  end

  # ledger: REQ-LOGO-2 "첫 메시지를 보내면 빛이 멈춤"
  def test_the_app_ends_the_light_when_the_first_message_is_under_way
    clocked = greeted
    before = clocked.draws
    clocked.advance(4.0)
    assert_operator clocked.draws - before, :>, 40, "no light passes while nothing is sent"

    user_says(clocked, "hi")
    clocked.settle
    draws = clocked.draws
    clocked.advance(10.0)

    assert_equal draws, clocked.draws
    assert_nil clocked.app.due
    assert stone?(clocked.lines), "the banner went away with the first message"
  end

  def test_the_app_rests_the_light_after_a_minute_and_a_key_starts_it_again
    clocked = greeted
    clocked.jump(58.0)
    clocked.draw
    assert clocked.app.due, "the light stopped before a minute was over"
    clocked.advance(8.0)
    assert_nil clocked.app.due, "a timer is left after a minute without a key"

    press(clocked, "a")
    clocked.draw
    before = clocked.draws
    clocked.advance(4.0)

    assert_operator clocked.draws - before, :>, 40
  end

  def test_the_banner_scrolls_away_like_what_was_said
    clocked = greeted
    user_says(clocked, "hi")
    clocked.draw
    assert stone?(clocked.lines)
    20.times { |number| clocked.app.notice("line #{number}") }
    clocked.draw

    refute stone?(clocked.lines)
    refute clocked.row_of("tlruby #{TLRuby::VERSION}"), "a banner off the screen is drawn"
  end

  def test_the_app_keeps_the_banner_still_when_motion_is_off
    clocked = greeted(TRUECOLOR, strength: "off")

    assert stone?(clocked.lines)
    assert_nil clocked.app.due
  end

  def test_the_app_draws_the_light_at_most_15_times_a_second_over_ssh
    clocked = greeted(TRUECOLOR.merge("SSH_CONNECTION" => "10.0.0.1 1 10.0.0.2 22"))
    before = clocked.draws
    clocked.advance(1.5)

    assert_operator clocked.draws - before, :<=, 23
    assert_operator clocked.draws - before, :>=, 15, "no light passes over SSH"
  end

  # The cells of the row the user's words stand in.
  def said_by_the_user(clocked)
    y = clocked.lines.index { |line| line[/\A▌?\s*(.*?)\s*(?:[◇◈◆]\s*)?(?:copy)?\s*\z/, 1] == "hi" } or
      flunk "the message is not on the screen:\n#{clocked.lines.join("\n")}"
    [clocked.cell(0, y), clocked.cell(1, y)]
  end

  def index_colour(number) = Ratatui::Color.indexed(number).to_s

  def test_what_the_user_said_reads_on_every_background
    seen = { nil => nil, "15;0" => 238, "0;15" => 254 }.map do |said, fill|
      clocked = ClockedApp.new(TRUECOLOR.merge("COLORFGBG" => said))
      user_says(clocked, "hi")
      clocked.draw
      bar, letter = said_by_the_user(clocked)
      if fill
        assert_equal [{ 238 => "#6E1D3A", 254 => "#EEB6CA" }.fetch(fill)] * 2, [bar[2], letter[2]], said
      else
        assert_equal ["▌", "h"], [bar.first, letter.first]
        assert_equal ["Reset", true], [letter[2], letter[3]], "not bold, or filled"
      end
    end
    assert_equal 3, seen.size
  end

  def test_a_background_told_after_the_start_is_drawn_with
    clocked = greeted
    name = -> { clocked.cell(31, clocked.row_of("▀" * 12) + 2)[1] }
    unknown = name.call
    user_says(clocked, "hi")
    clocked.draw

    clocked.app.background(:light)
    clocked.draw

    refute_equal unknown, name.call, "the name kept its shades"
    assert_equal "#EEB6CA", said_by_the_user(clocked).last[2]
  end

  PAGES = { dark: [[0, 0, 0], [30, 30, 30], [40, 44, 52]], light: [[255, 255, 255], [253, 246, 227]] }.freeze

  def luminance(colour)
    colour.zip([0.2126, 0.7152, 0.0722]).sum do |part, weight|
      value = part / 255.0
      weight * (value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055)**2.4)
    end
  end

  def contrast(one, two)
    low, high = [luminance(one), luminance(two)].sort
    (high + 0.05) / (low + 0.05)
  end

  def test_the_name_reads_on_the_background_it_is_drawn_for
    { nil => PAGES[:dark] + PAGES[:light], "15;0" => PAGES[:dark], "0;15" => PAGES[:light] }.each do |said, pages|
      lines = banner(motion: motion(TRUECOLOR.merge("COLORFGBG" => said)))
      colours = lines[2, 5].map { |line| cells(line).drop(WORDS_AT).map { |cell| cell[1] }.grep(/\A#/).first }

      assert_equal 5, colours.compact.size
      colours.map { |colour| colour.delete("#").scan(/../).map { |part| part.to_i(16) } }.product(pages).each do |colour, page|
        assert_operator contrast(colour, page), :>=, 3.0, "#{said.inspect}: #{colour} on #{page}"
      end
    end
  end

  def test_the_words_of_an_unknown_background_stay_within_wine_rose_and_pink
    TLRuby::TUI::Effects::WAVE.colors.fetch(nil).each do |red, green, blue|
      assert red > green && red > blue, "#{[red, green, blue]} is no red, rose or pink"
      assert_operator red - blue, :>, red / 4, "#{[red, green, blue]} reads as purple"
    end
  end

  def test_the_generator_in_the_repository_makes_the_table_again
    out, err, status = Open3.capture3(RbConfig.ruby, File.expand_path("../../script/gem-table", __dir__))

    assert_predicate status, :success?, err
    assert_equal Logo::TABLE, out.lines(chomp: true)
  end

  private

  def art_of(grid)
    TLRuby::TUI::GemArt.new(grid: grid, palette: Logo::RUBY.palette, highlight: Logo::RUBY.highlight)
  end

  def motion(env = TRUECOLOR, strength: "subtle") = TLRuby::TUI::Motion.new(env, strength: strength)

  def banner(width: 80, height: 24, motion: self.motion, at: nil, since: OPENED, keyed: since, art: Logo::RUBY, **text)
    Logo.rows(width: width, height: height, motion: motion, at: at, since: since, keyed: keyed, art: art,
              **TEXT, **text)
  end

  def due(at:, motion: self.motion, since: OPENED, keyed: since)
    Logo.due(motion: motion, at: at, since: since, keyed: keyed)
  end

  # The times at which the App's loop would draw: when the logo says so, and no
  # sooner than the terminal's pace allows.
  def frames(motion, seconds:)
    drawn = [OPENED]
    while (wanted = due(at: drawn.last, motion: motion))
      following = [wanted, drawn.last + motion.frame_seconds(0.0)].max
      break if following >= OPENED + seconds

      drawn << following
    end
    drawn
  end

  def text_of(line) = line.spans.map(&:content).join

  # Each character of +spans+ with its colours.
  def glyphs(spans)
    spans.flat_map do |span|
      span.content.grapheme_clusters.map { |glyph| [glyph, span.style.fg.to_s, span.style.bg.to_s] }
    end
  end

  def cells(line) = glyphs(line.spans)

  def changed_columns(one, other)
    one.zip(other).flat_map do |before, after|
      cells(before).zip(cells(after)).each_with_index.reject { |(was, is), _| was == is }.map(&:last)
    end
  end
end

# The banner on a real screen. These tests run nothing of tlruby in this
# process and spend their time waiting, so they run beside each other.
class LogoScreenTest < Minitest::Test
  include SystemMotion
  include TUISession

  parallelize_me!

  def stone?(lines) = lines.any? { |line| line.include?("▀" * 12) }

  def leave(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def on_screen(*replies, env: {}, **options)
    with_moving_terminal({ "COLORFGBG" => nil }.merge(env)) do |given|
      with_screen(*replies, env: given, **options) do |screen, server|
        ready(screen)
        yield screen, server
      end
    end
  end

  # ledger: REQ-LOGO-2 observation: the large ruby, the name and the version
  def test_the_app_of_a_new_conversation_shows_the_banner
    on_screen do |screen, _server|
      assert stone?(screen.lines), "banner is missing"
      assert screen.lines.any? { |line| line.include?("claude-opus-5-5") }
      assert screen.lines.any? { |line| line.include?("enter send") }, "the keys are not said"
      refute_includes screen.text, "tlruby #{TLRuby::VERSION} · enter", "the program is named twice"
      leave(screen)
    end
  end

  # ledger: REQ-LOGO-2 "이어서 연 세션에는 나오지 않음"
  def test_a_continued_conversation_opens_without_the_banner
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      FakeLLM.run(text: "earlier answer") do |url, _server|
        FakeLLM.tlruby(url, "-p", "earlier question", home: home, chdir: project)
      end
      on_screen(args: ["-c"], home: home, project: project) do |screen, _server|
        answered(screen, "earlier answer")

        refute stone?(screen.lines), "a conversation that goes on shows the banner"
        assert_includes screen.text, "tlruby #{TLRuby::VERSION} · enter send"
        leave(screen)
      end
    end
  end

  # No byte is written for longer than the time from one glint to the next.
  # A pass takes 1.6 s of every 3 s, so no window of 2 s is without one.
  def assert_still_from_now(screen, reason)
    sleep patient(0.6)
    before = screen.bytes
    sleep 2.0

    assert_equal before, screen.bytes, reason
  end

  def test_the_light_passes_on_the_real_screen_until_the_first_message
    on_screen(says("done")) do |screen, _server|
      sleep patient(0.3)
      before = screen.bytes
      sleep patient(1.8)
      assert_operator screen.bytes, :>, before, "no light passes"

      ask(screen, "go")
      screen.wait_for("Done")
      assert_still_from_now(screen, "the light passed after the first message")
      assert stone?(screen.lines), "the banner went away with the first message"
      leave(screen)
    end
  end

  def test_a_prompt_of_the_command_line_ends_the_light_too
    on_screen(says("done"), args: ["a prompt"]) do |screen, _server|
      screen.wait_for("Done")
      assert_still_from_now(screen, "the light passed after a prompt of the command line")
      leave(screen)
    end
  end

  def test_a_resize_changes_between_the_wide_form_and_one_line_at_once
    on_screen(cols: 120, rows: 40) do |screen, _server|
      assert stone?(screen.lines), "banner is missing"
      screen.resize(50, 15)
      screen.wait_until("the one line never came", within: 1.0) do
        !stone?(screen.lines) && screen.lines.any? { |line| line.start_with?("▀▀▀▀▀ tlruby #{TLRuby::VERSION} ·") }
      end
      screen.resize(80, 24)
      screen.wait_until("the stone never came back", within: 1.0) { stone?(screen.lines) }
      leave(screen)
    end
  end

  # A screen of 24 rows with files that give warnings, under +settings+ and
  # +keys+.
  def warned(settings, keys = { "tui.editor.fly" => "ctrl+t" })
    ScreenFolder.make do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
      File.write(File.join(home, ".tlruby", "agent", "keybindings.json"), JSON.generate(keys))
      File.write(File.join(home, ".tlruby", "agent", "settings.json"), JSON.generate(settings))
      on_screen(home: home) do |screen, _server|
        screen.wait_for("tui.editor.fly")
        yield screen
        leave(screen)
      end
    end
  end

  def test_the_warnings_of_the_start_stay_on_a_24_row_screen_below_the_banner
    warned({}) do |screen|
      above = screen.row_of("enter send")
      assert above && above < screen.row_of("tui.editor.fly"), screen.text
      assert stone?(screen.lines.take(above)), "one warning leaves room for the stone:\n#{screen.text}"
    end
    # Three warnings, so that they take more than the stone leaves whatever
    # the length of the temporary folder in the one that names a file.
    warned({ "motion" => "wild" }, { "tui.editor.fly" => "ctrl+t", "tui.editor.swim" => "ctrl+y" }) do |screen|
      screen.wait_for("using subtle")
      rows = [screen.row_of("tlruby #{TLRuby::VERSION} ·"), screen.row_of("enter send"), screen.row_of("tui.editor.fly"),
              screen.row_of("tui.editor.swim"), screen.row_of("using subtle")]

      assert rows.all?, "a warning, the keys or the banner left the screen:\n#{screen.text}"
      assert_equal rows.sort, rows
      refute stone?(screen.lines), screen.text
    end
  end
end
