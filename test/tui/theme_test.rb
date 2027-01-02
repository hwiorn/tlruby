# frozen_string_literal: true

require "test_helper"
require "json"
require "tmpdir"
require "fileutils"
require_relative "../support/clocked_app"
require_relative "../support/status_scene"
require "tlruby/mods/status_area"
require_relative "../support/system_motion"
require_relative "../support/timing"
require_relative "../support/tui_session"

# What the theme tests share: colours, contrast and an app with a theme.
module ThemeScene
  NAMES = %w[system light dark].freeze
  # The levels of the colour cube of the 256 colours, as xterm has them.
  LEVELS = [0, 95, 135, 175, 215, 255].freeze
  WHITE = [255, 255, 255].freeze
  BLACK = [0, 0, 0].freeze
  # The rule over the input box is dim: these are its colour in each theme.
  RULE = { dark: "DarkGray", light: "241" }.freeze

  # The [red, green, blue] of +colour+, nil for one of the terminal's sixteen.
  def parts(colour)
    case colour
    when Array then colour
    when /\A#(\h\h)(\h\h)(\h\h)\z/ then $~.captures.map { _1.to_i(16) }
    when /\A\d+\z/ then indexed(Integer(colour))
    end
  end

  def indexed(number)
    return nil if number < 16
    return [8 + (10 * (number - 232))] * 3 if number >= 232

    cube = number - 16
    [LEVELS[cube / 36], LEVELS[(cube / 6) % 6], LEVELS[cube % 6]]
  end

  def luminance(rgb)
    red, green, blue = rgb.map do |part|
      share = part / 255.0
      share <= 0.04045 ? share / 12.92 : ((share + 0.055) / 1.055)**2.4
    end
    (0.2126 * red) + (0.7152 * green) + (0.0722 * blue)
  end

  def contrast(first, second)
    low, high = [luminance(first), luminance(second)].sort
    (high + 0.05) / (low + 0.05)
  end

  def choice(name = "system", file: nil, flag: false)
    TLRuby::TUI::Theme::Choice.new(name: name, file: file, flag: flag)
  end

  # An app with a theme, on a terminal whose background COLORFGBG tells.
  def themed(name = "system", fgbg: nil, file: nil, flag: false, env: {}, **size)
    env = { "COLORTERM" => "truecolor", "COLORFGBG" => fgbg }.merge(env).compact
    ClockedApp.new(env, theme: choice(name, file: file, flag: flag), **size)
  end

  def press(clocked, key, *modifiers)
    clocked.app.handle({ type: :key, key: key, modifiers: modifiers, kind: :press })
    clocked.draw
  end

  # What the command does once the line is sent; the line itself is typed in
  # the tests on a terminal.
  def theme_command(clocked, name = "")
    clocked.app.open_theme(name)
    clocked.draw
  end

  def said_by_the_user(clocked, text)
    message = TLRuby::LLM::UserMessage.new(content: text)
    clocked.app.receive(TLRuby::Agent::Event.new(type: "message_start", message: message))
  end

  # The colour of the rule over the input box.
  def rule(clocked)
    row = clocked.lines.index { _1.start_with?("───") }
    clocked.cell(0, row)[1]
  end

  # The first cells two screens differ in, as [row, column, one, the other].
  def differences(expected, actual)
    cells = expected.picture.zip(actual.picture).flat_map.with_index do |(one, other), y|
      one.zip(other).each_with_index.reject { |(a, b), _| a == b }.map { |(a, b), x| [y, x, a, b] }
    end
    cells.first(6)
  end

  def screen_text(clocked) = clocked.lines.join("\n")
end

class ThemeNameTest < Minitest::Test
  include ThemeScene

  # ledger: REQ-THEME-1 "설정이 없으면 system"
  def test_without_a_setting_the_theme_is_system
    assert_equal "system", TLRuby::TUI::Theme::Choice.new.name
    assert_equal "system", config_theme(nil).first
  end

  def test_the_names_of_the_setting_are_read_as_pi_writes_them
    assert_equal NAMES, NAMES.map { TLRuby::ThemeName.read(_1) }
    assert_equal "system", TLRuby::ThemeName.read("light/dark"), "a pair follows the terminal"
    assert_equal "system", TLRuby::ThemeName.read(" paper / ink ")
    ["", "purple", "Dark", "/dark", "a/b/c", 1, nil, ["dark"]].each do |other|
      assert_nil TLRuby::ThemeName.read(other), other.inspect
    end
  end

  # ledger: REQ-THEME-1 "모르는 이름"
  def test_an_unknown_name_is_warned_about_and_the_theme_is_system
    theme, notices = config_theme("purple")

    assert_equal "system", theme
    assert_includes notices.join("\n"), "theme must be system, light, dark"
  end

  def test_the_user_setting_is_read_and_a_project_cannot_set_it
    theme, notices = config_theme("light", project: "dark")

    assert_equal "light", theme
    assert_match(/ignored theme: a project's settings cannot set them/, notices.join("\n"))
  end

  private

  def config_theme(mine, project: nil)
    ScreenFolder.make do |base|
      home = File.join(base, "home")
      folder = File.join(home, ".tlruby", "agent")
      cwd = File.join(base, "project")
      write_settings(File.join(folder, "settings.json"), mine)
      write_settings(File.join(cwd, ".tlruby", "settings.json"), project)
      config = TLRuby::Config.load(home: home, cwd: cwd, env: {}, folder: folder)
      [config.theme, config.notices.map(&:to_s)]
    end
  end

  def write_settings(path, theme)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(theme ? { "theme" => theme } : {}))
  end
end

class ThemeColourTest < Minitest::Test
  include ThemeScene

  # The grounds each theme is judged on: black or white, and the grey of a
  # common terminal.
  PAGES = { dark: [BLACK, [0x1E, 0x1E, 0x1E]], light: [WHITE, [0xFA, 0xFA, 0xFA]] }.freeze
  # The part of a bar that is not filled and the stones are drawn, not read.
  DRAWN = %i[track bullet_done bullet_edited bullet_failed].freeze

  # ledger: REQ-THEME-1 "두 테마의 글자 대비가 4.5 대 1 이상"
  def test_every_role_reads_on_its_ground_in_both_themes
    PAGES.each_key do |ground|
      %i[truecolor indexed].each do |depth|
        set = TLRuby::TUI::Theme.of(ground, depth)
        refute_empty set.roles
        set.roles.except(*DRAWN).each { |role, style| assert_reads(ground, role, style) }
      end
    end
  end

  def test_the_colours_that_are_no_role_read_on_their_ground
    PAGES.each_key do |ground|
      TLRuby::TUI::Theme.text_colours(ground).merge(name: logo_name(ground)).each do |name, colours|
        refute_empty colours, name.to_s
        colours.product(PAGES.fetch(ground)).each do |colour, page|
          assert_operator contrast(colour, page), :>=, 4.5, "#{ground} #{name} #{colour} on #{page}"
        end
      end
      TLRuby::TUI::Theme.mark_colours(ground).product(PAGES.fetch(ground)).each do |colour, page|
        assert_operator contrast(colour, page), :>=, 3.0, "#{ground} stone #{colour} on #{page}"
      end
    end
  end

  # A bar is drawn, which 3 to 1 is asked of; the dark one is the drawing's.
  def test_the_shades_of_a_bar_stand_out_on_a_light_ground
    %i[truecolor indexed].each do |depth|
      (0..15).each do |at|
        colour = parts(TLRuby::TUI::Theme.of(:light, depth).fetch(:"ramp_#{at}_of_15").fg.to_s)
        PAGES[:light].each { assert_operator contrast(colour, _1), :>=, 3.0, "#{depth} #{at} #{colour}" }
      end
    end
  end

  def test_the_roles_of_the_ruby_are_every_plugin_s_to_name
    row = %i[body muted accent accent_strong ruby ruby_strong added removed warning warning_strong strong track
             ribbon_1 ribbon_4 alert ramp_0_of_15 ramp_9_of_9].map { ["x", _1] }

    assert_nil TLRuby::TUI::Runs.problem([row], 80, 1)
    [:ramp_16_of_15, :ramp_0_of_0, :ribbon_5, "ramp_1_of_2"].each do |other|
      refute_nil TLRuby::TUI::Runs.problem([[["x", other]]], 80, 1), other.inspect
    end
  end

  def test_the_word_on_a_flash_reads_on_its_colour
    PAGES.each_key do |ground|
      theme = TLRuby::TUI::Theme
      [theme::SUCCESS.fetch(ground), theme::WARNING.fetch(ground)].each do |colour|
        assert_operator contrast(theme::INK.fetch(ground), colour), :>=, 4.5, "#{ground} #{colour}"
      end
    end
  end

  def test_the_readable_palette_and_rendered_effect_steps_pass_on_all_reference_grounds
    assert_equal [parts("#000000"), parts("#1e1e1e")], PAGES.fetch(:dark)
    assert_equal [parts("#ffffff"), parts("#fafafa")], PAGES.fetch(:light)
    effects = TLRuby::TUI::Effects
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    live = effects.new(motion)
    PAGES.each_key do |ground|
      motion.background = ground
      %i[done failed].each do |state|
        [0.0, effects::FLASH_SECONDS / 2].each do |age|
          word = live.marker(state, at: age, began: nil, ended: 0.0).last
          assert_reads(ground, state, word.style)
        end
      end
      [0.0, effects::GLOW_SECONDS / 2].each do |age|
        assert_reads(ground, :glow, live.glow([[0.0, 1]], at: age).fetch(0).fetch(1))
      end
      wheel = live.instance_variable_get(:@wheel)
      assert_equal effects::WAVE.steps, wheel.size
      wheel.each { |style| assert_reads(ground, :wave, style) }
    end
  end

  def test_dark_status_words_shell_and_logo_keep_contrast_after_a_theme_switch
    screen = themed(fgbg: "0;15", rows: 45)
    screen.app.greet
    screen.start_tool
    screen.end_tool
    screen.settle
    screen.start_tool("2")
    screen.app.handle(type: :paste, text: "!!echo")
    %i[light dark light].each do |ground|
      screen.app.background(ground)
      screen.draw
      ["ran", "Shell, not sent to the model"].each do |word|
        _, ink, own = screen.cells_of(word == "ran" ? "◆ ran" : word).last
        pages = own.to_s.start_with?("#") ? [parts(own)] : PAGES.fetch(ground)
        pages.each { |page| assert_operator contrast(parts(ink), page), :>=, 4.5, word }
      end
      colours = screen.picture.flatten(1).map { parts(_1[1]) }.uniq
      logo_name(ground).each { |ink| assert_includes colours, ink }
    end
  end

  def test_the_name_of_the_logo_stays_wine_red_on_a_light_ground
    logo_name(:light).each do |red, green, blue|
      assert_operator red, :>, green * 3
      assert_operator red, :>, blue * 2
    end
  end

  def test_the_dark_theme_keeps_the_colours_it_had
    roles = TLRuby::TUI::Theme.of(:dark, :truecolor).roles
    had = { heading: "Yellow", bullet: "Cyan", code: "#D8CCD0", inline: "Cyan", output: "Gray", note: "Yellow",
            dim: "DarkGray", thinking: "DarkGray", error: "Red", selected: "Cyan", match: "Yellow",
            user_bar: "168", button: "DarkGray", copied: "Green" }

    assert_equal had, had.keys.to_h { [_1, roles.fetch(_1).fg.to_s] }
    assert_equal %w[#6E1D3A #EEB6CA], %i[user_dark user_light].map { roles.fetch(_1).bg.to_s }
    assert_equal %w[#FFF5F7 #240614], %i[user_dark user_light].map { roles.fetch(_1).fg.to_s }
    assert_equal [nil, nil], %i[tool_dark tool_light].map { roles.fetch(_1).bg }
    assert_equal %w[#561226 #6E1630 #A81E3C #661028], %i[bar marked current hint].map { roles.fetch(_1).bg.to_s }
  end

  # ledger: REQ-THEME-1 "16색 터미널"
  def test_on_sixteen_colours_the_light_theme_names_the_terminal_s_own
    set = TLRuby::TUI::Theme.of(:light, :basic)
    # White is read on the ground that the pills bring along.
    named = set.roles.reject { |role, _| role.start_with?("user_l", "user_d", "word_", "bullet_") }.values.map { _1.fg.to_s }

    refute named.any? { _1.match?(/\A(#|\d)/) }, named.inspect
    refute_includes named, "Yellow", "yellow is not read on white"
    refute_includes named, "White"
    assert_equal "Magenta", set.fetch(:heading).fg.to_s
    assert_equal :basic, TLRuby::TUI::Motion.new({ "TERM" => "xterm" }).depth
    assert_equal :indexed, TLRuby::TUI::Motion.new({ "TERM" => "xterm-256color" }).depth
  end

  private

  # The colours the name of the logo is drawn in on +ground+.
  def logo_name(ground)
    TLRuby::TUI::Theme::NAME_LEVELS.fetch(ground).map { TLRuby::TUI::Logo::RUBY.color(_1) }
  end

  def assert_reads(ground, role, style)
    front = style.fg&.to_s
    back = style.bg&.to_s
    return if front.nil? && back.nil?

    # The dark theme keeps the terminal's sixteen colours it always had.
    return if ground == :dark && front && !parts(front)

    refute front && !parts(front), "#{ground} #{role} names one of the terminal's sixteen: #{front}"
    # A mark of a call is a drawn sign, which 3 to 1 is asked of.
    least = role.start_with?("mark_") ? 3.0 : 4.5
    PAGES.fetch(ground).each do |page|
      # A role with a ground of its own carries its words there.
      shade = back ? parts(back) : page
      words = front ? parts(front) : [WHITE, BLACK].max_by { contrast(_1, shade) }
      assert_operator contrast(words, shade), :>=, least, "#{ground} #{role} on #{shade}"
    end
  end
end

class ThemeAppTest < Minitest::Test
  include ThemeScene
  include Timing

  HEADING = "# A title\n\n- one `inline` thing\n\n```ruby\nputs 1\n```\n"

  # A conversation with all that has a colour: banner, a question, an answer
  # with a heading and code, calls done, failed and running, and a notice.
  def scene(clocked)
    clocked.app.greet
    clocked.app.receive(TLRuby::Agent::Event.new(type: "message_start",
                                                 message: TLRuby::LLM::UserMessage.new(content: "a question")))
    clocked.start_answer
    clocked.finish_answer(HEADING)
    clocked.start_tool("1", "bash", { "command" => "ls" })
    clocked.end_tool("1", said: "a\nb")
    clocked.start_tool("2", "bash", { "command" => "false" })
    clocked.end_tool("2", failed: true, said: "no")
    clocked.app.notice("careful", :error)
    clocked.settle
    clocked.draw
    clocked
  end

  # ledger: REQ-THEME-1 "light"
  def test_light_stays_light_whatever_the_terminal_says
    clocked = scene(themed("light", fgbg: "15;0"))

    assert_equal RULE[:light], rule(clocked)
    assert_equal "94", clocked.cells_of("A title")[0][1]
    clocked.app.background(:dark)
    clocked.draw

    assert_equal RULE[:light], rule(clocked)
  end

  # ledger: REQ-THEME-1 "dark"
  def test_dark_stays_dark_whatever_the_terminal_says
    clocked = scene(themed("dark", fgbg: "0;15"))

    assert_equal RULE[:dark], rule(clocked)
    assert_equal "Yellow", clocked.cells_of("A title")[0][1]
    clocked.app.background(:light)
    clocked.draw

    assert_equal RULE[:dark], rule(clocked)
  end

  # ledger: REQ-THEME-1 "COLORFGBG만 있는 터미널"
  def test_colorfgbg_alone_tells_the_system_theme
    assert_equal RULE[:light], rule(scene(themed(fgbg: "0;15")))
    assert_equal RULE[:dark], rule(scene(themed(fgbg: "15;0")))
  end

  def test_with_nothing_known_the_terminal_s_own_colours_are_used
    clocked = scene(themed)

    assert_equal "DarkGray", rule(clocked)
    assert_equal "Yellow", clocked.cells_of("A title")[0][1]
    assert_includes screen_text(clocked), " a question"
  end

  # A band in either theme carries its harmonized foreground and background.
  def test_a_theme_against_the_terminal_colours_the_words_of_the_band
    light = scene(themed("light", fgbg: "15;0")).cells_of("a question")[0]
    dark = scene(themed("dark", fgbg: "0;15")).cells_of("a question")[0]
    agreeing = scene(themed("light", fgbg: "0;15")).cells_of("a question")[0]

    assert_equal %w[#240614 #EEB6CA], light[1..2]
    assert_equal %w[#FFF5F7 #6E1D3A], dark[1..2]
    assert_equal %w[#240614 #EEB6CA], agreeing[1..2]
  end

  def test_all_colours_change_together_and_look_as_one_born_in_that_theme
    born = scene(themed(fgbg: "0;15"))
    switched = scene(themed(fgbg: "15;0"))
    before = switched.lines

    switched.app.background(:light)
    switched.draw

    assert_equal before, switched.lines, "a row moved or changed its height"
    assert_empty differences(born, switched), "the theme did not follow the terminal"
  end

  def test_an_open_list_and_a_scrolled_view_keep_their_place
    # One after the other: the theme written by name is that of the app at hand.
    born, switched = ["0;15", "15;0"].map do |fgbg|
      clocked = scene(themed(fgbg: fgbg, rows: 14))
      press(clocked, :page_up)
      theme_command(clocked)
      clocked
    end
    before = switched.lines

    switched.app.background(:light)
    switched.draw

    assert_equal before, switched.lines
    assert_empty differences(born, switched)
  end

  def test_a_custom_stone_keeps_its_own_colours_and_the_default_follows
    stone = TLRuby::TUI::GemIcon::SMALL.with(colors: { done: [1, 2, 3], failed: [4, 5, 6] })
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor", "COLORFGBG" => "0;15" })
    own = TLRuby::TUI::Effects.new(motion, stone: stone)
    default = TLRuby::TUI::Effects.new(motion)
    mark = ->(effects) { effects.marker(:done, at: nil, began: nil, ended: nil).first.style.fg.to_s.downcase }

    assert_equal "#010203", mark.(own)
    assert_equal "#ffd8e4", mark.(default)
    motion.background = :dark
    assert_equal ["#010203", "#cc4a60"], [mark.(own), mark.(default)]
  end

  # The status area, a plugin, is coloured by the roles it names: it changes
  # with the theme in the frame that shows the change.
  def test_the_status_area_changes_with_the_theme_in_the_same_frame
    clocked, kernel = with_status_area(themed_app: ->(registry) { themed(fgbg: "15;0", registry: registry) })
    colours = -> { [clocked.cells_of("◆ claude")[0][1], clocked.cells_of("$0.42")[0][2]] }
    dark = %w[#D36275 #921230]
    light = %w[#A8243F #E8A0AC]
    assert_equal dark, colours.()

    clocked.app.background(:light, :reported)
    clocked.draw
    assert_equal light, colours.(), "the system's change did not reach the status area"

    theme_command(clocked)
    press(clocked, :down)
    press(clocked, :down)
    assert_equal dark, colours.(), "the preview did not reach the status area"
    press(clocked, :esc)
    assert_equal light, colours.()

    once, other = with_status_area(themed_app: ->(registry) { themed("light", fgbg: "15;0", flag: true, registry:) })
    assert_equal light, [once.cells_of("◆")[0][1], once.cells_of("$0.42")[0][2]], "--use-theme"
  ensure
    [kernel, other].compact.each { _1.unload("status-area") }
  end

  private

  # An app with the built-in status area loaded and a cost to show, drawn once.
  def with_status_area(themed_app:)
    kernel = TLRuby::Kernel.new
    clocked = themed_app.(kernel.registry)
    kernel.load(TLRuby::Mods::StatusArea.new(cwd: Dir.pwd, motion: clocked.motion, git: FakeGit.new,
                                             env: { "LANG" => "C.UTF-8" }))
    kernel.emit("status_values", { provider: "anthropic", cost: 0.42 })
    clocked.draw
    [clocked, kernel]
  end

  public

  # ledger: REQ-THEME-1 "테마를 바꾸는 데 100ms 이하이고 한 프레임이 16ms 이하"
  def test_ten_thousand_rows_change_their_theme_in_time
    times = scene_times("theme_change")

    assert_operator timing("a change of theme over 10,000 rows (CPU)", times.fetch("switches")).p95, :<=, 100
    assert_operator timing("a frame after it (CPU)", times.fetch("frames")).p95, :<=, 16
  end

  # ledger: REQ-THEME-1 "/status에 지금 테마와 알아낸 방법을 표시한다"
  def test_status_says_the_theme_and_how_it_was_learnt
    { themed => "Theme: system (terminal's own colours: the background is not known)",
      themed(fgbg: "0;15") => "Theme: system (light, from COLORFGBG)",
      themed("dark") => "Theme: dark (chosen)",
      themed("light", flag: true) => "Theme: light (from --use-theme)" }.each do |clocked, line|
      assert_equal line, clocked.app.theme_report
    end
    asked = themed
    asked.app.background(:dark)

    assert_equal "Theme: system (dark, from the terminal's background)", asked.app.theme_report
    asked.app.background(:light, :reported)
    assert_equal "Theme: system (light, as the terminal reports it)", asked.app.theme_report
  end
end

# /theme: the list, the preview and what is saved.
class ThemeCommandTest < Minitest::Test
  include ThemeScene

  KEPT = <<~JSON
    {
      "defaultModel": "claude-opus-5-5",
      "unknown": [1,  2],
      "motion": "subtle"
    }
  JSON

  def with_settings(content = KEPT)
    ScreenFolder.make do |folder|
      file = File.join(folder, "settings.json")
      File.write(file, content) if content
      yield file
    end
  end

  def open_list(clocked) = theme_command(clocked)

  # The names of the list, the chosen one with its arrow and the current one
  # with its mark, as they are shown.
  def listed(clocked) = clocked.lines.grep(/\A\s*(→ )?\s*(system|light|dark)\b/).map(&:rstrip)

  # ledger: REQ-THEME-2 "system, light, dark 고르기"
  def test_each_of_the_three_is_chosen_from_the_list_for_this_session
    with_settings(%({"theme": "dark"})) do |file|
      clocked = themed("dark", fgbg: "0;15", file: file)
      { "system" => [:up, :up], "light" => [:down], "dark" => [:down] }.each do |name, moves|
        open_list(clocked)
        moves.each { press(clocked, _1) }
        press(clocked, :enter)

        assert_equal "dark", JSON.parse(File.read(file))["theme"], "a theme for this session was saved"
        assert_equal RULE[name == "dark" ? :dark : :light], rule(clocked), name
      end
    end
  end

  # ledger: REQ-THEME-2 "system, light, dark 고르기"
  def test_the_list_previews_as_it_moves_and_enter_takes_it_for_this_session
    with_settings do |file|
      clocked = themed(fgbg: "15;0", file: file)
      open_list(clocked)
      assert_equal NAMES, listed(clocked).map { |row| row[/system|light|dark/] }, screen_text(clocked)
      press(clocked, :down)

      assert_equal RULE[:light], rule(clocked), "moving did not show the theme"
      assert_equal KEPT, File.read(file), "a preview was saved"
      press(clocked, :down)
      assert_equal RULE[:dark], rule(clocked)
      press(clocked, :up)
      press(clocked, :enter)

      assert_equal RULE[:light], rule(clocked)
      assert_equal KEPT, File.read(file)
      assert_includes screen_text(clocked), "Theme: light"
      assert_empty listed(clocked), "the list stayed open"
    end
  end

  # ledger: REQ-THEME-2 "/theme 뒤에 이름을 씀"
  def test_a_name_after_the_command_is_taken_at_once_and_saved_with_global
    with_settings(nil) do |file|
      clocked = themed(fgbg: "15;0", file: file)
      theme_command(clocked, "light")

      assert_equal RULE[:light], rule(clocked)
      refute_path_exists file
      theme_command(clocked, "global light")
      assert_equal({ "theme" => "light" }, JSON.parse(File.read(file)))
    end
  end

  # ledger: REQ-THEME-2 "모르는 이름을 씀"
  def test_an_unknown_name_after_the_command_changes_nothing
    with_settings do |file|
      clocked = themed(fgbg: "15;0", file: file)
      theme_command(clocked, "purple")

      assert_includes screen_text(clocked), %(Unknown theme "purple". Available themes: system, light, dark,)
      assert_equal RULE[:dark], rule(clocked)
      assert_equal KEPT, File.read(file)
    end
  end

  # ledger: REQ-THEME-2 "이미 쓰는 테마를 고름"
  def test_choosing_the_theme_in_use_keeps_it_and_the_rest_of_the_file
    with_settings(%({"theme": "dark", "other": true}\n)) do |file|
      clocked = themed("dark", file: file)
      open_list(clocked)
      press(clocked, :enter)

      assert_equal %({"theme": "dark", "other": true}\n), File.read(file)
      assert_equal RULE[:dark], rule(clocked)
      assert_includes screen_text(clocked), "Theme: dark"
    end
  end

  # ledger: REQ-THEME-2 "지금 쓰는 테마를 목록에 표시한다"
  def test_the_list_marks_the_theme_in_use_and_starts_on_it
    clocked = themed("dark")
    open_list(clocked)
    marked = listed(clocked).grep(/◆/)

    assert_equal 1, marked.size, screen_text(clocked)
    assert_match(/→.*dark/, marked.first)
  end

  # ledger: REQ-THEME-2 "미리 보다가 Esc"
  def test_escape_brings_back_exactly_what_was_shown_before
    with_settings do |file|
      clocked = themed(fgbg: "15;0", file: file)
      clocked.start_answer
      clocked.finish_answer(ThemeAppTest::HEADING)
      clocked.settle
      clocked.draw
      before = Struct.new(:picture).new(clocked.picture)
      open_list(clocked)
      press(clocked, :down)
      press(clocked, :esc)
      clocked.settle
      clocked.draw

      assert_empty differences(before, clocked)
      assert_equal KEPT, File.read(file)
    end
  end

  # ledger: REQ-THEME-2 "실행 중에 바꿈"
  def test_the_theme_is_chosen_while_an_answer_streams
    with_settings do |file|
      clocked = themed(fgbg: "15;0", file: file)
      clocked.start_answer
      clocked.answer("# Half a")
      open_list(clocked)
      press(clocked, :down)
      clocked.answer("# Half a title")
      press(clocked, :enter)
      clocked.finish_answer("# Half a title")
      clocked.settle
      clocked.draw

      assert_equal "94", clocked.cells_of("Half a title")[0][1]
      assert_equal KEPT, File.read(file)
    end
  end

  # ledger: REQ-THEME-2 "미리 보는 동안 시스템 테마가 바뀜"
  def test_the_terminal_changes_under_a_preview
    clocked = themed(fgbg: "15;0")
    open_list(clocked)
    press(clocked, :down)
    press(clocked, :down)
    clocked.app.background(:light, :reported)
    clocked.draw

    assert_equal RULE[:dark], rule(clocked), "the preview gave way"
    press(clocked, :esc)

    assert_equal RULE[:light], rule(clocked), "system did not take what the terminal says now"
  end

  # ledger: REQ-THEME-2 "--use-theme으로 켠 뒤 고름"
  def test_a_choice_after_use_theme_is_saved_and_shown
    with_settings do |file|
      clocked = themed("dark", file: file, flag: true)
      theme_command(clocked, "global light")

      assert_equal RULE[:light], rule(clocked)
      assert_equal "light", JSON.parse(File.read(file))["theme"]
      assert_equal "Theme: light (chosen)", clocked.app.theme_report
    end
  end

  # ledger: REQ-THEME-2 "설정 파일을 쓸 수 없음"
  def test_a_file_that_cannot_be_written_is_said_and_the_theme_kept_for_this_run
    with_settings do |file|
      File.chmod(0o400, file)
      clocked = themed(fgbg: "15;0", file: file, cols: 200)
      theme_command(clocked, "global light")

      assert_includes screen_text(clocked), "#{file} cannot be written (it is read-only)"
      assert_includes screen_text(clocked), "stays for this run"
      assert_equal RULE[:light], rule(clocked)
      assert_equal KEPT, File.read(file)
    end
  end

  def test_a_list_that_takes_the_place_of_the_theme_list_drops_the_preview
    clocked = themed(fgbg: "15;0")
    open_list(clocked)
    press(clocked, :down)
    other = TLRuby::TUI::Picker.new([TLRuby::TUI::Picker::Item.new(value: "yes", title: "yes")], heading: "another?")
    clocked.app.send(:choose, other) { nil }
    clocked.draw

    assert_equal RULE[:dark], rule(clocked)
  end

  def test_the_command_offers_the_names
    assert_equal TLRuby::ThemeName::ALL, TLRuby::TUI::Pickers.theme_items("dark").map(&:value)
  end
end

# On a terminal: the question, the reports of changes and late answers.
class ThemeTerminalTest < Minitest::Test
  include ThemeScene
  include SystemMotion
  include TUISession

  KEYBOARD = "\e[?0u"
  ATTRIBUTES = "\e[?62;22c"
  DARK = "\e]11;rgb:1e1e/1e1e/2e2e\a"
  LIGHT = "\e]11;rgb:fdfd/f6f6/e3e3\e\\"
  DARK_REPORT = "\e[?997;1n"
  LIGHT_REPORT = "\e[?997;2n"
  REPORTS_ON = "\e[?2031h"
  REPORTS_OFF = "\e[?2031l"
  # The palette numbers of the rule.
  RULES = { dark: 8, light: 241 }.freeze

  # A terminal that answers +colour+ and, with +report+, tells changes.
  def terminal(colour, report: nil)
    { "?u" => KEYBOARD, "c" => ATTRIBUTES, "11?" => colour, "996n" => report }.compact
  end

  def on(terminal, settings: nil, env: {}, args: [], replies: [], **options)
    ScreenFolder.make do |home|
      file = File.join(home, ".tlruby", "agent", "settings.json")
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, JSON.generate(settings)) if settings
      with_moving_terminal({ "COLORFGBG" => nil }.merge(env)) do |environment|
        with_screen(*replies, env: environment, home: home, args: args, terminal: terminal, **options) do |screen, *|
          ready(screen)
          yield screen, file
        end
      end
    end
  end

  def rule_of(screen)
    row = screen.lines.index { _1.start_with?("───") }
    row && screen.styled.fetch(row).first[1].fg
  end

  def themed_as(screen, ground, message = "the theme did not follow the terminal")
    screen.wait_until(message) { rule_of(screen) == RULES.fetch(ground) }
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # How often the terminal has been asked for its background colour.
  def questions(screen) = screen.output.scan("\e]11;?").size

  # ledger: REQ-THEME-1 "--use-theme으로 한 번만 바꿈"
  def test_use_theme_changes_one_run_and_writes_nothing
    on(terminal(DARK), settings: { "theme" => "dark" }, args: ["--use-theme", "light"]) do |screen, file|
      themed_as(screen, :light)
      ask(screen, "/status")
      screen.wait_for("Theme: light (from --use-theme)")
      quit(screen)

      assert_equal({ "theme" => "dark" }, JSON.parse(File.read(file)))
    end
  end

  # ledger: REQ-THEME-1 "배경을 알려 주지 않는 터미널"
  def test_a_terminal_that_tells_no_background_keeps_its_own_colours
    on(terminal(nil)) do |screen, _|
      themed_as(screen, :dark)
      ask(screen, "/status")
      screen.wait_for("the background is not known")

      refute_includes screen.output, REPORTS_ON
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "16색 터미널"
  def test_a_sixteen_colour_terminal_gets_no_colour_beyond_them
    on(terminal(LIGHT), env: { "COLORTERM" => nil, "TERM" => "xterm" }, replies: [says("# A title")]) do |screen, _|
      ask(screen, "go")
      screen.wait_for("A title")

      assert_equal 5, screen.styled.fetch(screen.row_of("A title"))[screen.lines[screen.row_of("A title")].index("A")][1].fg
      refute_includes screen.output, "\e[38;2;"
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "NO_COLOR"
  def test_no_color_shows_no_colour_in_any_theme
    on(terminal(DARK), env: { "NO_COLOR" => "1" }) do |screen, _|
      ask(screen, "/theme light")
      # The first Enter takes the suggested name, as with /thinking.
      screen.key(:enter)
      screen.wait_for("Theme: light")

      refute_match(/\e\[(?:\d+;)*(?:3[0-7]|4[0-7]|9[0-7]|38|48)[;m]/, screen.output)
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "쓰는 도중에 어두워짐"
  def test_the_system_theme_follows_the_terminal_while_it_is_used
    answers = terminal(LIGHT, report: LIGHT_REPORT)
    on(answers) do |screen, _|
      themed_as(screen, :light)
      screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
      screen.type("draft ")
      # Some terminals report a change when they only lose the focus: the colour
      # they answer with is believed, not the report.
      screen.type(DARK_REPORT)
      screen.wait_until("the colour was not asked for") { questions(screen) == 2 }
      screen.type("st")
      input_shows(screen, "draft st")
      assert_equal RULES[:light], rule_of(screen), "a report was believed against the colour"

      answers["11?"] = DARK
      screen.type("#{DARK_REPORT}ill kept")
      themed_as(screen, :dark)
      input_shows(screen, "draft still kept")
      assert_equal ["draft still kept"], screen.input_lines.map(&:strip)

      answers["11?"] = LIGHT
      screen.type(LIGHT_REPORT)
      themed_as(screen, :light)
      assert_equal 4, questions(screen)
      screen.key(:ctrl_c)
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "답변이 나오는 동안 바뀜"
  def test_the_terminal_changes_while_an_answer_streams
    answers = terminal(DARK, report: DARK_REPORT)
    on(answers, replies: [long_answer(60, pause: 0.05)]) do |screen, _|
      ask(screen, "go")
      screen.wait_for("word10")
      answers["11?"] = LIGHT
      screen.type(LIGHT_REPORT)

      themed_as(screen, :light)
      screen.wait_for("the-end")
      assert_equal [""], screen.input_lines.map(&:strip)
      quit(screen)
    end
  end

  def test_keys_that_come_with_a_report_reach_the_open_theme_list
    on(terminal(LIGHT, report: LIGHT_REPORT)) do |screen, file|
      themed_as(screen, :light)
      screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
      ask(screen, "/theme")
      screen.wait_for("one-light", "the list of themes never opened")
      # Down and Enter, in the same read as the report.
      screen.type("#{DARK_REPORT}\e[B\r")

      screen.wait_for("Theme: light")
      refute_path_exists file, "a theme for this session was saved"
      quit(screen)
    end
  end

  def test_quitting_right_after_a_report_loses_no_key_and_leaves_no_answer_behind
    on(terminal(LIGHT, report: LIGHT_REPORT)) do |screen, file|
      themed_as(screen, :light)
      screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
      # The first Enter takes the suggested name; Ctrl+D quits.
      screen.type("#{DARK_REPORT}/theme global dark\r\r\x04")

      assert_equal 0, left(screen)
      assert_equal({ "theme" => "dark" }, JSON.parse(File.read(file)))
      refute_match(/11;rgb|rgb:/, screen.text, "the answer reached the shell")
    end
  end

  def test_keys_that_quit_right_after_a_report_are_not_lost
    on(terminal(DARK, report: DARK_REPORT)) do |screen, _|
      screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
      screen.type("#{LIGHT_REPORT}\x03\x04")

      assert_equal 0, left(screen)
    end
  end

  # ledger: REQ-THEME-1 "일시 정지했다 돌아온 뒤 바뀌어 있음"
  def test_after_a_suspend_the_background_is_asked_again
    answers = terminal(DARK, report: DARK_REPORT)
    on(answers, shell: PTYScreen::JOB_SHELL) do |screen, _|
      themed_as(screen, :dark)
      screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
      screen.key(:ctrl_z)
      screen.wait_for("STOPPED")
      assert_operator screen.output.rindex(REPORTS_OFF).to_i, :>, screen.output.rindex(REPORTS_ON)
      answers.merge!("11?" => LIGHT, "996n" => LIGHT_REPORT)
      screen.type("\n")

      themed_as(screen, :light)
      screen.wait_until("changes were not asked for again") do
        screen.output.rindex(REPORTS_ON) > screen.output.rindex(REPORTS_OFF)
      end
      answers["11?"] = DARK
      screen.type("#{DARK_REPORT}kept")
      themed_as(screen, :dark)
      input_shows(screen, "kept")
      assert_equal 3, questions(screen)
      screen.key(:ctrl_c)
      screen.key(:ctrl_d)
      screen.wait_for("DONE")
    end
  end

  def test_changes_are_not_asked_for_while_the_external_editor_runs
    ScreenFolder.make do |dir|
      editor = File.join(dir, "editor")
      File.write(editor, "#!/bin/sh\nprintf EDITOR-RAN\n")
      File.chmod(0o755, editor)
      answers = terminal(DARK, report: DARK_REPORT)
      on(answers, env: { "VISUAL" => editor }) do |screen, _|
        screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
        screen.key(:ctrl_g)
        screen.wait_until("changes were not asked for again") do
          ran = screen.output.index("EDITOR-RAN") and screen.output.index(REPORTS_ON, ran)
        end
        before = screen.output[0...screen.output.index("EDITOR-RAN")]

        assert_operator before.rindex(REPORTS_OFF).to_i, :>, before.rindex(REPORTS_ON)
        answers["11?"] = LIGHT
        screen.type("#{LIGHT_REPORT}kept")
        themed_as(screen, :light)
        input_shows(screen, "kept")
        screen.key(:ctrl_c)
        quit(screen)
      end
    end
  end

  def test_the_cursor_is_shown_before_what_is_said_at_the_end
    on(terminal(DARK), replies: [says("answered")]) do |screen, _|
      ask(screen, "go")
      screen.wait_for("answered")
      # The list of themes draws no cursor, so it is hidden when the end comes.
      ask(screen, "/theme")
      screen.wait_for("one-light", "the list of themes never opened")
      screen.wait_until("the cursor stayed shown under the list") { !screen.cursor_visible? }
      Process.kill(:TERM, screen.command_pid)
      assert_equal 143, left(screen)

      said = screen.output.index("Resume this session with:")
      refute_nil said, screen.output[-600..].inspect
      before = screen.output[0...said]
      assert_operator before.rindex("\e[?25h").to_i, :>, before.rindex("\e[?25l").to_i
    end
  end

  # Stopped and continued from outside, as `kill -STOP` and `fg` do.
  def test_after_a_stop_from_outside_the_background_is_asked_again
    answers = terminal(DARK)
    on(answers) do |screen, _|
      themed_as(screen, :dark)
      pid = screen.command_pid
      Process.kill(:STOP, pid)
      answers["11?"] = LIGHT
      Process.kill(:CONT, pid)

      themed_as(screen, :light)
      assert_equal 2, screen.output.scan("\e]11;?").size
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "light로 정한 채 시스템이 어두워짐"
  def test_a_chosen_light_theme_stays_when_the_system_turns_dark
    answers = terminal(LIGHT, report: LIGHT_REPORT)
    on(answers, settings: { "theme" => "light" }) do |screen, _|
      themed_as(screen, :light)
      screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
      answers["11?"] = DARK
      screen.type("#{DARK_REPORT}typed")
      input_shows(screen, "typed")

      assert_equal RULES[:light], rule_of(screen)
      assert_equal ["typed"], screen.input_lines.map(&:strip)
      screen.key(:ctrl_c)
      ask(screen, "/status")
      screen.wait_for("Theme: light (chosen)")
      close_window(screen)
      # The report was taken in all the same: system shows it.
      ask(screen, "/theme system")
      screen.key(:enter)
      themed_as(screen, :dark)
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "끝낼 때 알림을 끔"
  def test_reports_of_changes_are_turned_off_at_the_end
    on(terminal(DARK, report: DARK_REPORT)) do |screen, _|
      screen.wait_until("changes were not asked for") { screen.output.include?(REPORTS_ON) }
      quit(screen)

      assert_operator screen.output.rindex(REPORTS_OFF).to_i, :>, screen.output.rindex(REPORTS_ON)
    end
  end

  # ledger: REQ-THEME-1 "테마 변화를 알려 주지 않는 터미널"
  def test_a_terminal_that_tells_no_changes_is_not_asked_to
    on(terminal(LIGHT)) do |screen, _|
      themed_as(screen, :light)
      screen.type("typed")
      input_shows(screen, "typed")

      refute_includes screen.output, REPORTS_ON
      # An answer no one here knows, here that the mode is unknown, takes no key.
      screen.type("\e[?2031;0$y kept")
      input_shows(screen, "typed kept")
      assert_equal 1, questions(screen)
      screen.key(:ctrl_c)
      quit(screen)
    end
  end

  def test_a_late_report_keeps_the_keys_and_tells_an_unknown_background
    on(terminal(nil)) do |screen, _|
      screen.type("#{LIGHT_REPORT}kept")

      themed_as(screen, :light)
      input_shows(screen, "kept")
      refute_includes screen.output, REPORTS_ON
      screen.key(:ctrl_c)
      quit(screen)
    end
  end

  def test_a_late_report_does_not_outweigh_the_late_colour
    on(terminal(nil)) do |screen, _|
      screen.type("#{LIGHT}#{DARK_REPORT}#{ATTRIBUTES}kept")

      input_shows(screen, "kept")
      themed_as(screen, :light)
      screen.key(:ctrl_c)
      ask(screen, "/status")
      screen.wait_for("Theme: system (light, from the terminal's background)")
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "늦게 오는 배경 답"
  def test_a_late_background_answer_is_taken_and_not_typed
    on(terminal(nil)) do |screen, _|
      screen.type("draft ")
      input_shows(screen, "draft")
      screen.type(LIGHT + ATTRIBUTES)

      themed_as(screen, :light)
      screen.type("kept")
      input_shows(screen, "kept")
      assert_equal ["draft kept"], screen.input_lines.map(&:strip)
      screen.key(:ctrl_c)
      quit(screen)
    end
  end

  # ledger: REQ-THEME-1 "색 답에 섞인 제어 문자가 입력으로 들어가지 않음"
  def test_control_characters_in_an_answer_are_no_key_presses
    on(terminal(nil)) do |screen, _|
      screen.type("draft ")
      input_shows(screen, "draft")
      screen.type("\e]11;rgb:fdfd/f6f6/e3e3\a\e]10;rgb:1e1e/1e1e/2e2e\e\\")
      screen.type("kept")

      input_shows(screen, "kept")
      assert_equal ["draft kept"], screen.input_lines.map(&:strip)
      assert screen.alternate?, "a control character ended the app"
      screen.key(:ctrl_c)
      quit(screen)
    end
  end

  def test_keys_that_only_start_like_an_answer_are_typed
    on(terminal(nil)) do |screen, _|
      screen.type("\e]12x")

      input_shows(screen, "12x")
      screen.key(:ctrl_c)
      quit(screen)
    end
  end
end
