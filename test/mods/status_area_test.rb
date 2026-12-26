# frozen_string_literal: true

require_relative "../test_helper"
require "ratatui"
require "tlruby"
require "tlruby/tools/pipeline"
require "tlruby/registrations"
require "tlruby/mods/status_area"
require "support/clocked_app"
require "support/status_scene"

class StatusAreaTest < Minitest::Test
  Usage = TLRuby::LLM::Usage
  GitState = TLRuby::GitState
  Area = TLRuby::Mods::StatusArea
  NOW = Time.utc(2026, 12, 25, 12, 0, 0)

  def setup
    @root = Dir.mktmpdir
    @clock = NOW
  end

  def teardown
    @scene&.kernel&.unload("status-area")
    FileUtils.remove_entry(@root)
  end

  # What the program knows of the terminal: by default 24 bit colour on a dark
  # background.
  def motion(env = { "COLORTERM" => "truecolor", "COLORFGBG" => "15;0" }) = TLRuby::TUI::Motion.new(env)

  def mod(git: FakeGit.new, motion: self.motion, env: { "LANG" => "ko_KR.UTF-8" }, **rest)
    Area.new(cwd: @root, git:, motion:, env:, clock: -> { @clock }, **rest)
  end

  # The mod on a terminal with this environment and a UTF-8 locale.
  def on(env) = mod(motion: motion(env), env: env.merge("LANG" => "ko_KR.UTF-8"))

  def scene(plugin = mod, *others) = @scene = StatusScene.new(plugin, *others, cwd: @root)

  def last_reply
    usage = Usage.new
    usage.input = 1_000
    usage.cache_read = 478_000
    usage.cache_write = 3_000
    usage.output = 1_000
    usage
  end

  def values(**over)
    { provider: "anthropic", context_tokens: 483_000, context_window: 1_000_000, last: last_reply, cost: 0.42 }
      .merge(over)
  end

  def headers(kind: "tokens", limit: 1000, remaining: 410, reset: NOW + 7980)
    { "anthropic-ratelimit-#{kind}-limit" => limit.to_s,
      "anthropic-ratelimit-#{kind}-remaining" => remaining.to_s,
      "anthropic-ratelimit-#{kind}-reset" => reset.iso8601 }
  end

  def later(made, seconds)
    @clock += seconds
    made.wait(seconds)
  end

  def filled(plugin = mod)
    made = scene(plugin)
    made.emit("status_values", values)
    made.emit("after_provider_response", { status: 200, headers: headers })
    made
  end

  # REQ-STATUS-1, what comes in

  def test_the_status_area_shows_model_branch_context_cache_and_cost
    text = filled.text

    assert_includes text, "◆ Opus 5.6 high"
    assert_includes text, "feature/stage1", "the branch is missing from the status area"
    assert_includes text, "⎇ feature/stage1 +23 −7"
    assert_includes text, "48% 483k/1.0M"
    assert_includes text, "━━━━━━━━╌╌╌╌╌╌╌╌ 48%"
    assert_includes text.lines.last, "$0.42"
    assert_includes text.lines.last, "cache 99%", "the cache share stands in the second row"
    refute_includes text, "↑1", "the built-in line is replaced"
  end

  def test_outside_a_repository_no_branch_is_shown
    git = GitState.new(@root, env: Repo.new(@root).env)
    made = scene(mod(git:))
    made.emit("status_values", values)
    text = made.settle(git)

    refute_includes text, "⎇"
    assert_includes text, "◆ Opus 5.6 high"
    assert_includes text, "48%"
    assert_empty made.problems
  end

  def test_a_detached_head_shows_the_commit
    repo = Repo.new(@root).start
    repo.git("checkout", "--quiet", "--detach")
    short = repo.git("rev-parse", "--short", "HEAD").strip
    git = GitState.new(repo.dir, env: repo.env)
    text = scene(mod(git:)).settle(git)

    assert_includes text, "⎇ #{short} (detached)"
  end

  def test_an_unknown_context_window_shows_tokens_without_a_bar
    made = scene
    made.emit("status_values", values(context_window: nil))
    text = made.text

    assert_includes text, "483k context"
    assert_includes text, "cache 99%"
    refute_match(/[━╌]/, text)
    refute_includes text, "48%"
  end

  def test_an_unknown_price_shows_no_cost
    made = scene
    made.emit("status_values", values(cost: nil))

    refute_includes made.text, "$"
    refute_includes made.text, "$"
  end

  def test_widths_40_80_and_120_drop_the_least_important_first
    made = filled
    wide, middle, narrow = [120, 80, 40].map { |width| made.lines(width:) }

    [[wide, 120], [middle, 80], [narrow, 40]].each do |rows, width|
      assert_equal 2, rows.size
      rows.each { |row| assert_operator Ratatui::Span.raw(row).width, :<=, width, row }
      assert_includes rows.first, "48%", "the context is the last to go"
    end
    assert_includes wide.last, "cache 99%"
    assert_includes narrow.last, "cache 99%"
    refute_includes made.lines(width: 30).last, "cache", "the cache share goes first"
    assert_includes middle.first, "483k/1.0M"
    assert_includes middle.first, "feature/stage1"
    assert_includes middle.first, "Opus 5.6 high"
    refute_includes narrow.first, "━━━━━━━━━━━", "the long bar is gone"
    refute_includes narrow.first, "+23"
    assert_includes narrow.last, "59%"
    short = made.lines(width: 16).last
    assert_includes short, "59%", "the fullest limit outlasts the cost"
    refute_includes short, "$"
    assert_empty made.problems
  end

  def test_every_width_from_1_to_140_fits
    made = scene(mod(profile: "일하는-프로파일"))
    made.emit("status_values", values(context_tokens: 960_000))
    made.emit("after_provider_response", { headers: headers(remaining: 1) })
    lead = [["◆ Running bash (esc to interrupt)", :text]]
    (1..140).each do |width|
      [made.rows(width:), made.rows(width:, lead:), made.rows(width:, height: 10, lead:)].each do |rows|
        rows.each { |row| assert_operator TLRuby::TUI::Runs.cells(row), :<=, width, "at #{width}" }
      end
    end

    assert_empty made.problems, "no row was ever too wide"
  end

  def test_the_words_of_what_runs_stay_at_the_left
    made = filled
    lead = [["⬥ ", :text], ["Running bash", :text], [" esc to interrupt", :dim]]
    first = made.lines(width: 80, lead:).first

    assert first.start_with?(" ⬥ Running bash esc to interrupt   "), first
    assert_includes first, "48%"
  end

  def test_a_low_screen_gets_one_row
    made = filled
    rows = made.lines(height: 12)

    assert_equal 1, rows.size
    assert_includes rows.first, "48%"
    assert_includes rows.first, "59%"
    assert_equal 2, made.lines(height: 40).size
  end

  def test_a_long_hangul_branch_name_is_cut_by_cells
    name = "기능/#{"한글" * 30}"
    made = filled(mod(git: FakeGit.new(GitState::Snapshot.new(branch: name, commit: nil, added: 1, removed: 0))))
    [120, 80, 40].each do |width|
      made.rows(width:).each { |row| assert_operator TLRuby::TUI::Runs.cells(row), :<=, width }
    end

    assert_match(%r{⎇ 기능/(한글)+한?…}, made.lines.first)
    assert_includes made.lines.first, "48%"
    assert_empty made.problems
  end

  def test_a_profile_other_than_the_default_is_named
    assert_includes filled(mod(profile: "work")).lines.first, "profile work"
    @scene.kernel.unload("status-area")
    refute_includes filled(mod(profile: "default")).text, "profile"
  end

  # The program leaves room for the profile beside the words of what runs.
  def test_the_profile_is_never_left_out
    made = filled(mod(profile: "work"))
    made.emit("status_values", values(context_tokens: 920_000))
    lead = [["⬥ Running bash (esc to interrupt)", :text]]

    (31..60).each do |width|
      assert_includes made.lines(width:).first, "profile work", "at #{width}"
    end
    assert_includes made.lines(width: 54, lead:).first, "profile work"
    # The words of what runs may take all but the profile and three cells.
    (31..60).each do |width|
      full = [["x" * (width - "profile work".size - 3), :text]]
      assert_includes made.lines(width:, lead: full).first, "profile work", "at #{width} with the room taken"
    end
  end

  # The program leaves the key that stops a run in the words of what runs, which
  # it gives to whoever draws the status row, or on a row of its own.
  def test_the_key_that_stops_a_run_is_seen_once_beside_the_profile_on_narrow_and_low_screens
    wait = TLRuby::Agent::Event.new(type: "limit_wait_start", resets_at: Time.now + (26 * 3600))
    retried = TLRuby::Agent::Event.new(type: "auto_retry_start", attempt: 3, max_attempts: 10, delay_ms: 24_000,
                                       error_message: "429 slow down")
    { "esc to stop waiting" => wait, "esc to cancel" => retried, "esc to interrupt" => nil }.each do |key, event|
      [40, 50, 80].product([24, 12]).each do |cols, rows|
        screen = run_under_the_mod(cols, rows, event)

        assert_equal 1, screen.scan(key).size, "#{cols}x#{rows}, #{key}:\n#{screen}"
        assert_includes screen, "profile work", "#{cols}x#{rows}, #{key}:\n#{screen}"
      end
    end
  end

  # The screen of an App with the mod and a profile, in a run: waiting as
  # +event+ says, or thinking without one.
  def run_under_the_mod(cols, rows, event)
    report = ->(_where, owner, text, *) { flunk "#{owner}: #{text}" }
    kernel = TLRuby::Kernel.new(warnings: StringIO.new, registry: TLRuby::Registry.new(report, clock: -> { 0.0 }))
    clocked = ClockedApp.new(cols:, rows:, profile: "work", registry: kernel.registry)
    kernel.load(mod(motion: clocked.motion, profile: "work"))
    kernel.emit("status_values", values(context_tokens: 920_000, limit_until: (event&.resets_at if waits?(event))))
    if event
      clocked.app.receive(event)
    else
      clocked.app.instance_variable_set(:@running, true)
      clocked.start_answer
    end
    clocked.settle
    kernel.unload("status-area")
    clocked.lines.join("\n")
  end

  # A machine so slow that every draw takes several times what a plugin may.
  def test_the_status_area_of_tlruby_is_not_lost_however_long_its_draws_take
    ticks = 0.0
    told = []
    report = ->(_where, owner, text, *) { told << "#{owner}: #{text}" }
    registry = TLRuby::Registry.new(report, clock: -> { ticks += 0.02 })
    kernel = TLRuby::Kernel.new(warnings: StringIO.new, registry: registry)
    clocked = ClockedApp.new(registry: kernel.registry)
    kernel.load(mod(motion: clocked.motion))
    5.times do
      clocked.draw
      clocked.advance(1.0)
    end

    assert_equal [true, []], [kernel.registry.parts.replaced?(:status_line), told]
    kernel.unload("status-area")
  end

  def waits?(event) = event&.type == "limit_wait_start"

  # An answer shown at an even pace takes many frames for one message.
  def test_a_paced_answer_draws_the_row_once_a_frame_and_the_second_only_when_something_changed
    kernel = TLRuby::Kernel.new(warnings: StringIO.new,
                                registry: TLRuby::Registry.new(->(*) {}, clock: -> { 0.0 }))
    clocked = ClockedApp.new(registry: kernel.registry)
    drawn = Hash.new(0)
    plugin = mod(motion: clocked.motion)
    plugin.define_singleton_method(:draw) do |given|
      drawn[:row] += 1
      super(given)
    end
    plugin.define_singleton_method(:below) do |view, width|
      drawn[:second] += 1
      super(view, width)
    end
    kernel.load(plugin)
    clocked.start_answer
    clocked.draw
    frames = clocked.draws
    rows, seconds_row = drawn.values_at(:row, :second)
    clocked.answer("word " * 300)
    clocked.advance(1.0)
    frames = clocked.draws - frames

    assert_operator frames, :>, 3, "the answer was not paced"
    assert_equal frames, drawn[:row] - rows
    assert_operator drawn[:second] - seconds_row, :<=, 1, "the second row was drawn though nothing of it changed"
    kernel.unload("status-area")
  end

  def test_the_model_is_shown_by_its_name_where_the_program_tells_it
    made = scene
    made.model = "claude-opus-4-5 · high"
    made.emit("status_values", values(model_name: "Claude Opus 4.5 (latest)"))

    assert_includes made.lines.first, "◆ Opus 4.5 high"
    made.emit("status_values", values(model_name: "GPT-5.6 Sol\e[31m"))
    assert_includes made.lines.first, "◆ GPT-5.6 Sol[31m high"
  end

  def test_unloading_the_mod_brings_the_plain_line_back_and_ends_its_reading
    git = FakeGit.new
    def git.close = @closed = true
    def git.closed = @closed
    made = filled(mod(git:))
    assert_equal 2, made.lines.size

    assert made.kernel.unload("status-area")
    assert_equal ["project  Opus 5.6 · high  ↑1 ↓2 $0.000"], made.lines.map(&:strip)
    assert git.closed
    assert_nil made.kernel.registry.parts.who.find { |_, plugin, _| plugin == "status-area" }
  end

  def test_the_program_marks_it_as_built_in_so_disabling_hooks_leaves_it_on
    made = filled
    made.kernel.registry.disable_plugin_hooks
    made.emit("status_values", values(cost: 1.5))

    assert_includes made.text, "$1.50"
  end

  def test_reduced_motion_changes_nothing_in_the_row_and_asks_for_no_more_frames
    env = { "COLORTERM" => "truecolor", "COLORFGBG" => "15;0" }
    still = TLRuby::TUI::Motion.new(env, strength: "off")
    calm = filled(mod(motion: still))
    drawn = calm.rows

    assert_operator calm.due - calm.now, :>=, 1.0
    @scene.kernel.unload("status-area")
    assert_equal filled.rows, drawn
  end

  def test_items_can_be_chosen_and_icons_replaced_by_words
    options, problems = Area.options({ "items" => %w[context limits], "look" => "words" })
    text = filled(mod(options:)).text

    assert_empty problems
    assert_includes text, "context "
    assert_includes text, "rate 59%, 2h 13m"
    refute_includes text, "Opus"
    refute_includes text, "feature/stage1"
    refute_includes text, "cache"
    refute_includes text, "$0.42"
    assert_predicate text, :ascii_only?, text
  end

  def test_words_name_every_item
    options, = Area.options({ "look" => "words" })
    text = filled(mod(profile: "work", options:)).text(width: 200)

    ["profile work", "model Opus 5.6 high", "branch feature/stage1 +23 -7", "context ", "cache 99%", "$0.42",
     "rate 59%"].each { |words| assert_includes text, words }
    assert_predicate text, :ascii_only?, text
  end

  def test_settings_that_are_wrong_are_reported_and_left_out
    options, problems = Area.options({ "enabled" => "no", "items" => ["context", "weather"], "look" => "nerd" })

    assert options.enabled
    assert_equal %i[context], options.items
    assert_nil options.look, "the locale decides"
    assert_equal 3, problems.size
    assert_equal [Area::DEFAULTS, []], Area.options(nil)
    assert_equal 1, Area.options("off").last.size
  end

  # REQ-STATUS-1, order of state

  def test_a_new_model_is_shown_on_the_next_frame
    made = filled
    made.text
    made.model = "Sonnet 5.6 · low"

    assert_includes made.text, "◆ Sonnet 5.6 low"
    refute_includes made.text, "Opus"
  end

  def test_another_session_replaces_every_number
    made = filled
    made.text
    made.emit("status_values", values(context_tokens: 0, last: nil, cost: 0.0))
    text = made.text

    assert_includes text, " 0% 0/1.0M"
    assert_includes text, "$0.00"
    refute_includes text, "483k"
    refute_includes text, "cache"
    refute_includes text, "0.42"
  end

  def test_the_context_shrinks_after_a_summary
    made = filled
    made.text
    made.emit("status_values", values(context_tokens: nil, last: nil))

    refute_match(/[━╌]/, made.text, "what a summary left is not known yet")
    made.emit("status_values", values(context_tokens: 30_000))
    assert_includes made.text, "3% 30k/1.0M"
  end

  def test_a_branch_switched_outside_shows_after_the_next_turn
    repo = Repo.new(@root).start
    git = GitState.new(repo.dir, env: repo.env)
    made = scene(mod(git:))
    assert_includes made.settle(git), "⎇ main"

    repo.git("switch", "--quiet", "-c", "other")
    assert_includes made.settle(git), "⎇ main", "nothing reads git while the screen is idle"
    made.running = true
    assert_includes made.settle(git), "⎇ other"
  end

  def test_git_is_read_again_after_a_turn_a_tool_that_wrote_and_a_return_from_suspend
    git = FakeGit.new
    made = scene(mod(git:))
    2.times { made.text }
    assert_equal 1, git.reads

    made.running = true
    made.text
    made.running = false
    made.turns = 1
    made.text
    assert_equal 3, git.reads

    finished = lambda do |name|
      call = TLRuby::LLM::ToolCall.new(id: "1", name:, arguments: {})
      TLRuby::Tools::Pipeline::Outcome.new(call:, result: TLRuby::Tools::Result.new([TLRuby::LLM::Text.new("ok")]))
    end
    made.kernel.registry.hooks.observers("tool_result").each { |hook| assert_nil hook.call(finished.call("read")) }
    made.tools = []
    made.text
    assert_equal 3, git.reads, "a tool that only reads changes nothing"

    made.emit("tool_result", finished.call("edit"))
    made.tools = ["edit"]
    made.text
    assert_equal 4, git.reads

    made.emit("status_values", values(screen_returns: 1))
    made.text
    assert_equal 5, git.reads, "the terminal came back from another program"
    made.emit("status_values", values(screen_returns: 1))
    made.text
    assert_equal 5, git.reads, "the same return is not read for twice"
  end

  def test_turned_off_by_a_setting_the_built_in_line_returns
    options, = Area.options({ "enabled" => false })
    git = FakeGit.new
    made = scene(mod(git:, options:))
    text = made.text

    assert_includes text, "project  Opus 5.6 · high  ↑1 ↓2 $0.000"
    assert_equal 1, made.lines.size
    refute_includes text, "feature/stage1"
    assert_equal 0, git.reads
    refute made.kernel.registry.parts.replaced?(:status_line)
  end

  class Other
    def name = "other"

    def apply(context)
      context.screen.replace(:status_line, version: 1, with: self)
      context.screen.place(:below_input) { [[["from another plugin", :text]]] }
    end

    def draw(_given) = TLRuby::TUI::Parts::Drawn.new(rows: [[["their line", :text]]], cursor: nil)
  end

  def test_another_plugin_that_replaces_the_line_wins
    made = scene(mod, Other.new)
    made.emit("status_values", values)
    lines = made.lines

    assert_equal "their line", lines.first
    assert_includes lines, "from another plugin"
    assert_includes lines.join, "$0.42", "the row of the mod's own place stays"
    assert_empty made.problems
  end

  # REQ-STATUS-1, what it depends on

  def test_without_git_the_rest_is_shown_quietly
    empty = File.join(@root, "nothing")
    FileUtils.mkdir_p(empty)
    git = GitState.new(@root, env: { "PATH" => empty })
    made = scene(mod(git:))
    made.emit("status_values", values)
    text = made.settle(git)

    refute_includes text, "⎇"
    assert_includes text, "48%"
    assert_empty made.problems
  end

  def test_without_git_the_branch_of_a_repository_is_still_shown_with_no_line_counts
    repo = Repo.new(@root).start
    empty = File.join(@root, "nothing")
    FileUtils.mkdir_p(empty)
    git = GitState.new(repo.dir, env: repo.env.merge("PATH" => empty))
    made = scene(mod(git:))
    made.emit("status_values", values)
    text = made.settle(git)

    assert_includes text, "⎇ main"
    refute_match(/[+−]\d/, text)
    assert_empty made.problems
  end

  def test_a_hung_git_is_killed_and_the_screen_goes_on
    pids = File.join(@root, "pids")
    bin = stub_git(@root, "echo $$ >> #{pids}\nexec sleep 30")
    git = GitState.new(@root, env: { "PATH" => "#{bin}:#{ENV.fetch("PATH")}" }, timeout: patient(0.3))
    made = scene(mod(git:))
    made.emit("status_values", values)
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_includes made.text, "48%"
    assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 0.2, "drawing waited for git")
    assert made.due, "a read under way asks to be looked at again"
    text = made.settle(git)

    refute_includes text, "⎇"
    File.readlines(pids).each { |pid| refute process_alive?(Integer(pid)), "git #{pid} was left running" }
    assert_empty made.problems
  end

  def test_a_raising_mod_gives_the_built_in_line_back
    broken = Object.new
    def broken.snapshot = raise("boom")
    def broken.refresh = nil
    def broken.busy? = false
    def broken.close = nil
    made = scene(mod(git: broken))
    made.emit("status_values", values)

    2.times do
      assert_equal ["project  Opus 5.6 · high  ↑1 ↓2 $0.000"], made.lines.map(&:strip)
    end
    assert_equal 1, made.log.string.scan("boom").size, made.log.string
  end

  def test_an_event_that_breaks_the_mod_does_not_reach_the_program
    made = scene
    made.emit("status_values", :not_a_hash)

    assert_equal ["project  Opus 5.6 · high  ↑1 ↓2 $0.000"], made.lines.map(&:strip)
    assert_includes made.log.string, "status-area"
  end

  def test_a_raising_place_stops_the_replaced_line_too
    broken = FakeGit.new
    def broken.busy? = raise("late boom")
    made = scene(mod(git: broken))
    made.lines

    assert_equal ["project  Opus 5.6 · high  ↑1 ↓2 $0.000"], made.lines.map(&:strip)
    assert_equal 1, made.log.string.scan("late boom").size, made.log.string
  end

  # REQ-STATUS-1, what cannot be trusted

  def test_control_characters_in_a_branch_name_never_reach_the_screen
    repo = Repo.new(@root).start
    File.binwrite(File.join(repo.dir, ".git", "HEAD"), "ref: refs/heads/a\e[31mb\u202Ec\n")
    git = GitState.new(repo.dir, env: repo.env)
    hostile = FakeGit.new(GitState::Snapshot.new(branch: "a\e]0;title\a\nb\u202Ec\u009Bm", commit: nil, added: 0,
                                                 removed: 0))
    [scene(mod(git:)).settle(git), StatusScene.new(mod(git: hostile)).text,
     StatusScene.new(mod(profile: "w\e[2J\nx")).text].each do |text|
      refute_match(/[\p{Cc}&&[^\n]]|\p{Bidi_Control}/, text)
    end
    assert_equal StatusScene.new(mod).lines.size, StatusScene.new(mod(git: hostile)).lines.size,
                 "no row was added by a line break"
  end

  def test_the_repository_configuration_runs_no_command
    repo = Repo.new(@root).start("a.txt" => "one\n", ".gitattributes" => "a.txt diff=trap filter=trap\n")
    marks = File.join(@root, "marks")
    FileUtils.mkdir_p(marks)
    trap = ->(name) { "sh -c 'touch #{marks}/#{name}; cat' --" }
    { "core.fsmonitor" => trap.call("fsmonitor"), "core.pager" => trap.call("pager"),
      "pager.diff" => trap.call("pagerdiff"), "diff.external" => trap.call("external"),
      "diff.trap.textconv" => trap.call("textconv"),
      "diff.trap.command" => trap.call("command"), "filter.trap.clean" => trap.call("clean"),
      "filter.trap.smudge" => trap.call("smudge"), "filter.trap.process" => trap.call("process"),
      "filter.trap.required" => "true", "alias.diff" => "!touch #{marks}/alias",
      "alias.symbolic-ref" => "!touch #{marks}/alias2", "core.hooksPath" => File.join(repo.dir, "hooks") }
      .each { |key, value| repo.git("config", key, value) }
    FileUtils.mkdir_p(File.join(repo.dir, "hooks"))
    hook = File.join(repo.dir, "hooks", "post-index-change")
    File.write(hook, "#!/bin/sh\ntouch #{marks}/hook\n")
    File.chmod(0o755, hook)
    repo.write("a.txt", "one\nmore\n")

    snapshot = GitState.new(repo.dir, env: repo.env).read

    assert_empty Dir.children(marks), "the repository ran a command"
    assert_equal ["main", 1], [snapshot.branch, snapshot.added]
    control = Repo.new(@root)
    Open3.capture2e(control.env, "git", "diff", "HEAD", chdir: repo.dir, unsetenv_others: true)
    refute_empty Dir.children(marks), "the traps are armed: a plain git diff springs them"
  end

  def test_a_filter_that_cannot_be_switched_off_means_no_line_counts
    repo = Repo.new(@root).start("a.txt" => "one\n", ".gitattributes" => "a.txt filter=a=b\n")
    mark = File.join(@root, "ran")
    repo.git("config", "filter.a=b.clean", "sh -c 'touch #{mark}; cat'")
    repo.write("a.txt", "one\nmore\n")

    snapshot = GitState.new(repo.dir, env: repo.env).read

    refute_path_exists mark
    assert_equal ["main", nil, nil], [snapshot.branch, snapshot.added, snapshot.removed]
    Open3.capture2e(repo.env, "git", "diff", "HEAD", chdir: repo.dir, unsetenv_others: true)
    assert_path_exists mark, "the trap is armed"
  end

  def test_a_missing_promised_object_is_not_fetched
    repo = Repo.new(@root).start
    blob = repo.git("rev-parse", "HEAD:a.txt").strip
    mark = File.join(@root, "fetched")
    { "core.repositoryformatversion" => "1", "extensions.partialclone" => "origin",
      "remote.origin.url" => "ext::touch #{mark}","remote.origin.promisor" => "true",
      "protocol.ext.allow" => "always" }.each { |key, value| repo.git("config", key, value) }
    FileUtils.rm_f(File.join(repo.dir, ".git", "objects", blob[0, 2], blob[2..]))
    repo.write("a.txt", "changed\n")

    GitState.new(repo.dir, env: repo.env).read

    refute_path_exists mark
    Open3.capture2e(repo.env, "git", "diff", "HEAD", chdir: repo.dir, unsetenv_others: true)
    assert_path_exists mark, "the trap is armed"
  end

  # REQ-STATUS-1, cost

  def test_git_is_read_apart_from_the_screen_and_a_frame_takes_under_16ms
    scene_file = File.expand_path("../support/status_frame.rb", __dir__)
    out, status = Open3.capture2e(RbConfig.ruby, scene_file)
    puts out

    assert_predicate status, :success?, out
    best = out[/lowest p95 CPU ([0-9.]+) ms/, 1]
    assert best, out
    assert_time(Float(best), :<, 16.0, out)
  end

  def test_an_idle_screen_does_not_run_git_again
    calls = File.join(@root, "calls")
    real = ENV.fetch("PATH").split(":").map { File.join(_1, "git") }.find { File.executable?(_1) }
    repo = Repo.new(@root).start
    bin = stub_git(@root, "echo \"$@\" >> #{calls}\nexec #{real} \"$@\"")
    git = GitState.new(repo.dir, env: repo.env.merge("PATH" => "#{bin}:#{ENV.fetch("PATH")}"))
    made = scene(mod(git:))
    made.settle(git)
    after_first = File.readlines(calls).size
    100.times { made.text }
    sleep 0.1

    assert_operator after_first, :>, 0
    assert_equal after_first, File.readlines(calls).size
    assert_nil made.due, "nothing asks for another frame"
  end

  # REQ-STATUS-1, what is told

  def test_a_nearly_full_context_is_said_in_colour_and_words
    made = scene
    made.emit("status_values", values(context_tokens: 790_000))
    refute_includes made.text, "full"
    assert_equal "#660820", look(made, "━").fg.to_s

    made.emit("status_values", values(context_tokens: 920_000))
    assert_includes made.text, "92% 920k/1.0M nearly full"
    assert_equal "#E8A848", look(made, "nearly full").fg.to_s
    assert_equal "#E8A848", look(made, "━").fg.to_s
    assert_equal "#E8A848", look(made, "92%").fg.to_s
    assert_includes made.text(width: 20), "nearly full", "the warning outlasts the rest"
  end

  # REQ-STATUS-2

  def test_anthropic_rate_limit_headers_show_the_share_used_and_the_time_left
    made = scene
    made.emit("status_values", values)
    all = headers(kind: "requests", limit: 50, remaining: 49, reset: NOW + 30)
      .merge(headers(kind: "tokens", limit: 1000, remaining: 410, reset: NOW + 7980))
      .merge(headers(kind: "input-tokens", limit: 100, remaining: 90, reset: NOW + 60))
      .merge(headers(kind: "output-tokens", limit: 100, remaining: 80, reset: NOW + 60))
    made.emit("after_provider_response", { status: 200, headers: all })
    text = made.text

    assert_includes text, "rate 59% · 2h 13m", "the fullest of the four"
    assert_equal 1, text.scan("rate").size
    later(made, 4380)
    assert_includes made.text, "rate 59% · 1h 0m"
    later(made, 2340)
    assert_includes made.text, "rate 59% · 0h 21m", "as the drawing writes less than an hour"
    later(made, 1230)
    assert_includes made.text, "rate 59% · 30s"
  end

  def test_the_time_left_is_counted_down_without_another_answer
    made = filled
    made.text

    assert made.due, "a row with a time on it asks to be drawn again"
    later(made, 30)
    made.emit("after_provider_response", { headers: headers(reset: @clock + (6 * 86_400) + (21 * 3600)) })
    assert_includes made.text, "· 6d 21h"
  end

  def test_several_windows_are_each_shown
    windows = [TLRuby::LLM::Window.new(name: "5h", used: 0.59, resets_at: NOW + 7980),
               TLRuby::LLM::Window.new(name: "7d", used: 0.08, resets_at: NOW + 594_000)]
    row = Area::Rows.fit([], %i[limits], facts(windows:), 80, coloured: true, words: false)

    assert_equal "  5h 59% · 2h 13m  7d 8% · 6d 21h ", row.map(&:first).join
  end

  def facts(**over)
    Area::Rows::Facts.new(**{ profile: nil, model: "m", branch: nil, context_tokens: nil, context_window: nil,
                              cache_hit: nil, cost: nil, windows: [], now: NOW }.merge(over))
  end

  def test_waiting_for_a_usage_limit_is_shown
    made = filled
    made.emit("status_values", values(limit_until: NOW + 3600))
    text = made.text

    assert_includes text, "usage 100% · 1h 0m used up"
    assert_equal ["#261004", "#E8A848"], [look(made, "used up").fg.to_s, look(made, "used up").bg.to_s]
    made.emit("status_values", values(limit_until: nil))
    refute_includes made.text, "used up"
  end

  def test_a_provider_without_limits_leaves_no_place_for_them
    made = scene
    made.emit("status_values", values(provider: "openai"))
    made.emit("after_provider_response", { status: 200, headers: { "content-type" => "text/event-stream" } })

    assert_equal "  $0.42  cache 99% ", made.lines.last
    made.emit("status_values", values(provider: "openai", cost: nil, last: nil))
    assert_equal ["", " "], [made.lines.last.strip, made.lines.last], "nothing is said, and the box does not move"
  end

  def test_with_no_item_of_the_second_row_chosen_there_is_none
    options, = Area.options({ "items" => %w[model context] })
    made = filled(mod(options:))

    assert_equal 1, made.lines.size
  end

  def test_a_limit_vanishes_once_its_reset_has_passed
    made = filled
    assert_includes made.text, "59%"
    later(made, 7981)

    refute_includes made.text, "59%"
    refute_match(LIMIT, made.text)
  end

  def test_another_provider_drops_the_old_limits
    made = filled
    made.emit("status_values", values(limit_until: NOW + 3600))
    made.emit("status_values", values(provider: "openai"))

    refute_match(LIMIT, made.text)
    made.emit("status_values", values(provider: "openai"))
    refute_match(LIMIT, made.text)
  end

  def test_missing_and_broken_headers_are_ignored
    broken = [headers.except("anthropic-ratelimit-tokens-reset"), headers(limit: 0, remaining: 0),
              headers(remaining: 2000), headers(remaining: -1), headers(limit: "many"),
              headers.merge("anthropic-ratelimit-tokens-reset" => "soon"),
              headers.merge("anthropic-ratelimit-tokens-reset" => "2026-13-45T99:00:00Z"), {}]
    broken.each do |given|
      made = StatusScene.new(mod)
      made.emit("status_values", values)
      made.emit("after_provider_response", { status: 200, headers: given })

      refute_match(LIMIT, made.text, given.inspect)
      assert_empty made.problems
    end
    made = scene
    made.emit("after_provider_response", { status: 200 })
    made.emit("after_provider_response", { status: 200, headers: nil })
    refute_match(LIMIT, made.text)
    assert_empty made.problems
  end

  def test_control_characters_and_absurd_values_in_headers_are_ignored
    hostile = [headers(limit: "1\e[31m000"), headers(remaining: "4\n10"), headers(limit: "9" * 4000, remaining: "1"),
               headers(reset: NOW + (400 * 86_400)), headers.merge("anthropic-ratelimit-tokens-reset" => "\e]0;x\a"),
               headers.merge("anthropic-ratelimit-tokens-reset" => "#{(NOW + 60).iso8601}#{"0" * 100_000}"),
               headers.merge("anthropic-ratelimit-tokens-limit" => ["1000"]),
               headers.merge("anthropic-ratelimit-tokens-limit" => "\xff".b)]
    hostile.each do |given|
      made = StatusScene.new(mod)
      made.emit("after_provider_response", { headers: given })

      refute_match(LIMIT, made.text)
      assert_empty made.problems
    end
  end

  def test_a_limit_running_low_is_said_in_colour_and_words
    made = scene
    made.emit("after_provider_response", { headers: headers(remaining: 210) })
    refute_includes made.text, "nearly"
    assert_equal "#921230", look(made, "79%").bg.to_s, "no amber yet"

    made.emit("after_provider_response", { headers: headers(remaining: 80) })
    assert_includes made.text, "nearly used up"
    assert_equal ["#261004", "#E8A848"],
                 [look(made, "nearly used up").fg.to_s, look(made, "nearly used up").bg.to_s]
    assert_includes made.text, "92%"
    assert_includes made.text(width: 30), "nearly used up"
  end

  # A limit as a row shows it.
  LIMIT = /(?:rate|usage) \d+%/

  # The look

  RATE = TLRuby::LLM::Window
  SIDE = %i[profile model branch context].freeze
  RIBBON = %i[cost limits cache].freeze

  def fit(items, facts = drawn_facts, width: 120, lead: [], ground: :dark, depth: :truecolor, words: false)
    styled(Area::Rows.fit(lead, items, facts, width, coloured: depth != :basic, words:), ground, depth)
  end

  # +row+ as the theme of +ground+ colours it: each role by its style.
  def styled(row, ground, depth)
    set = TLRuby::TUI::Theme.of(ground, depth)
    row.map { |text, style| [text, style.is_a?(Ratatui::Style) ? style : set.fetch(style)] }
  end

  # How the first run of the mod's rows that holds +part+ is drawn.
  def look(made, part, ground: :dark, depth: :truecolor)
    TLRuby::TUI::Theme.of(ground, depth).fetch(made.style(part))
  end

  # Each cell of +row+ as [symbol, fg or nil, bg or nil], read back from what
  # ratatui painted.
  def cells(row)
    width = [TLRuby::TUI::Runs.cells(row), 1].max
    terminal = Ratatui::Terminal.test(width, 1)
    terminal.draw { |frame| frame.render_widget(TLRuby::TUI::Runs.line(row), frame.area) }
    hidden = 0
    wide = [] #: Array[[String, String?, String?]]
    Array.new(width) do |x|
      cell = terminal.cell(x, 0)
      if hidden.positive?
        hidden -= 1
        next ["", *wide.drop(1)]
      end

      hidden = Ratatui::Span.raw(cell.symbol).width - 1
      wide = [cell.symbol, *[cell.style.fg, cell.style.bg].map { _1.to_s unless _1.to_s == "Reset" }]
    end
  end

  # The pieces of a row that say something, as [text, fg, bg].
  def painted(row)
    cells(row).chunk_while { |one, two| one.drop(1) == two.drop(1) }.filter_map do |chunk|
      text = chunk.map(&:first).join
      [text, chunk.first[1], chunk.first[2]] unless text.strip.empty? && !chunk.first[2]
    end
  end

  # The drawing the user agreed to, and the program's copy of it.
  DRAWING = File.expand_path("../fixtures/status-mixed.rb", __dir__)
  # Two colours of the drawing are a little lighter in the program, so that the
  # text reads at 4.5 to 1 on a dark grey too.
  LIGHTENED = { "#CC4A60" => "#D36275", "#8A8084" => "#8D8387" }.freeze
  # What a colour of the drawing is on a light background: in the text, and on
  # the blocks of the ribbon.
  ON_LIGHT = { "#F8B8C0" => "#8A1030", "#CC4A60" => "#A8243F", "#8A8084" => "#625559", "#D8CCD0" => "#2A1A1E",
               "#6CB88C" => "#005F3A", "#E8A848" => "#875000", "#4A4044" => "#D8CCD0" }.freeze
  BLOCKS_ON_LIGHT = { "#921230" => "#E8A0AC", "#660820" => "#F0BCC4", "#3E0414" => "#F6D4DA",
                      "#260410" => "#FBE8EB", "#E8A848" => "#875000" }.freeze
  LIGHT_BAR = [[0x66, 0x08, 0x20], [0x92, 0x12, 0x30], [0xB8, 0x34, 0x50], [0xCC, 0x4A, 0x60]].freeze

  def drawn_facts(**over)
    facts(model: "Opus 5.6 · high", branch: GitState::Snapshot.new(branch: "feature/stage1", commit: nil, added: 23,
                                                                  removed: 7),
          context_tokens: 483_000, context_window: 1_000_000, cache_hit: 0.99, cost: 0.42,
          windows: [RATE.new(name: "5h", used: 0.59, resets_at: NOW + 7980),
                    RATE.new(name: "7d", used: 0.08, resets_at: NOW + 594_000)], **over)
  end

  def low_facts
    drawn_facts(context_tokens: 921_000, cost: 3.10,
                windows: [RATE.new(name: "5h", used: 0.92, resets_at: NOW + 1260),
                          RATE.new(name: "7d", used: 0.61, resets_at: NOW + 187_200)])
  end

  def key_facts = drawn_facts(context_tokens: 24_000, context_window: 200_000, cache_hit: 0.87, cost: 0.08,
                              windows: [])

  # The drawing's own methods, without what it prints when it is run.
  def drawing
    @drawing ||= Module.new.tap do |made|
      made.extend(made)
      capture_io { made.module_eval(File.read(DRAWING), DRAWING) }
    end
  end

  def drawn_first(share, tokens, **) = inked(drawing.first(share, tokens, **))

  def drawn_ribbon(*texts) = inked(drawing.ribbon(*texts.map { |text, low| [text, low] }))

  # A cell as [character, foreground, background, bold]; on a blank with no
  # background neither colour of text nor weight can be seen.
  def inked_cell(char, fg, bg, bold) = char == " " && !bg ? [char, nil, nil, false] : [char, fg, bg, bold]

  # A line with the terminal's own colour codes, as cells.
  def inked(line)
    fg = bg = nil
    bold = false
    line.scan(/\e\[([\d;]*)m|([^\e])/).filter_map do |codes, char|
      next inked_cell(char, fg, bg, bold) if char

      values = codes.split(";").map(&:to_i)
      values = [0] if values.empty?
      until values.empty?
        case values.shift
        when 0 then fg, bg, bold = nil, nil, false
        when 1 then bold = true
        when 38 then fg = format("#%02X%02X%02X", *values.shift(4).drop(1))
        when 48 then bg = format("#%02X%02X%02X", *values.shift(4).drop(1))
        end
      end
      nil
    end
  end

  def inked_row(row)
    row.flat_map do |text, style|
      text.each_char.map do |char|
        inked_cell(char, style.fg&.to_s, style.bg&.to_s, style.has_modifier?(:bold))
      end
    end
  end

  # The drawing's cells as the program's dark set shows them.
  def in_the_dark(cells)
    cells.map do |char, fg, bg, bold|
      [char, (char == "━" ? fg : LIGHTENED.fetch(fg, fg)), bg, bold]
    end
  end

  # The same cells on a light background: colour for colour by what it says.
  def in_the_light(cells)
    size = cells.count { |char, fg, _, _| %w[━ ╌].include?(char) && fg }
    at = -1
    cells.map do |char, fg, bg, bold|
      at += 1 if %w[━ ╌].include?(char)
      next [char, (fg && "#3E0414"), BLOCKS_ON_LIGHT.fetch(bg), bold] if bg && bg != "#E8A848"
      next [char, "#261004", "#E8A848", bold] if bg
      next [char, light_shade(at, size), bg, bold] if char == "━" && fg != "#E8A848"

      [char, fg && ON_LIGHT.fetch(fg), bg, bold]
    end
  end

  def light_shade(at, size)
    place = at.fdiv(size - 1) * (LIGHT_BAR.size - 1)
    low = [place.floor, LIGHT_BAR.size - 2].min
    format("#%02X%02X%02X", *drawing.mix(LIGHT_BAR[low], LIGHT_BAR[low + 1], place - low))
  end

  # +cells+ without the cells that read +text+.
  def without(cells, text)
    start = cells.map(&:first).join.index(text) or raise "#{text.inspect} is not in the drawing"
    cells[0...start] + cells[(start + text.length)..]
  end

  def assert_drawn(expected, items, facts, width:)
    { dark: in_the_dark(expected), light: in_the_light(expected) }.each do |ground, cells|
      got = inked_row(fit(items, facts, width:, ground:))

      assert_equal cells.size, got.size, "at #{width}"
      cells.zip(got).each_with_index { |(want, have), at| assert_equal want, have, "cell #{at} at #{width}" }
    end
  end

  def test_a_wide_screen_draws_the_agreed_drawing_cell_by_cell_dark_and_light
    assert_drawn(drawn_first(0.48, "483k/1.0M"), SIDE, drawn_facts, width: 120)
    assert_drawn(drawn_ribbon("$0.42", "5h 59% · 2h 13m", "7d 8% · 6d 21h", "cache 99%"), RIBBON, drawn_facts,
                 width: 120)
    assert_drawn(drawn_first(0.92, "921k/1.0M", low: true), SIDE, low_facts, width: 120)
    assert_drawn(drawn_ribbon("$3.10", ["5h 92% · 0h 21m nearly used up", true], "7d 61% · 2d 4h", "cache 99%"),
                 RIBBON, low_facts, width: 120)
    assert_drawn(drawn_first(0.12, "24k/200k"), SIDE, key_facts, width: 120)
    assert_drawn(drawn_ribbon("$0.08", "cache 87%"), RIBBON, key_facts, width: 120)
  end

  def test_a_narrow_screen_draws_the_drawing_without_what_gave_way
    assert_drawn(drawn_first(0.48, "483k/1.0M"), SIDE, drawn_facts, width: 80)
    assert_drawn(drawn_ribbon("$0.42", "5h 59% · 2h 13m", "7d 8% · 6d 21h", "cache 99%"), RIBBON, drawn_facts,
                 width: 80)
    # A shorter bar, then no token counts.
    assert_drawn(without(drawn_first(0.92, "921k/1.0M", size: 10, low: true), " 921k/1.0M"), SIDE, low_facts,
                 width: 80)

    narrow = without(without(drawn_first(0.48, "483k/1.0M", size: 10), " 483k/1.0M"), " +23 −7")
    assert_drawn(without(narrow, "#{"━" * 5}#{"╌" * 5} "), SIDE, drawn_facts, width: 50)
    assert_drawn(drawn_ribbon("$0.42", "5h 59% · 2h 13m", "7d 8% · 6d 21h"), RIBBON, drawn_facts, width: 50)
  end

  def test_the_words_of_the_drawing_and_a_model_without_a_level
    assert_equal " ◆ Opus 5.6 high   ⎇ feature/stage1 +23 −7   ━━━━━━━━╌╌╌╌╌╌╌╌ 48% 483k/1.0M",
                 fit(SIDE).map(&:first).join
    assert_equal "  $0.42  5h 59% · 2h 13m  7d 8% · 6d 21h  cache 99% ", fit(RIBBON).map(&:first).join
    assert_equal " ◆ haiku", fit(%i[model], drawn_facts(model: "haiku")).map(&:first).join, "no thinking level"
  end

  def test_the_colours_follow_the_background_from_one_draw_to_the_next
    seen = motion({ "COLORTERM" => "truecolor" })
    made = scene(mod(motion: seen))
    made.emit("status_values", values)
    drawn = lambda do
      set = TLRuby::TUI::Theme.for(seen)
      opus, cost, feature = ["Opus", "$0.42", "feature"].map { set.fetch(made.style(_1)) }
      [opus.fg&.to_s, cost.bg.to_s, feature.fg&.to_s]
    end

    assert_equal "#921230", drawn.call[1]
    seen.background = :dark
    assert_equal ["#F8B8C0", "#921230", "#D8CCD0"], drawn.call
    seen.background = :light
    light = drawn.call
    assert_equal ["#8A1030", "#E8A0AC", "#2A1A1E"], light
    seen.background = :dark
    assert_equal ["#F8B8C0", "#921230", "#D8CCD0"], drawn.call
    seen.background = nil
    assert_equal ["#AF5F5F", "#921230", nil], drawn.call, "text in the terminal's own colour"
  end

  # WCAG's contrast of two colours of 0..255 parts.
  def contrast(one, two)
    light = [one, two].map do |colour|
      parts = colour.map do |part|
        value = part / 255.0
        value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055)**2.4
      end
      (0.2126 * parts[0]) + (0.7152 * parts[1]) + (0.0722 * parts[2]) + 0.05
    end
    light.max / light.min
  end

  # The parts of a colour as ratatui names it: #RRGGBB, or a number of the 256.
  def parts(name)
    return name.delete_prefix("#").scan(/../).map { _1.to_i(16) } if name.start_with?("#")

    index = Integer(name)
    return [8 + (10 * (index - 232))] * 3 if index >= 232

    levels = [0, 95, 135, 175, 215, 255]
    [(index - 16) / 36, ((index - 16) / 6) % 6, (index - 16) % 6].map { levels[_1] }
  end

  def test_every_colour_of_text_can_be_read_on_its_background
    low = drawn_facts(context_tokens: 920_000,
                      windows: [RATE.new(name: "5h", used: 0.92, resets_at: NOW + 1260),
                                RATE.new(name: "7d", used: 0.61, resets_at: NOW + 187_000),
                                RATE.new(name: "30d", used: 0.01, resets_at: NOW + 900_000)])
    { dark: [[0, 0, 0], [30, 30, 30]], light: [[255, 255, 255], [250, 250, 250], [238, 238, 238]],
      nil => [[0, 0, 0], [255, 255, 255]] }.each do |ground, grounds|
      %i[truecolor indexed].each do |depth|
        [drawn_facts(profile: "work"), low].each do |facts|
          [fit(SIDE, facts, ground:, depth:), fit(RIBBON, facts, ground:, depth:)].each do |row|
            cells(row).each do |symbol, fg, bg|
              next unless fg && symbol.match?(/[[:alnum:]$%+·⎇◆]|−/)

              (bg ? [parts(bg)] : grounds).each do |page|
                ratio = contrast(parts(fg), page)
                assert_operator ratio, :>=, 4.5, "#{symbol} #{fg} on #{bg || page} (#{depth}): #{ratio.round(2)}"
              end
            end
          end
        end
      end
    end
  end

  def test_the_bar_stands_out_on_a_light_and_on_an_unknown_background
    { light: [[255, 255, 255]], nil => [[0, 0, 0], [255, 255, 255]] }.each do |ground, grounds|
      cells(fit(%i[context], drawn_facts(context_tokens: 790_000), ground:)).each do |symbol, fg, _|
        next unless symbol == "━"

        grounds.each { assert_operator contrast(parts(fg), _1), :>=, 3.0, "#{fg} on #{_1}" }
      end
    end
  end

  def test_256_colours_show_the_nearest_of_each
    made = filled(on({ "TERM" => "xterm-256color", "COLORFGBG" => "15;0" }))
    rows = made.rows
    colours = rows.flat_map { cells(styled(_1, :dark, :indexed)) }.flat_map { _1.drop(1) }.compact

    refute_empty colours
    colours.each { assert_match(/\A\d+\z/, _1) }
    shown = ->(part) { look(made, part, depth: :indexed) }
    assert_equal "217", shown.("Opus").fg.to_s, "rose #F8B8C0 is nearest to #FFAFAF"
    assert_equal "89", shown.("$0.42").bg.to_s, "wine #921230 is nearest to #87005F"
    assert_equal "102", shown.("483k").fg.to_s, "grey #8D8387 is nearest to #878787"
    words = rows.map { |row| row.map(&:first) }
    made.kernel.unload("status-area")
    assert_equal filled.rows.map { |row| row.map(&:first) }, words, "only the colours differ"
  end

  # Against a search through all of them.
  def test_the_nearest_of_256_colours_is_found
    all = (16..255).map { [_1, parts(_1.to_s)] }
    steps = [0, 4, 8, 47, 96, 115, 128, 156, 196, 236, 250, 255]
    steps.product(steps, steps).each do |colour|
      distance = ->(other) { colour.zip(other).sum { |a, b| (a - b)**2 } }
      found = TLRuby::TUI::Theme.nearest(colour)

      assert_equal all.map { distance.call(_1.last) }.min, distance.call(parts(found.to_s)), "#{colour} -> #{found}"
    end
  end

  def test_16_colours_or_none_show_bold_and_words_only
    [{ "TERM" => "xterm" }, { "TERM" => "xterm-256color", "NO_COLOR" => "1" },
     { "COLORTERM" => "truecolor", "NO_COLOR" => "1" }, {}].each do |env|
      made = scene(on(env))
      made.emit("status_values", values(context_tokens: 920_000))
      made.emit("after_provider_response", { headers: headers(remaining: 80) })
      rows = made.rows

      rows.flat_map { styled(_1, nil, :basic) }.each do |text, style|
        assert_nil style.fg, "#{text} in #{env}"
        assert_nil style.bg, "#{text} in #{env}"
        refute style.has_modifier?(:dim)
      end
      assert_equal " $0.42 | rate 92% · 2h 13m nearly used up | cache 99%", made.lines.last, env.inspect
      assert_includes made.lines.first, "92% 920k/1.0M nearly full"
      assert look(made, "nearly full", ground: nil, depth: :basic).has_modifier?(:bold)
      assert look(made, "nearly used up", ground: nil, depth: :basic).has_modifier?(:bold)
      made.kernel.unload("status-area")
    end
  end

  def test_a_locale_that_cannot_show_the_marks_gets_words
    [{ "LANG" => "C" }, { "LANG" => "ko_KR.UTF-8", "LC_ALL" => "POSIX" }, { "LC_CTYPE" => "ko_KR.eucKR" }, {},
     { "LANG" => "C\xff".dup.force_encoding("UTF-8") }].each do |env|
      made = filled(mod(env:))

      assert_predicate made.text, :ascii_only?, env.inspect
      assert_includes made.lines.first, "model Opus 5.6 high   branch feature/stage1 +23 -7   context ========--------"
      made.kernel.unload("status-area")
    end
    [{ "LANG" => "C", "LC_ALL" => "C.UTF-8" }, { "LC_CTYPE" => "UTF-8" }, { "LANG" => "en_US.utf8" }].each do |env|
      made = filled(mod(env:))
      assert_includes made.lines.first, "◆ Opus", env.inspect
      made.kernel.unload("status-area")
    end
    gem, = Area.options({ "look" => "gem" })
    assert_includes filled(mod(env: { "LANG" => "C" }, options: gem)).text, "◆ Opus", "what was asked for is kept"
  end

  def test_the_words_look_is_ascii_when_it_is_cut_and_low
    options, = Area.options({ "look" => "words" })
    made = scene(mod(options:, git: FakeGit.new(GitState::Snapshot.new(branch: "a" * 60, commit: nil, added: 1,
                                                                       removed: 0))))
    made.emit("status_values", values(context_tokens: 960_000))
    made.emit("after_provider_response", { headers: headers(remaining: 1) })

    [120, 80, 40, 20].each do |width|
      [made.text(width:), made.text(width:, height: 10)].each { assert_predicate _1, :ascii_only?, _1 }
    end
    assert_includes made.lines.first, "branch #{"a" * 31}~ +1 -0"
  end

  def test_blocks_with_nothing_to_say_vanish_and_the_colours_close_up
    key = drawn_facts(windows: [], cache_hit: 0.87, cost: 0.08)

    assert_equal [[" $0.08 ", "#FFE8EC", "#921230"], [" cache 87% ", "#F8B8C0", "#660820"]], painted(fit(RIBBON, key))
    assert_equal [[" cache 87% ", "#FFE8EC", "#921230"]], painted(fit(RIBBON, key.with(cost: nil)))
    assert_empty fit(RIBBON, key.with(cost: nil, cache_hit: nil))
    many = drawn_facts(windows: %w[a b c d].map { RATE.new(name: _1, used: 0.1, resets_at: NOW + 60) })
    assert_equal ["#921230", "#660820", "#3E0414", "#260410", "#260410", "#260410"],
                 fit(RIBBON, many).filter_map { |_, style| style.bg&.to_s }
  end

  def test_the_cells_of_the_ribbon_cover_its_text_exactly
    wide = drawn_facts(profile: "일하는 👩‍💻", windows: [RATE.new(name: "주간 ｱ é", used: 0.92, resets_at: NOW + 60)])
    (1..140).each do |width|
      [fit(RIBBON, wide, width:), fit(SIDE + RIBBON, wide, width:)].each do |row|
        expected = row.flat_map do |text, style|
          bg = style.is_a?(Ratatui::Style) ? style.bg&.to_s : nil
          Array.new(Ratatui::Span.raw(text).width, bg)
        end

        assert_operator expected.size, :<=, width
        assert_equal expected, cells(row).map(&:last).first(expected.size), "at #{width}: #{row.map(&:first)}"
      end
    end
  end
end
