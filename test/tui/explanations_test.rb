# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "support/clocked_app"
require "support/fake_host"
require "support/timing"
require "tlruby/skill_manager"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/pickers"
require "tlruby/tui/skills_window"

# Commands, templates and skills, and skills as the screen finds them, with a
# home of their own.
module ExplanationScene
  LONG = "Reads the change and says what is wrong with it, file by file, with the line numbers, " \
         "and then lists what was not checked so that nobody takes silence for approval. " \
         "It never edits a file and never commits anything on its own, and it stops to ask before " \
         "it runs a command that takes longer than a minute."

  Found = Struct.new(:templates, :skills) do
    def policy = nil
    def tasks = nil
    def children = nil
    def todo_panel? = false
    def project?(_path) = false
  end

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-explanations"))
    @home = File.join(@dir, "home")
    @cwd = File.join(@dir, "repo")
    FileUtils.mkdir_p(@cwd)
    open_screen
  end

  def teardown = FileUtils.remove_entry(@dir)

  def open_screen(cols: 80, rows: 30)
    @clocked = ClockedApp.new(cols: cols, rows: rows, home: @home)
    @app = @clocked.app
    @commands = @app.instance_variable_get(:@commands)
  end

  def agent = File.join(@home, ".tlruby", "agent")

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def template(name, text) = write(File.join(agent, "prompts", "#{name}.md"), text)

  def skill(name, description = "Does #{name}.", folder: File.join(agent, "skills"))
    front = description ? "description: #{description.dump}\n" : ""
    write(File.join(folder, name, "SKILL.md"), "---\nname: #{name}\n#{front}---\nSteps.\n")
  end

  def shipped = File.join(@dir, "shipped")

  # Lists the templates and skills of the folders on the screen.
  def offer
    templates = TLRuby::PromptTemplates.load(cwd: @cwd, trusted: false, agent_dir: agent)
    skills = TLRuby::Skills.load(home: @home, cwd: @cwd, trusted: false, agent_dir: agent, builtin: shipped)
    @app.instance_variable_set(:@live, Found.new(templates, skills))
    @app.send(:offer_resources)
  end

  def add(name, description) = @commands.add(name, description: description) { |_| nil }

  def press(key) = @app.handle({ type: :key, key: key, modifiers: [], kind: :press })

  def type(text) = text.each_char { |char| press(char) }

  def lines
    @clocked.draw
    @clocked.lines
  end

  def shown = lines.join("\n")

  # The row of the input box that holds what was typed.
  def input_row(typed)
    lines.index { |line| line.start_with?(typed) } || flunk("#{typed} is not in the box:\n#{shown}")
  end

  # The rows of the explanation whose last row says +place+: up to three rows of
  # description and that one.
  def explanation(place)
    rows = lines
    last = rows.index { |line| line.include?(place) && !line.start_with?("→ ") }
    flunk "no explanation with #{place.inspect}:\n#{rows.join("\n")}" unless last
    # A row of the list holds a name and its description apart; prose does not.
    above = rows[0...last].reverse.take_while do |line|
      line.start_with?("  ") && !line.strip.match?(/\S {2,}\S|\A\(\d+\/\d+\)/)
    end
    [*above.first(3).reverse, rows[last]].map(&:rstrip)
  end

  def width(line) = TLRuby::TUI::Cells.sum(line.grapheme_clusters)
end

class ExplanationListTest < Minitest::Test
  include ExplanationScene

  # ledger: REQ-TUI-16 input_classes "짧은 설명"
  def test_the_chosen_command_shows_its_description_and_what_it_is_under_the_list
    type("/statu")

    rows = lines
    list = rows.index { |line| line.start_with?("→ status") }

    assert list, shown
    assert_includes rows[list], "View session and runtime status"
    assert_equal "  View session and runtime status", rows[list + 1].rstrip
    assert_equal "  built-in · Usage: /status", rows[list + 2].rstrip
  end

  def test_a_description_the_row_cuts_is_told_under_the_list
    open_screen(cols: 50)
    type("/statu")

    assert_equal ["  View session and runtime status", "  built-in · Usage: /status"],
                 explanation("built-in · Usage: /status")
  end

  def test_the_width_of_the_moment_decides_whether_the_description_is_told_again
    add("zzhinted", "Reads the notes of a meeting and writes what was decided.")
    type("/zzhinted")

    assert_equal ["  Reads the notes of a meeting and writes what was decided.", "  from a mod · Usage: /zzhinted"],
                 explanation("from a mod · Usage: /zzhinted")
    @clocked.resize(50, 30)

    assert_equal ["  Reads the notes of a meeting and writes what was", "  decided.", "  from a mod · Usage: /zzhinted"],
                 explanation("from a mod · Usage: /zzhinted")
    @clocked.resize(80, 30)

    assert_equal ["  Reads the notes of a meeting and writes what was decided.", "  from a mod · Usage: /zzhinted"],
                 explanation("from a mod · Usage: /zzhinted")
  end

  # ledger: REQ-TUI-16 input_classes "세 줄이 넘는 설명"
  def test_a_description_of_more_than_three_rows_is_cut_with_a_mark
    add("zzlong", "word " * 100)
    type("/zzlong")

    rows = lines
    list = rows.index { |line| line.start_with?("→ zzlong") }
    under = rows[(list + 1)..].map(&:rstrip)
    place = under.index("  from a mod · Usage: /zzlong")

    assert_equal 3, place, shown
    assert under.first(3).all? { |line| line.start_with?("  word") }, shown
    assert under[2].end_with?("…"), shown
    refute under[1].end_with?("…"), shown
  end

  # ledger: REQ-TUI-16 input_classes "한글 설명"
  def test_a_korean_description_is_wrapped_by_the_cells_its_letters_take
    korean = "변경을 읽고 잘못된 곳을 파일마다 알려 주는 명령입니다. " * 12
    add("zzko", korean)
    type("/zzko")
    place = "  from a mod · Usage: /zzko"

    rows = lines
    last = rows.index { |line| line.rstrip == place }
    under = rows[(last - 3)...last]

    made = TLRuby::TUI::Explanation.rows(TLRuby::TUI::Explanation::About.new(text: korean, place: place), 80)

    assert made.all? { |row| width(row.map(&:first).join) <= 80 }, shown
    assert under[0].delete(" ").start_with?("변경을읽고"), shown
    assert under[2].rstrip.end_with?("…"), shown
  end

  def test_a_command_without_a_description_says_so
    add("zzbare", "")
    type("/zzbare")

    assert_equal "  No description.", explanation("from a mod · Usage: /zzbare").first
  end

  # ledger: REQ-TUI-16 input_classes "설명이 없는 템플릿"
  def test_a_template_without_a_description_shows_its_first_line_or_says_it_has_none
    template("zzfirst", "Say what the file does.\nThen stop.")
    template("zzempty", "")
    offer
    type("/zzfirst")

    assert_match(/→ zzfirst +.*Say what the file does\./, shown)
    assert_equal ["  Say what the file does.", "  prompt template · Usage: /zzfirst"],
                 explanation("prompt template · Usage: /zzfirst").map { |row| row[0, 35].rstrip }
    open_screen
    offer
    type("/zzempty")

    assert_equal "  No description.", explanation("prompt template · Usage: /zzempty").first
  end

  # ledger: REQ-TUI-16 state_order "목록에서 위아래로 움직임"
  def test_moving_through_the_list_keeps_the_box_where_it_is
    add("zzone", "Short.")
    add("zztwo", LONG)
    add("zzthree", "Also short.")
    type("/zz")
    row = input_row("/zz")

    assert_equal ["  Short.", "  from a mod · Usage: /zzone"], explanation("from a mod · Usage: /zzone")
    press(:down)

    assert_equal row, input_row("/zz")
    assert_includes explanation("from a mod · Usage: /zztwo").first, "Reads the change"
    press(:down)

    assert_equal row, input_row("/zz")
    assert_equal ["  Also short.", "  from a mod · Usage: /zzthree"], explanation("from a mod · Usage: /zzthree")
    press(:up)
    press(:up)

    assert_equal row, input_row("/zz")
  end

  # ledger: REQ-TUI-16 state_order "글자를 더 쳐서 목록이 줄어듦"
  def test_a_list_that_gets_shorter_keeps_the_box_where_it_is
    add("zzone", "Short.")
    add("zztwo", LONG)
    add("zzthree", "Also short.")
    type("/zz")
    row = input_row("/zz")
    type("o")

    assert_equal row, input_row("/zzo"), shown
    assert_equal ["  Short.", "  from a mod · Usage: /zzone"], explanation("from a mod · Usage: /zzone")
    press(:esc)

    refute_includes shown, "from a mod"
  end

  # ledger: REQ-TUI-16 state_order "좁은 창"
  def test_a_narrow_window_wraps_to_its_width
    open_screen(cols: 30)
    add("zznarrow", LONG)
    type("/zznarrow")

    rows = lines
    list = rows.index { |line| line.start_with?("→ zznarrow") }
    under = rows[(list + 1)..(list + 4)].map(&:rstrip)

    assert under.all? { |line| width(line) <= 30 }, shown
    assert under[2].end_with?("…"), shown
    assert under[3].start_with?("  from a mod · Usage: /zznarrow"[0, 20]), shown
  end

  # ledger: REQ-TUI-16 state_order "낮은 창"
  def test_a_low_window_keeps_the_list_and_leaves_the_explanation_out
    open_screen(rows: 12)
    6.times { |at| add("zz#{at}", LONG) }
    type("/zz")

    assert_includes shown, "→ zz0"
    assert_includes shown, "(1/6)"
    refute_includes shown, "from a mod"
  end

  # ledger: REQ-TUI-16 trust_boundary "설명 안의 제어 문자가 화면에서 실행되지 않음"
  def test_control_characters_of_a_description_are_taken_out_before_drawing
    hostile = "\e[31mred\e[0m \e]0;title\a\tand\r\nmore\u0007 \u009b2J"
    skill("zzhostile", hostile)
    # So narrow that the list shows no descriptions, and they stand under it.
    open_screen(cols: 40)
    offer
    type("/zzhostile")

    described = explanation("skill · Usage: /zzhostile").first

    assert_match(/\A  red +and +more/, described)
    refute_match(/[[:cntrl:]]/, lines.join)
    refute_includes shown, "title"
    made = TLRuby::TUI::Explanation.rows(TLRuby::TUI::Explanation::About.new(text: hostile, place: hostile), 80)

    refute_match(/[[:cntrl:]]|title/, made.map { |row| row.map(&:first).join }.join)
  end

  # ledger: REQ-TUI-16 cost "고른 것 하나의 설명만 줄바꿈함"
  def test_only_the_description_of_the_chosen_one_is_wrapped
    200.times { |at| add("zz#{at}", "mark#{at}x " * 100) }
    type("/zz")
    wrapped = wrapping do
      @clocked.draw
      press(:down)
      @clocked.draw
    end
    marks = wrapped.filter_map { |text| text[/mark\d+x/] }.uniq

    assert_equal %w[mark0x mark1x], marks
  end

  # ledger: REQ-TUI-16 observability "기본 명령인지 스킬인지 템플릿인지 보인다"
  def test_the_row_under_the_list_says_what_it_is_and_how_to_call_it
    open_screen(cols: 120)
    template("explain", "---\ndescription: Explains.\nargument-hint: <topic>\n---\nExplain $1.")
    template("deploy", "Deploy.")
    skill("notes")
    skill("deploy")
    skill("copy")
    skill("tidy", folder: shipped)
    offer

    {
      "/explain" => "prompt template · Usage: /explain <topic> · ~/.tlruby/agent/prompts/explain.md",
      "/notes" => "skill · Usage: /notes · ~/.tlruby/agent/skills/notes/SKILL.md",
      "/tidy" => "built-in skill · Usage: /tidy · #{shipped}/tidy/SKILL.md",
      "/copy" => "skill · Usage: /copy · replaces /tlruby:copy · ~/.tlruby/agent/skills/copy/SKILL.md",
      "/tlruby:copy" => "built-in · Usage: /tlruby:copy",
      "/skill:deploy" => "skill · Usage: /skill:deploy · ~/.tlruby/agent/skills/deploy/SKILL.md"
    }.each do |typed, place|
      type(typed)

      assert_equal "  #{place}"[0, 118].rstrip, explanation(place[0, 40]).last[0, 118], typed
      press(:esc)
      @app.instance_variable_get(:@editor).replace("")
    end
  end

  def test_a_list_of_values_has_no_explanation_under_it
    type("/theme ")

    assert_includes shown, "→ "
    refute_includes shown, "built-in ·"
  end

  private

  # The texts Cells.wrap was given while the block ran.
  def wrapping
    cells = TLRuby::TUI::Cells
    original = cells.method(:wrap)
    seen = [] #: Array[String]
    cells.singleton_class.define_method(:wrap) do |runs, wide, indent: 0|
      seen << runs.map(&:first).join
      original.call(runs, wide, indent: indent)
    end
    yield
    seen
  ensure
    cells.singleton_class.define_method(:wrap, original)
  end
end

class ExplanationTimeTest < Minitest::Test
  include Timing

  def test_a_move_through_long_descriptions_takes_at_most_16_ms
    script = File.expand_path("../support/explanation_times.rb", __dir__)
    # The child takes the picker from where this process took it.
    project_lib = $LOADED_FEATURES.grep(%r{/tlruby/tui/picker\.rb\z}).first.delete_suffix("/tlruby/tui/picker.rb")

    best = best_p95("a move and the rows with an explanation (CPU)") do
      output, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-I", project_lib,
                                       script)
      assert_predicate status, :success?, output
      JSON.parse(output.lines.last)
    end

    assert_operator best, :<=, 16.0
  end
end

class ExplanationValuesTest < Minitest::Test
  def setup
    @host = FakeHost.new
    @commands = TLRuby::TUI::Commands.new { |text, kind| @host.notice(text, kind) }
    TLRuby::TUI::BuiltinCommands.register(@commands, @host)
  end

  def test_no_command_is_registered_without_a_description
    commands = ClockedApp.new.app.instance_variable_get(:@commands)

    empty = commands.suggest("").select { |command| command.description.strip.empty? }

    assert_empty empty.map(&:name)
    assert_operator commands.names.size, :>, 10
  end

  def test_every_thinking_level_is_described_where_it_is_offered
    levels = TLRuby::LLM::Effort::LEVELS
    offered = TLRuby::TUI::Pickers.thinking(levels).items

    assert_equal levels, offered.map(&:value)
    assert offered.none? { |item| item.description.empty? || item.description.match?(/\d/) }
    assert offered.map(&:description).uniq.size == levels.size
    completed = @commands.arguments("thinking", "")

    refute_empty completed
    assert completed.all? { |item| item.description == offered.find { |one| one.value == item.value }&.description }
  end
end

class ExplanationSkillsWindowTest < Minitest::Test
  include ExplanationScene

  def window(width = 80, height = 20)
    manager = TLRuby::SkillManager.new(home: @home, cwd: @cwd, trusted: false, env: {}, agent_dir: agent,
                                       builtin: shipped)
    found = TLRuby::TUI::SkillsWindow.new(manager)
    found.resize(width, height)
    found
  end

  def text_of(window) = window.rows.map { |row| row.map(&:first).join.rstrip }

  def test_the_chosen_skill_shows_its_whole_description_and_its_place_under_the_list
    skill("notes", LONG)
    skill("other")

    rows = text_of(window)
    chosen = rows.index { |row| row.start_with?("→ ") }
    place = rows.index("  skill · ~/.tlruby/agent/skills/notes")

    assert_match(/notes .*Reads the change/, rows[chosen])
    refute_includes rows[chosen], "~/.tlruby"
    assert place, rows.join("\n")
    assert_match(/\A  Reads the change/, rows[place - 3])
    assert rows[place - 1].end_with?("…"), rows.join("\n")
  end

  def test_the_window_keeps_its_height_while_moving
    skill("alpha", "Short.")
    skill("beta", LONG)
    found = window
    height = found.rows.size

    found.perform("tui.select.down")

    assert_equal height, found.rows.size
    assert_includes text_of(found), "  skill · ~/.tlruby/agent/skills/beta"
    found.type("/")
    "alpha".each_char { |char| found.type(char) }

    assert_equal height, found.rows.size
  end

  # ledger: REQ-TUI-16 input_classes "설명이 없는 스킬"
  def test_a_skill_left_out_for_having_no_description_says_so
    skill("bare", nil)

    rows = text_of(window)

    assert_includes rows, "  Left out: description is required"
    assert_includes rows, "  left out · ~/.tlruby/agent/skills/bare/SKILL.md"
  end

  def test_a_low_window_keeps_the_list_and_leaves_the_explanation_out
    8.times { |at| skill("skill#{at}", LONG) }

    rows = text_of(window(80, 9))

    assert rows.any? { |row| row.start_with?("→ ") }, rows.join("\n")
    assert_operator rows.size, :<=, 9
    refute rows.any? { |row| row.start_with?("  skill · ") }, rows.join("\n")
  end
end
