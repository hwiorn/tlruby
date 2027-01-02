# frozen_string_literal: true

require "test_helper"
require "json"
require "support/clocked_app"
require "support/system_motion"
require "support/terminal_env"
require "support/tui_session"

# What moves on the screen: what it shows at a given time, when it draws and how
# it is turned down.
class EffectsTest < Minitest::Test
  include SystemMotion
  include TUISession
  include TerminalEnv

  TRUECOLOR = ClockedApp::TRUECOLOR
  ICON = (0...5)

  def motion(env = TRUECOLOR, strength: "subtle") = TLRuby::TUI::Motion.new(env, strength: strength)

  def effects(...) = TLRuby::TUI::Effects.new(motion(...))

  def activity(phase = :working, phrase = "Thinking", since: 0.0, changed: 0.0, before: nil)
    TLRuby::TUI::Effects::Activity.new(phase: phase, phrase: phrase, since: since, changed: changed, before: before,
                                       key: ("esc to interrupt" if phase == :working))
  end

  # Spans as one [character, foreground, background, bold, dim] per character.
  def glyphs(spans)
    spans.flat_map do |span|
      style = span.style
      span.content.grapheme_clusters.map do |character|
        [character, style.fg&.to_s, style.bg&.to_s, style.has_modifier?(:bold), style.has_modifier?(:dim)]
      end
    end
  end

  def shown(spans) = spans.map(&:content).join

  def words(spans, phrase)
    start = shown(spans).index(phrase) or flunk "#{phrase.inspect} is not in #{shown(spans).inspect}"
    glyphs(spans)[start, phrase.size]
  end

  def rgb(colour) = colour.to_s.delete_prefix("#").scan(/../).map { |part| part.to_i(16) }

  # The colours of the letters of +phrase+ at +at+, as [red, green, blue].
  def waved(phrase, at:, env: TRUECOLOR)
    words(effects(env).frame(activity(:working, phrase), at: at), phrase).map { |glyph| rgb(glyph[1]) }
  end

  # ledger: REQ-FX-1 "시각 0"
  def test_at_time_zero_every_letter_has_its_colour_and_is_bold
    spans = effects.frame(activity, at: 0.0)
    letters = words(spans, "Thinking")

    assert(letters.all? { |glyph| glyph[1].start_with?("#") && glyph[3] }, "a letter is plain")
    assert_operator letters.map { |glyph| glyph[1] }.uniq.size, :>=, 3
    assert_includes shown(spans), "0s"
    assert_includes shown(spans), "esc to interrupt"
  end

  # ledger: REQ-FX-1 "주기의 절반"
  def test_at_half_a_period_every_colour_has_moved_on
    start = waved("Thinking", at: 0.0)
    half = waved("Thinking", at: 0.8)

    start.zip(half).each { |one, two| assert_operator distance(one, two), :>, 35, "a letter kept its colour" }
  end

  def distance(one, two) = Math.sqrt(one.zip(two).sum { |a, b| (a - b)**2 })

  # The light goes 11 cells in the 1.6 s of the ruby's glint.
  def test_the_colours_travel_from_left_to_right
    phrase = "Running bash, read, grep"
    start = waved(phrase, at: 0.0)
    later = waved(phrase, at: 1.6 * 2 / 11)

    start.first(phrase.size - 2).zip(later.drop(2)).each { |one, two| assert_operator distance(one, two), :<, 8 }
    refute_equal start, later
  end

  # ledger: REQ-FX-1 "주기의 끝"
  def test_at_the_end_of_a_period_the_words_look_as_at_its_start
    assert_equal waved("Thinking", at: 0.0), waved("Thinking", at: 1.6)
    assert_equal glyphs(effects.frame(activity, at: 0.0))[ICON], glyphs(effects.frame(activity, at: 1.6))[ICON]

    frames = (0..60).map { |number| waved("Thinking", at: number / 30.0) }
    frames.each_cons(2) do |one, two|
      one.zip(two).each { |a, b| assert_operator distance(a, b), :<, 40, "the colour jumps" }
      refute_equal one, two, "the wave rests"
    end
  end

  def test_a_short_word_shows_three_clearly_different_colours_at_every_moment
    [TRUECOLOR, TRUECOLOR.merge("COLORFGBG" => "15;0"), TRUECOLOR.merge("COLORFGBG" => "0;15")].each do |env|
      48.times do |number|
        colours = waved("Thinking", at: number / 30.0, env: env)
        apart = colours.each_with_object([]) do |colour, kept|
          kept << colour if kept.all? { |other| distance(colour, other) > 40 }
        end

        assert_operator apart.size, :>=, 3, "#{env["COLORFGBG"].inspect} at frame #{number}: #{colours.inspect}"
      end
    end
  end

  DARK_PAGES = [[0, 0, 0], [30, 30, 30], [40, 44, 52]].freeze
  LIGHT_PAGES = [[255, 255, 255], [253, 246, 227]].freeze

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

  def test_no_letter_sinks_into_the_background
    { nil => DARK_PAGES + LIGHT_PAGES, "15;0" => DARK_PAGES, "15;default;8" => DARK_PAGES,
      "0;15" => LIGHT_PAGES, "0;default;7" => LIGHT_PAGES }.each do |said, pages|
      env = TRUECOLOR.merge("COLORFGBG" => said)
      colours = (0...48).flat_map { |number| waved("Running bash", at: number / 30.0, env: env) }.uniq

      colours.product(pages).each do |colour, page|
        assert_operator contrast(colour, page), :>=, 3.0, "#{said.inspect}: #{colour} on #{page}"
      end
    end
  end

  def test_a_known_background_gets_the_wider_run_of_shades
    lightness = lambda do |said|
      env = TRUECOLOR.merge("COLORFGBG" => said)
      (0...48).flat_map { |number| waved("Thinking", at: number / 30.0, env: env) }.map { |colour| luminance(colour) }.minmax
    end

    assert_operator lightness.call("15;0").last, :>, 0.6, "no pale light on a dark background"
    assert_operator lightness.call("0;15").first, :<, 0.05, "no deep shade on a light background"
  end

  def test_a_tool_line_has_a_small_gem_of_its_own_and_not_the_ruby
    spans = effects.marker(:running, at: 1.0, began: 0.5, ended: nil)

    assert_includes %w[◆ ✦], spans.first.content
    assert_equal 1, Ratatui::Span.raw(spans.first.content).width
    refute_includes shown(spans), "▀"
    assert_equal " run", shown(spans).delete_prefix(spans.first.content)
    assert_equal 1, words(spans, "run").map { |glyph| glyph.drop(1) }.uniq.size, "light passes over the word"
    assert_equal 1 + 1 + "run".size, effects.marker_width(:running)
    %w[◆ ✦].each { |stone| assert_equal 1, Ratatui::Span.raw(stone).width, stone }
  end

  # The small gem of a call that began at +began+, at +at+.
  def stone(began, at, subject = effects)
    glyphs(subject.marker(:running, at: at, began: began, ended: nil)).first
  end

  def test_the_small_gem_breathes_through_wine_and_sparkles_once_a_cycle
    cycle = (0...72).map { |number| stone(0.0, number / 30.0) }
    sparks = cycle.map { |glyph| glyph.first == "✦" }

    colours(cycle).each { |red, green, blue| assert red > green && red > blue, "not wine" }
    assert_operator cycle.map { |glyph| glyph[1] }.uniq.size, :>=, 20, "it does not breathe"
    assert_equal 1, (sparks + [sparks.first]).each_cons(2).count { |one, two| two && !one }, "sparks: #{sparks}"
    assert_operator sparks.count(true), :<=, 8, "the sparkle is not short"
  end

  def test_tools_running_at_once_do_not_sparkle_in_step
    began = [50.0, 50.000021, 50.000047, 50.4]
    when_sparking = began.map do |start|
      (0...72).select { |number| stone(start, 60.0 + (number / 30.0)).first == "✦" }
    end

    assert_equal began.size, when_sparking.uniq.size, when_sparking.inspect
    assert_empty when_sparking.reduce(:&), "all of them sparkle at once"
  end

  def test_an_ended_tool_keeps_a_small_gem_in_the_colour_of_the_result
    done, failed = %i[done failed].map { |state| effects.marker(state, at: 9.0, began: 1.0, ended: 2.0) }

    assert_equal ["◆", "◆"], [done.first.content, failed.first.content]
    bg = done.last.style.bg.to_s
    assert_match(/\A#[0-9a-f]{6}\z/i, bg)
    red, green, _ = bg[1..].scan(/../).map { |pair| pair.to_i(16) }
    assert_operator green, :>, red, "done bg not emerald"
    fail_bg = failed.first.style.bg.to_s
    assert_match(/\A#[0-9a-f]{6}\z/i, fail_bg)
    fr, fg_c, fb = fail_bg[1..].scan(/../).map { |pair| pair.to_i(16) }
    assert fr > fg_c && fg_c > fb, "failed bg not amber"
    assert_equal ["◆ ran", "◆ err"], [shown(done), shown(failed)]
  end

  def test_the_small_gem_is_still_without_24_bit_colour_or_motion
    [effects({}), effects(TRUECOLOR, strength: "off")].each do |subject|
      seen = (0...24).map { |number| glyphs(subject.marker(:running, at: number / 10.0, began: 0.0, ended: nil)) }

      assert_equal 1, seen.uniq.size, "the gem of a tool moves"
      assert_equal "◆ run", seen.first.map(&:first).join
      refute subject.marker_moves?(:running, at: 1.0, began: 0.0, ended: nil)
    end
  end

  # A ruby of another make: blue, with a point under every cell but the middle one.
  def sapphire(**changes)
    ramp = [[0.0, [0, 0, 60]], [1.0, [60, 120, 255]]]
    TLRuby::TUI::GemIcon::RUBY.with(shades: %i[working done failed waiting].to_h { |state| [state, ramp] }, **changes)
  end

  def test_another_palette_is_drawn_as_given
    icons = TLRuby::TUI::GemIcon
    wave = TLRuby::TUI::Effects::WAVE.with(colors: { nil => [[0, 90, 0], [0, 200, 0]] })
    small = icons::SMALL.with(dim: [0, 0, 100], bright: [0, 0, 250], still: [0, 0, 180],
                              colors: { done: [1, 2, 3], failed: [4, 5, 6] })
    subject = TLRuby::TUI::Effects.new(motion, ruby: sapphire, stone: small, wave: wave)
    spans = subject.frame(activity, at: 0.3)

    colours(glyphs(spans)[ICON]).each { |red, green, blue| assert blue > red && blue > green, "not the given shades" }
    words(spans, "Thinking").each { |glyph| assert_equal [0, 0], rgb(glyph[1]).values_at(0, 2), "not the given wave" }
    colours([stone(0.0, 0.2, subject)]).each { |red, green, _| assert_equal [0, 0], [red, green] }
    assert_equal "#010203", subject.marker(:done, at: nil, began: nil, ended: nil).first.style.fg.to_s
  end

  def test_another_grid_of_the_same_width_is_drawn_as_given
    ruby = sapphire(rows: [[1.0, 0.0, 1.0, 0.0, 1.0], [1.0, 1.0, nil, 1.0, 1.0]])
    subject = TLRuby::TUI::Effects.new(motion, ruby: ruby, stone: TLRuby::TUI::GemIcon::SMALL.with(symbol: "o"))
    cells = glyphs(subject.frame(activity(:done, "Done"), at: 1.0))[ICON]

    assert_equal ["▀"] * 5, cells.map(&:first)
    assert_equal [false, false, true, false, false], cells.map { |cell| cell[2].nil? }, "the given point"
    assert_operator rgb(cells[0][1])[2], :>, rgb(cells[1][1])[2], "the given light of a facet"
    assert_equal "o", subject.marker(:done, at: nil, began: nil, ended: nil).first.content
  end

  # ledger: REQ-FX-1 "프레임을 건너뛰어도 같은 시각이면 같은 화면"
  def test_the_same_time_gives_the_same_picture_whatever_frames_were_skipped
    every = ClockedApp.new
    skipping = ClockedApp.new
    [every, skipping].each do |clocked|
      clocked.start_answer
      clocked.answer("Working on it")
      clocked.start_tool
      clocked.draw
    end

    every.advance(0.17)
    skipping.jump(0.17)
    [every, skipping].each(&:draw)

    assert_operator every.draws, :>, skipping.draws + 2, "no frames were drawn in between"
    assert_equal every.picture, skipping.picture
  end

  # ledger: REQ-FX-1 "효과 도중 상태가 바뀜"
  def test_a_change_of_state_during_an_effect_dims_the_old_words_and_brings_the_new_ones
    changed = activity(:working, "Running bash", since: 0.0, changed: 5.0, before: "Thinking")

    early = effects.frame(changed, at: 5.05)
    assert(words(early, "Thinking").all? { |glyph| glyph[4] }, "the old words were not dimmed")
    refute_includes shown(early), "Running"

    coming = shown(effects.frame(changed, at: 5.2))
    assert_includes coming, "Ru"
    refute_includes coming, "Running bash"
    refute_includes coming, "Thinking"

    after = shown(effects.frame(changed, at: 5.5))
    assert_includes after, "Running bash"
    refute_includes after, "Thinking"
  end

  def test_newly_arrived_words_of_an_answer_are_bright_and_then_settle
    clocked = ClockedApp.new
    clocked.start_answer
    clocked.answer("오래된 말 ")
    clocked.advance(1.0)
    clocked.draw
    clocked.answer("오래된 말 새 글자")
    clocked.advance(0.14)

    fresh = clocked.cells_of("새").first
    assert fresh[3], "the new words are not bright"
    assert_match(/\A#/, fresh[1])
    assert_equal "Reset", clocked.cells_of("말").first[1], "words that were there before are bright"

    clocked.advance(1.0)
    settled = clocked.cells_of("새").first
    assert_equal ["Reset", false], [settled[1], settled[3]]
  end

  def test_the_marker_of_a_running_tool_moves_and_flashes_once_when_it_ends
    clocked = ClockedApp.new
    clocked.start_tool
    clocked.draw
    row = clocked.row_of("$ sleep 9")
    running = clocked.picture[row]
    clocked.advance(0.5)
    refute_equal running, clocked.picture[row], "the marker did not move"

    clocked.end_tool
    clocked.draw
    flashing = clocked.cells_of("ran")
    red, green, = rgb(flashing.first[2])
    assert_operator green, :>, red, "no flash in the colour of success"

    clocked.advance(1.0)
    settled = clocked.cells_of("ran")
    assert(settled.all? { |cell| cell[2] == "Reset" }, "the flash stayed")
    assert_nil clocked.app.due
  end

  def test_a_tool_that_fails_flashes_in_the_colour_of_failure
    clocked = ClockedApp.new
    clocked.start_tool
    clocked.draw
    clocked.end_tool(failed: true)
    clocked.draw
    red, green, blue = rgb(clocked.cells_of("err").first[2])

    assert_operator red, :>, green
    assert_operator green, :>, blue
  end

  # ledger: REQ-FX-1 "효과 계산이 프레임당 1ms 이하"
  def test_the_effects_of_a_frame_cost_no_more_than_a_millisecond
    assert_operator best_p95("effects of one frame") { scene_times("effects") }, :<=, 1.0
  end

  # Reading the setting and a signal must not make Ruby warn into the
  # conversation.
  def test_no_warning_of_ruby_reaches_the_screen_at_the_start_or_at_a_resize
    with_moving_terminal do |env|
      with_screen(says("answered"), env: env) do |screen, _server|
        ready(screen)
        screen.resize(90, 20)
        screen.wait_until("the new size was never drawn") { screen.lines.any? { |line| line.start_with?("─" * 90) } }
        ask(screen, "go")
        screen.wait_for("Done")

        refute_includes screen.output, "warning:"
      end
    end
  end

  def test_nothing_moves_while_a_question_waits
    clocked = ClockedApp.new
    clocked.start_tool
    clocked.draw
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "sleep 9" })
    asked = Thread.new { clocked.app.ask("Run this command?", call) }
    sleep 0.005 until clocked.app.instance_variable_get(:@question) || !asked.alive?
    clocked.settle
    waiting = clocked.picture

    assert_nil clocked.app.due, "a timer runs while the question waits"
    clocked.jump(0.7)
    clocked.draw
    assert_equal waiting, clocked.picture, "something moved while the question waited"

    clocked.app.handle({ type: :key, key: :up, modifiers: [], kind: :press })
    clocked.app.handle({ type: :key, key: :enter, modifiers: [], kind: :press })
    assert_equal true, asked.value
    assert clocked.app.due, "nothing moves again after the answer"
  end

  def app_with_fake_clock
    assert TLRuby::TUI::App.method_defined?(:due),
           "no frame schedule, so nothing says whether the idle screen was redrawn"
    ClockedApp.new
  end

  # ledger: REQ-FX-2 "턴이 끝난 직후"
  def test_does_not_redraw_while_idle
    app = app_with_fake_clock.tap(&:finish_turn)
    app.settle
    draws = app.draws
    app.advance(5.0)

    assert_equal draws, app.draws, "idle screen was redrawn"
    assert_nil app.app.due, "a timer is left while idle"
  end

  # ledger: REQ-FX-2 "도구가 실패로 끝난 직후"
  def test_does_not_redraw_while_idle_after_a_tool_failed
    app = app_with_fake_clock
    app.finish_turn(failed: true)
    assert app.app.due, "the flash of the failure has no frame to come"
    app.settle
    draws = app.draws
    app.advance(5.0)

    assert_equal draws, app.draws, "idle screen was redrawn"
    assert_nil app.app.due
  end

  def processor_seconds(pid)
    fields = File.read("/proc/#{pid}/stat").rpartition(")").last.split
    (fields[11].to_i + fields[12].to_i) / Etc.sysconf(Etc::SC_CLK_TCK).to_f
  end

  # ledger: REQ-FX-2 "쉬는 동안 CPU 사용률 1% 이하"
  def test_an_idle_screen_uses_at_most_one_percent_of_a_core
    skip "no /proc to read the processor time from" unless File.exist?("/proc/self/stat")

    with_moving_terminal do |env|
      with_screen(says("answered"), env: env) do |screen, _server|
        ready(screen)
        ask(screen, "go")
        screen.wait_for("Done")
        sleep patient(1.0)
        pid = screen.command_pid
        bytes = screen.bytes
        used = processor_seconds(pid)
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep 5.0
        share = 100 * (processor_seconds(pid) - used) / (Process.clock_gettime(Process::CLOCK_MONOTONIC) - began)

        puts "\nidle for 5 s: #{share.round(2)}% of a core, #{screen.bytes - bytes} bytes written"
        assert_equal bytes, screen.bytes, "idle screen was redrawn"
        assert_time(share, :<=, 1.0)
      end
    end
  end

  def configured(value)
    ScreenFolder.make do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"))
      File.write(File.join(home, ".tlruby", "agent", "settings.json"), JSON.generate(value))
      yield TLRuby::Config.load(home: home, cwd: home, env: {}, project: false)
    end
  end

  # A running tool under the setting +strength+: what shows at first and a
  # second later, and the app.
  def running_under(strength, env = TRUECOLOR)
    clocked = ClockedApp.new(env, strength: strength)
    clocked.start_tool
    clocked.draw
    first = clocked.picture
    clocked.jump(0.4)
    clocked.draw
    [first, clocked.picture, clocked]
  end

  # ledger: REQ-FX-3 "subtle"
  def test_subtle_is_the_default_and_moves
    configured({}) { |config| assert_equal "subtle", config.motion }
    configured({ "motion" => "subtle" }) do |config|
      first, later, clocked = running_under(config.motion)

      refute_equal first, later
      assert clocked.app.due
    end
  end

  # ledger: REQ-FX-3 "full"
  def test_full_is_accepted_and_moves_as_subtle_does
    configured({ "motion" => "full" }) do |config|
      assert_equal "full", config.motion
      assert_empty config.notices
      assert_equal running_under("subtle").first(2), running_under(config.motion).first(2)
    end
  end

  # ledger: REQ-FX-3 "off"
  def test_off_shows_a_still_picture_and_schedules_nothing
    configured({ "motion" => "off" }) do |config|
      first, later, clocked = running_under(config.motion)

      assert_equal first, later, "something moved"
      # The seconds a command has run are still told.
      assert_in_delta clocked.time + 1.0, clocked.app.due
      assert(clocked.lines.any? { |line| line.include?("◆ run $ sleep 9") })
      clocked.end_tool
      clocked.draw
      assert(clocked.cells_of("ran").all? { |cell| cell[2] == "Reset" }, "something flashed")
    end
  end

  # ledger: REQ-FX-3 "모르는 설정값"
  def test_an_unknown_value_is_reported_and_the_default_used
    configured({ "motion" => "wild" }) do |config|
      assert_equal "subtle", config.motion
      assert(config.notices.any? { |notice| notice.include?("settings.json") && notice.include?("off, subtle, full") },
             config.notices.inspect)
    end
  end

  def with_path(path)
    before = ENV.fetch("PATH")
    ENV["PATH"] = path
    yield
  ensure
    ENV["PATH"] = before
  end

  # ledger: REQ-FX-3 "시스템 설정을 읽을 수 없음"
  def test_a_system_setting_that_cannot_be_read_leaves_motion_on_and_delays_nothing
    ScreenFolder.make do |empty|
      with_path(empty) { assert_readable_as_moving("there is no such command") }
    end
    with_system_command("exit 1") do |path|
      with_path(path) { assert_readable_as_moving("the command fails") }
    end
    with_system_command("exec sleep 30") do |path|
      with_path(path) { assert_readable_as_moving("the command hangs") }
    end
  end

  def assert_readable_as_moving(reason)
    subject = motion
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    subject.ask_system(seconds: 0.3)

    assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 1.0, reason)
    assert_predicate subject, :moves?, reason
  end

  def test_a_system_that_asks_for_less_motion_gets_a_still_screen
    with_system_command('echo "$LESS"') do |path|
      with_path(path) do
        clocked = ClockedApp.new
        clocked.motion.ask_system
        clocked.start_tool
        clocked.draw

        refute_predicate clocked.motion, :moves?
        assert_in_delta clocked.time + 1.0, clocked.app.due
      end
    end
  end

  def draws_in_two_seconds_of_a_streaming_answer(env)
    clocked = ClockedApp.new(env)
    clocked.start_answer
    clocked.draw
    before = clocked.draws
    text = +""
    400.times do
      clocked.answer(text << "a ")
      clocked.advance(0.005)
    end
    clocked.draws - before
  end

  # ledger: REQ-FX-3 "SSH에서는 초당 15프레임 이하"
  def test_over_ssh_at_most_fifteen_frames_a_second_are_drawn
    remote = TRUECOLOR.merge("SSH_CONNECTION" => "10.0.0.1 1 10.0.0.2 22")
    waiting = ClockedApp.new(remote)
    waiting.start_tool
    waiting.draw
    before = waiting.draws
    waiting.advance(2.0)

    assert_operator waiting.draws - before, :<=, 30
    assert_operator waiting.draws - before, :>=, 20
    assert_operator draws_in_two_seconds_of_a_streaming_answer(remote), :<=, 30
    assert_operator draws_in_two_seconds_of_a_streaming_answer(TRUECOLOR), :>, 45
  end

  def test_colour_is_24_bit_only_where_the_terminal_says_so
    assert_predicate motion({ "COLORTERM" => "truecolor" }), :truecolor?
    assert_predicate motion({ "COLORTERM" => "24bit" }), :truecolor?
    assert_predicate motion({ "TERM" => "xterm-direct" }), :truecolor?
    assert_predicate motion({ "TERM" => "xterm-kitty" }), :truecolor?
    refute_predicate motion({ "TERM" => "xterm-256color" }), :truecolor?
    refute_predicate motion({ "COLORTERM" => "truecolor", "NO_COLOR" => "1" }), :truecolor?
  end

  def icon(phase, at:) = glyphs(effects.frame(activity(phase, phase.to_s.capitalize), at: at))[ICON]

  def colours(cells) = cells.flat_map { |cell| [cell[1], cell[2]] }.grep(/\A#/).map { |colour| rgb(colour) }

  # ledger: REQ-FX-4 "네 상태 각각"
  def test_the_ruby_has_its_own_colours_in_each_of_four_states
    %i[working done failed waiting].each do |phase|
      assert_equal ["▀"] * 5, icon(phase, at: 1.0).map(&:first), phase.to_s
    end
    colours(icon(:working, at: 1.0)).each { |red, green, blue| assert red > green && red > blue, "not wine" }
    colours(icon(:done, at: 1.0)).each { |red, green, blue| assert green > red && green >= blue, "not emerald" }
    colours(icon(:failed, at: 1.0)).each { |red, green, blue| assert red > green && green > blue, "not amber" }
    colours(icon(:waiting, at: 1.0)).each { |parts| assert_equal 1, parts.uniq.size, "not grey" }

    refute_equal icon(:working, at: 0.3), icon(:working, at: 0.9), "no light passes over the working ruby"
    assert_equal icon(:working, at: 0.3), icon(:working, at: 1.9), "the light does not come back after 1.6 s"
    %i[done failed waiting].each { |phase| assert_equal icon(phase, at: 0.3), icon(phase, at: 0.9), phase.to_s }
    assert_includes shown(effects.frame(activity(:failed, "Failed"), at: 1.0)), "Failed"
  end

  # A facet close to white is lost on a light background.
  def test_no_facet_of_a_still_ruby_is_close_to_white
    %i[done failed].each do |state|
      cells = glyphs(effects.frame(activity(state, state.to_s), at: 1.0))[ICON]

      colours(cells).each { |red, green, blue| assert_operator [red, green, blue].min, :<, 180, state.to_s }
    end
  end

  # ledger: REQ-FX-4 "색 없이도 글자로 상태를 구분"
  def test_the_words_tell_the_states_apart_without_colour
    plain = effects({})
    texts = { working: "Thinking", done: "Done", failed: "Failed", waiting: "Waiting for your answer" }
    frames = texts.map { |phase, phrase| plain.frame(activity(phase, phrase), at: 1.0) }

    frames.zip(texts.values).each do |spans, phrase|
      assert_equal "⬥ #{phrase}", shown(spans)[0, phrase.size + 2]
      assert_empty colours(glyphs(spans)), "24 bit colour on a terminal without it"
    end
  end

  def test_without_24_bit_colour_a_wave_of_bold_and_dim_travels_through_the_words
    frames = (0...48).map do |number|
      words(effects({}).frame(activity(:working, "Thinking"), at: number / 30.0), "Thinking").map do |glyph|
        next :bold if glyph[3]

        glyph[4] ? :dim : :normal
      end
    end

    frames.each { |levels| assert_operator levels.uniq.size, :>=, 2, "one weight all over" }
    assert_equal %i[bold dim normal], frames.flatten.uniq.sort
    assert_operator frames.uniq.size, :>=, 8, "the wave does not travel"
  end

  SENTENCE = "alpha bravo charlie delta echo foxtrot golf hotel india juliett"

  def streaming(text)
    app_with_fake_clock.tap do |app|
      app.start_answer
      app.draw
      app.answer(text)
    end
  end

  # What is on the screen of the line +whole+ so far. A finished answer has its
  # copy button at the right.
  def shown_of(app, whole)
    rows = app.lines.map { |line| line.sub(/\s+copy\s*\z/, "").strip }
    rows.find { |row| !row.empty? && whole.start_with?(row) }.to_s
  end

  # ledger: REQ-FX-5 "한 줄"
  def test_one_line_of_an_answer_appears_evenly_and_is_whole_within_120_ms
    app = streaming(SENTENCE)
    early, later = Array.new(2) do
      app.advance(0.04)
      shown_of(app, SENTENCE).size
    end
    app.advance(0.056)

    assert_operator early, :>, 0
    assert_operator later, :>, early
    assert_operator later, :<, SENTENCE.size
    assert_equal SENTENCE, shown_of(app, SENTENCE)
  end

  # ledger: REQ-FX-5 "1만 줄이 한 번에 도착"
  def test_ten_thousand_lines_of_an_answer_at_once_are_on_the_screen_at_once_and_in_order
    app = streaming((1..10_000).map { |number| "row #{number}\n" }.join)
    app.advance(0.02)
    rows = app.lines.filter_map { |line| line[/row (\d+)/, 1]&.to_i }

    assert_equal 10_000, rows.last, "lines were lost while catching up"
    assert_operator rows.size, :>, 5
    assert_equal (rows.first..10_000).to_a, rows
  end

  # ledger: REQ-FX-5 "따라잡는 중에 답변이 끝남"
  def test_an_answer_that_ends_while_it_is_still_appearing_is_shown_whole_at_once
    app = streaming(SENTENCE)
    app.advance(0.03)
    assert_operator shown_of(app, SENTENCE).size, :<, SENTENCE.size

    app.finish_answer("#{SENTENCE} kilo")
    app.advance(0.02)

    assert_equal "#{SENTENCE} kilo", shown_of(app, "#{SENTENCE} kilo")
  end

  # ledger: REQ-FX-5 "중간에 취소"
  def test_an_answer_cancelled_while_it_is_appearing_shows_all_that_arrived_and_no_more
    app = streaming(SENTENCE)
    app.advance(0.03)
    assert_operator shown_of(app, SENTENCE).size, :<, SENTENCE.size

    app.finish_answer(SENTENCE, stop: "aborted")
    app.advance(0.02)
    assert_equal SENTENCE, shown_of(app, SENTENCE)
    app.settle
    draws = app.draws
    app.advance(5.0)

    assert_equal draws, app.draws, "idle screen was redrawn"
    assert_equal 1, app.lines.grep(/alpha/).size
  end

  # ledger: REQ-FX-5 "답변이 끝난 뒤 300ms 안에 모두 표시"
  def test_all_of_an_answer_is_on_the_screen_within_300_ms_of_its_last_part
    words = SENTENCE.split
    app = streaming(words.first)
    (2..words.size).each do |count|
      app.advance(0.05)
      app.answer(words.take(count).join(" "))
    end
    assert_operator shown_of(app, SENTENCE).size, :<, SENTENCE.size
    app.advance(0.3)

    assert_equal SENTENCE, shown_of(app, SENTENCE)
  end

  def quit_screen(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # ledger: REQ-FX-6 "실행 중 강제 종료 신호를 받아도 표시를 지움"
  def test_a_forced_end_while_a_command_runs_clears_the_progress_and_gives_the_title_back
    { TERM: 143, HUP: 129 }.each do |signal, status|
      command = ["c1", "bash", { command: "echo $$ > pid; sleep 30" }]
      with_screen(calls(command), env: TerminalEnv::WINDOWS) do |screen, _server, project|
        ready(screen)
        ask(screen, "wait")
        allow_once(screen, command)
        command_started(File.join(project, "pid"))
        wait_for_progress(screen, TerminalEnv::WORKING)
        Process.kill(signal, screen.command_pid)

        assert_equal status, left(screen), signal.to_s
        assert_equal TerminalEnv::CLEAR, progress(screen).last, signal.to_s
        after = screen.output[screen.output.rindex(TerminalEnv::WORKING)..]
        assert_includes after, TerminalEnv::TAKEN_BACK, signal.to_s
      end
    end
  end

  # ledger: REQ-FX-6 "지원하지 않는 터미널에는 보내지 않음"
  def test_a_terminal_that_takes_no_progress_is_sent_none_during_a_turn
    with_screen(says("answered", pause: 0.1), env: TerminalEnv::PLAIN) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("esc to interrupt")
      answered(screen, "answered")
      quit_screen(screen)

      assert_empty progress(screen)
      assert_match(/\Atlruby - \h{8} - project\z/, titles(screen).first)
    end
  end

  # ledger: REQ-FX-6 "제목에 든 제어 문자를 제거"
  def test_control_characters_of_a_session_name_never_reach_the_terminal_in_its_title
    with_screen(args: ["--name", "a\e]52;c;Zm9v\a\nb"], env: TerminalEnv::WINDOWS) do |screen, _server|
      ready(screen)
      wait_for_title(screen, "tlruby - a ]52;c;Zm9v b - project")
      quit_screen(screen)

      refute_includes screen.output, "\e]52;"
    end
  end
end
