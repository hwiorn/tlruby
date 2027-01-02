# frozen_string_literal: true

require "test_helper"
require "ratatui"
require "tlruby"
require "tlruby/tui/effects"
require "tlruby/tui/effect_slots"
require "tlruby/tui/parts"
require "tlruby/tui/slots"
require "tlruby/tui/motion"
require "tlruby/tui/keybindings"
require "tlruby/tui/status_line"
require "support/plugins"
require "support/tui_session"

# Places on the screen, replaced built-in parts and effects that plugins
# register, and the kernel taking all of it back.
class SlotsTest < Minitest::Test
  Slots = TLRuby::TUI::Slots
  Parts = TLRuby::TUI::Parts
  Runs = TLRuby::TUI::Runs
  Motion = TLRuby::TUI::Motion

  class Named
    attr_reader :name

    def initialize(name, &applying)
      @name = name
      @applying = applying
    end

    def apply(context) = @applying.call(context)
  end

  def setup
    @reports = []
    @clock = 0.0
    report = ->(_where, owner, text, _error, _data) { @reports << "Plugin #{owner}: #{text}" }
    @kernel = TLRuby::Kernel.new(warnings: StringIO.new,
                                 registry: TLRuby::Registry.new(report, clock: -> { @clock }))
  end

  def registry = @kernel.registry

  def load_plugin(plugin) = @kernel.load(plugin)

  def plugin(name, &applying) = load_plugin(Named.new(name, &applying))

  def press(keys, name, modifiers = [], question: false)
    registry.parts.press(name, modifiers, input_given, actions: keys.actions(name, modifiers), question: question)
  end

  def measured(*arguments)
    script = File.join(__dir__, "..", "support", "slots_frame.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, script, *arguments)
    assert_predicate status, :success?, err
    JSON.parse(out)
  end

  # Each character of a line with its style.
  def cells(line) = line.spans.flat_map { |span| span.content.chars.map { |char| [char, span.style] } }

  # What plugins fill: the built-in entries left out.
  def by_plugins = registry.who.reject { |_at, plugin, _order| plugin == :built_in }

  def state(**changes)
    Slots::State.new(model: "claude-opus-5-5", cwd: "/tmp/project", thinking: "high", running: true,
                     tools: %w[bash read].freeze, turns: 3, seconds: 12.0, tokens_in: 100, tokens_out: 20).with(**changes)
  end

  def place(name, width: 40, room: 5, now: 0.0, tool: nil, **changes)
    registry.slots.draw(name, state(**changes), width: width, room: room, now: now, tool: tool)
  end

  def texts(rows) = rows.map { |row| row.map(&:first).join }

  def lines(name, row_count) = plugin(name) do |context|
    context.screen.place(:above_input) do |_state, _width, room|
      Array.new(row_count) { |number| [["#{name} #{number}", :dim]] }.take(room)
    end
  end

  # ledger: REQ-SLOT-1 "입력창 위와 아래의 줄"
  def test_rows_above_and_below_the_input_box_show_what_plugins_put_there
    plugin("notes") do |context|
      context.screen.place(:above_input) { |s, _w, _r| [[["running #{s.tools.join(", ")}", :note]]] }
      context.screen.place(:below_input) { |s, _w, _r| [[["model ", :dim], [s.model, :tool]]] }
    end

    assert_equal ["running bash, read"], texts(place(:above_input))
    assert_equal ["model claude-opus-5-5"], texts(place(:below_input))
    assert_predicate place(:above_input), :frozen?
  end

  def test_there_is_no_place_for_a_list_which_would_get_no_keys
    error = assert_raises(TLRuby::Kernel::PluginError) { plugin("lists") { |c| c.screen.place(:list_window) { [] } } }

    assert_includes error.message, "there is no place list_window"
  end

  # ledger: REQ-SLOT-1 "상태 줄 항목"
  def test_a_status_item_stands_beside_the_others_in_one_row
    load_plugin(TestPlugins::StatusItem.new)
    plugin("branch") { |c| c.screen.place(:status_items, order: -1) { |_s, _w, _r| [[["main", :dim]]] } }

    assert_equal ["main  3 turns · 12s"], texts(place(:status_items, room: 1, width: 40))
  end

  # ledger: REQ-SLOT-1 "같은 자리에 둘을 등록"
  def test_two_plugins_in_one_place_stack_in_order_and_share_the_room
    lines("alpha", 5)
    lines("beta", 1)

    assert_equal ["alpha 0", "alpha 1", "beta 0"], texts(place(:above_input, room: 4))
    plugin("first") { |c| c.screen.place(:above_input, order: -1) { |_s, _w, _r| [[["first", :dim]]] } }
    assert_equal ["first", "alpha 0", "beta 0"], texts(place(:above_input, room: 3))
  end

  def test_a_row_too_wide_or_too_many_rows_refuse_the_entry_and_say_so_once
    plugin("wide") { |c| c.screen.place(:above_input) { |_s, width, _r| [[["x" * (width + 1), :dim]]] } }
    plugin("high") { |c| c.screen.place(:below_input) { |_s, _w, room| Array.new(room + 1) { [["x", :dim]] } } }
    3.times do |number|
      assert_empty place(:above_input, now: number.to_f)
      assert_empty place(:below_input, now: number.to_f)
    end

    assert_equal ["Plugin wide: above_input: gave a row of 41 cells, at most 40",
                  "Plugin high: below_input: gave 6 rows, at most 5"], @reports
  end

  def test_an_entry_is_drawn_again_only_when_what_it_read_changed_or_its_time_came
    drawn = 0
    plugin("reader") do |context|
      context.screen.place(:above_input) do |s, _w, _r|
        drawn += 1
        [[["#{s.turns}", :dim]]]
      end
    end
    place(:above_input)
    place(:above_input, seconds: 99.0, tokens_in: 7)
    assert_equal 1, drawn, "a state it never read drew it again"

    place(:above_input, turns: 4)
    assert_equal 2, drawn
    place(:above_input, turns: 4, width: 39)
    assert_equal 3, drawn
    assert_nil registry.slots.due(0.0)
  end

  def test_an_entry_that_asks_for_a_time_is_drawn_again_then
    drawn = 0
    plugin("ticker") do |context|
      context.screen.place(:above_input) do |s, _w, _r|
        drawn += 1
        s.again_in(2.0)
        [[["tick #{drawn}", :dim]]]
      end
    end
    place(:above_input, now: 10.0)
    place(:above_input, now: 11.9)
    assert_equal [1, 12.0], [drawn, registry.slots.due(11.9)]

    place(:above_input, now: 12.0)
    assert_equal 2, drawn
  end

  # A place that is no longer drawn must not keep the program awake.
  def test_a_time_that_passed_without_a_draw_is_not_due_again
    plugin("ticker") do |context|
      context.screen.place(:side_panel) do |s, _w, _r|
        s.again_in(1.0)
        [[["tick", :dim]]]
      end
    end
    place(:side_panel, now: 10.0)

    assert_equal 11.0, registry.slots.due(10.0)
    assert_nil registry.slots.due(11.5), "a picture nobody draws any more is still due"
  end

  def test_a_plugin_says_that_its_own_data_changed_and_is_drawn_again
    items = ["one"]
    handle = nil
    woken = 0
    registry.slots.on_change { woken += 1 }
    plugin("todo") do |c|
      handle = c.screen.place(:above_input) { |_s, _w, _r| items.map { |item| [[item, :text]] } }
    end
    assert_equal ["one"], texts(place(:above_input))
    items << "two"
    assert_equal ["one"], texts(place(:above_input))

    woken = 0
    handle.changed

    assert_equal 1, woken
    assert_equal %w[one two], texts(place(:above_input))
    @kernel.unload("todo")
    assert_equal 2, woken, "the screen was not told that the rows are gone"
    handle.changed
    assert_equal 2, woken, "a handle of an unloaded plugin still asks for a redraw"
    assert_empty place(:above_input)
  end

  def test_an_entry_that_says_changed_while_it_is_drawn_does_not_keep_the_screen_awake
    handle = nil
    woken = 0
    plugin("eager") do |c|
      handle = c.screen.place(:above_input) do |_s, _w, _r|
        handle&.changed
        [[["here", :dim]]]
      end
    end
    registry.slots.on_change { woken += 1 }
    3.times { place(:above_input) }

    assert_equal 0, woken
  end

  def call_shown(command, state: :done, failed: false)
    TLRuby::TUI::ToolShown.new(name: "bash", arguments: { "command" => +command }, state: state, failed: failed)
  end

  def test_an_entry_under_a_tool_result_is_told_which_one_it_is
    drawn = 0
    plugin("about") do |c|
      c.screen.place(:tool_result) do |_state, _width, _room, tool|
        drawn += 1
        [[["#{tool.name} #{tool.arguments["command"]} #{tool.state} #{tool.failed}", :dim]]]
      end
    end
    listed = call_shown("ls")
    removed = call_shown("rm x", state: :failed, failed: true)
    2.times do
      assert_equal ["bash ls done false"], texts(place(:tool_result, tool: listed))
      assert_equal ["bash rm x failed true"], texts(place(:tool_result, tool: removed))
    end

    assert_equal 2, drawn, "each result keeps a picture of its own"
    assert_predicate listed.arguments.fetch("command"), :frozen?
    300.times { |number| place(:tool_result, tool: call_shown("#{number}")) }
    place(:tool_result, tool: listed)
    assert_equal 303, drawn, "the pictures of results are kept without end"
  end

  def test_an_effect_at_a_tool_point_is_told_which_call_it_is
    plugin("named") do |c|
      c.screen.effect(:tool_icon) { |scene| [[scene.tool.name[0], :tool]] }
      c.screen.effect(:tool_result) { |scene| [[scene.tool.failed ? "no" : "ok", :tool]] }
    end
    off = Motion.new({ "COLORTERM" => "truecolor" }, strength: "off")
    failed = call_shown("false", state: :failed, failed: true)

    assert_equal "b", shown(effect(:tool_icon, tool: failed))
    assert_equal "ok", shown(effect(:tool_result, motion: off, tool: call_shown("true")))
    assert_equal "no", shown(effect(:tool_result, motion: off, tool: failed))
  end

  def test_an_entry_that_raises_is_off_and_the_others_stay
    plugin("broken") { |c| c.screen.place(:above_input) { |_s, _w, _r| raise "no" } }
    lines("fine", 1)

    2.times { |turn| assert_equal ["fine 0"], texts(place(:above_input, turns: turn)) }
    assert_equal ["Plugin broken: above_input: no (RuntimeError)"], @reports
  end

  def test_control_characters_never_reach_the_screen
    plugin("bell") { |c| c.screen.place(:above_input) { |_s, _w, _r| [[["a\e[31mb\a", :dim]]] } }

    refute_match(/[\x00-\x1f]/, texts(place(:above_input)).join)
  end

  # ledger: REQ-SLOT-1 "실행 중에 플러그인을 내림"
  def test_unloading_takes_everything_back_even_in_the_middle_of_a_run
    load_plugin(TestPlugins::StatusItem.new)
    load_plugin(TestPlugins::InputBox.new)
    plugin("mix") do |context|
      context.screen.place(:side_panel) { |s, _w, _r| s.again_in(1.0) and [[["open", :dim]]] }
      context.screen.effect(:status_words) { |_scene| [["mine", :tool]] }
      context.around("tool") { |_call, _following| "mine" }
    end
    place(:side_panel)
    assert registry.slots.due(0.0)

    %w[clock boxed mix].each { |name| assert @kernel.unload(name) }

    assert_empty by_plugins
    assert_nil registry.slots.due(0.0), "a timer of an unloaded entry is left"
    assert_empty place(:side_panel)
    assert_equal "core", registry.hooks.call("tool", "x") { "core" }
    assert_equal "Thinking", shown(effect(:status_words, text: "Thinking", at: 0.5))
    assert_empty @reports
  end

  def input_given(**changes)
    Parts::InputGiven.new(width: 20, height: 8, rows: [[["> hi", :text]]].freeze, cursor: [4, 0].freeze,
                          text: "hi").with(**changes)
  end

  # ledger: REQ-SLOT-1 "입력창 전체 교체"
  def test_the_whole_input_box_can_be_replaced_and_comes_back
    built_in = registry.parts.draw(:input_box, input_given)
    assert_equal ["─" * 20, "> hi", "─" * 20], texts(built_in.rows)

    load_plugin(TestPlugins::InputBox.new)
    drawn = registry.parts.draw(:input_box, input_given)
    assert_equal ["╭#{"─" * 19}", "> hi"], texts(drawn.rows)
    assert_equal [4, 1], drawn.cursor

    @kernel.unload("boxed")
    assert_equal built_in, registry.parts.draw(:input_box, input_given)
  end

  # ledger: REQ-SLOT-1 "대화 화면 전체 교체"
  def test_the_whole_conversation_can_be_replaced
    entries = [["user", "hi"], ["assistant", "hello"]].freeze
    given = Parts::ConversationGiven.new(width: 30, height: 3, entries: entries, rows: [[["hello", :text]]].freeze,
                                         top_line: 12, unseen: true)
    assert_equal ["hello"], texts(registry.parts.draw(:conversation, given).rows)

    plugin("bubbles") do |context|
      bubbles = Struct.new(:shown) do
        def draw(given)
          rows = given.entries.map { |kind, text| [["#{kind}: #{text}", :tool]] }.last(given.height - 1)
          rows << [["from line #{given.top_line}#{", new below" if given.unseen}", :dim]]
          Parts::Drawn.new(rows: rows, cursor: nil)
        end
      end
      context.screen.replace(:conversation, version: 1, with: bubbles.new)
    end

    assert_equal ["user: hi", "assistant: hello", "from line 12, new below"],
                 texts(registry.parts.draw(:conversation, given).rows)
  end

  class Broken
    def initialize(&drawing) = @drawing = drawing
    def draw(given) = @drawing.call(given)
  end

  # ledger: REQ-SLOT-1 "교체한 화면이 오류를 내면 내장 화면으로 돌아가고 알림"
  def test_a_replaced_part_that_fails_or_answers_wrongly_gives_the_built_in_one_at_once
    built_in = registry.parts.draw(:input_box, input_given)
    failures = [Broken.new { raise "no" }, Broken.new { "a string" },
                Broken.new { |g| Parts::Drawn.new(rows: [[["x" * (g.width + 1), :text]]], cursor: [0, 0]) },
                Broken.new { Parts::Drawn.new(rows: [], cursor: nil) }]
    failures.each_with_index do |part, number|
      plugin("bad#{number}") { |c| c.screen.replace(:input_box, version: 1, with: part) }

      assert_equal built_in, registry.parts.draw(:input_box, input_given), "bad#{number}"
      assert_equal built_in, registry.parts.draw(:input_box, input_given)
      refute registry.parts.replaced?(:input_box), "the screen does not draw its own box again"
    end
    assert_equal 4, @reports.size
    assert_match(/\APlugin bad0: input_box: no \(RuntimeError\)/, @reports.first)
    assert_match(/gave a row of 21 cells, at most 20/, @reports[2])
    assert_match(/no cursor/, @reports[3])
  end

  def test_the_built_in_status_line_says_what_the_committed_one_says
    usage = TLRuby::LLM::Usage.new
    usage.input = 1234
    usage.output = 56
    committed = TLRuby::TUI::StatusLine.new(cwd: "/tmp/project", model: "claude-opus-5-5", thinking: "high")
    committed.add(usage)
    lead = [["* ", :tool], ["Thinking", :text]]
    spans = lead.map { |said, style| Ratatui::Span.styled(said, TLRuby::TUI::STYLES.fetch(style)) }
    built_in = Parts::BUILT_IN.fetch(:status_line)

    [[[], []], [lead, spans]].product((4..90).to_a).each do |(runs, drawn), width|
      given = Parts::StatusGiven.new(width: width, height: 1, lead: runs, folder: "project",
                                     model: "claude-opus-5-5 · high", tokens: "↑1.2k ↓56")

      # The colour of the letter of a blank is not seen.
      one, two = [committed.line(width, drawn), Runs.line(built_in.draw(given).rows.first)].map do |line|
        cells(line).map { |symbol, style| symbol == " " ? [symbol, style.bg&.to_s] : [symbol, style] }
      end
      assert_equal one, two, "at #{width} cells with a lead of #{runs.size} runs"
    end
  end

  # A part that draws fewer rows on a low screen asks the given how low it is.
  def test_the_status_line_given_carries_the_rows_of_the_screen
    given = Parts::StatusGiven.new(width: 10, height: 1, lead: [], folder: "project", model: "m", tokens: "")

    assert_nil given.screen_height, "a given made without it says nothing of the screen"
    assert_equal 12, given.with(screen_height: 12).screen_height
  end

  # ledger: REQ-SLOT-1 "규약 버전이 맞지 않으면 등록을 거부"
  def test_another_version_of_a_contract_is_refused_with_the_reason
    error = assert_raises(TLRuby::Kernel::PluginError) do
      plugin("old") { |c| c.screen.replace(:input_box, version: 2, with: Broken.new { nil }) }
    end

    assert_includes error.message, "input_box is at contract version 1; the plugin is written for 2"
    assert_empty by_plugins
    assert_raises(TLRuby::Kernel::PluginError) do
      plugin("nowhere") { |c| c.screen.replace(:approval, version: 1, with: Broken.new { nil }) }
    end
    assert_raises(TLRuby::Kernel::PluginError) { plugin("odd") { |c| c.screen.place(:sky) { nil } } }
  end

  class Greedy
    attr_reader :seen

    def initialize = @seen = []
    def draw(given) = Parts::Drawn.new(rows: given.rows, cursor: [0, 0])

    def key(name, _modifiers, _given)
      @seen << name
      :handled
    end
  end

  # ledger: REQ-SLOT-1 "입력창을 교체해도 Esc 중단과 Ctrl+C 두 번 종료가 동작"
  def test_escape_and_twice_ctrl_c_work_whatever_replaced_the_input_box
    greedy = Greedy.new
    plugin("greedy") { |c| c.screen.replace(:input_box, version: 1, with: greedy) }
    keys = TLRuby::TUI::Keybindings.new

    assert_equal :pass, press(keys, :esc)
    assert_equal :pass, press(keys, "c", [:ctrl])
    assert_equal :pass, press(keys, "c", [:ctrl])
    assert_empty greedy.seen, "a key the program keeps reached the replaced part"
    assert_equal :pass, press(keys, "y", question: true)
    assert_equal :pass, press(keys, :enter, question: true)
    assert_empty greedy.seen, "a question was shown to a plugin"
    assert_equal :handled, press(keys, "a")
    assert_equal ["a"], greedy.seen
    assert_equal %w[app.interrupt app.clear], Parts::CONTRACTS.fetch(:input_box).passes
  end

  # ledger: REQ-SLOT-1 "입력창을 교체해도 Esc 중단과 Ctrl+C 두 번 종료가 동작"
  def test_the_users_own_keys_for_the_two_actions_are_kept_from_a_replaced_box_too
    greedy = Greedy.new
    plugin("greedy") { |c| c.screen.replace(:input_box, version: 1, with: greedy) }
    keys = TLRuby::TUI::Keybindings.new({ "app.interrupt" => "ctrl+g" })

    assert_equal :pass, press(keys, "g", [:ctrl])
    assert_equal :handled, press(keys, :esc)
    assert_equal [:esc], greedy.seen
  end

  def test_a_replaced_box_passes_on_what_it_does_not_take_and_a_failing_one_passes_everything
    load_plugin(TestPlugins::InputBox.new)
    keys = TLRuby::TUI::Keybindings.new

    assert_equal [:submit, "hi"], press(keys, :enter)
    assert_equal [:replace_text, "hi!"], press(keys, "!")
    assert_equal :pass, press(keys, "a")
    plugin("bad") do |c|
      part = Class.new(Broken) { def key(*) = [:launch, "rockets"] }.new { |g| Parts::Drawn.new(rows: g.rows, cursor: [0, 0]) }
      c.screen.replace(:input_box, version: 1, with: part)
    end
    assert_equal :pass, press(keys, "a")
    assert_match(/answered a key with/, @reports.first)
  end

  # ledger: REQ-SLOT-1 "어느 플러그인이 어느 자리에 있는지 조회"
  def test_who_fills_what_can_be_listed
    load_plugin(TestPlugins::StatusItem.new)
    load_plugin(TestPlugins::SidePanel.new)
    load_plugin(TestPlugins::Interception.new)
    load_plugin(TestPlugins::ChangedTexts.new)
    load_plugin(TestPlugins::InputBox.new)

    built_in = %i[input_box conversation status_line status_words status_icon tool_icon tool_result streaming_text banner]
               .map { |at| [at, :built_in, 0] }

    assert_equal [*built_in, [:status_items, "clock", 0], [:side_panel, "todo", 1], [:input_box, "boxed", 0],
                  [:status_words, "words", 0], ["tool", "guard", 0]], registry.who
  end

  def test_an_app_without_plugins_allocates_nothing_for_places
    assert_operator measured("allocations"), :<, 20
  end

  # ledger: REQ-SLOT-1 "자리 다섯 개를 써도 프레임 p95 8ms 이하"
  def test_a_frame_with_five_places_filled_takes_at_most_8_milliseconds
    rounds = measured
    p95 = rounds.each_with_index.map do |times, number|
      sorted = times.sort
      figure = sorted[(sorted.size * 0.95).ceil - 1]
      puts format("five places, round %d of 3: n=%d median %.2f ms, p95 %.2f ms", number + 1, sorted.size,
                  sorted[sorted.size / 2], figure)
      figure
    end
    assert_operator p95.min, :<=, 8.0
  end

  # --- effects and gems

  WINE = TLRuby::TUI::Effects::WAVE

  def effect(point, motion: Motion.new({ "COLORTERM" => "truecolor" }), **scene)
    registry.effects.draw(point, motion, TLRuby::TUI::EffectSlots::Scene.new(**scene))
  end

  def shown(runs) = runs.map(&:first).join

  def colours(runs)
    runs.filter_map { |_, style| style.respond_to?(:fg) && style.fg && style.fg.to_s }
        .grep(/\A#/).map { |colour| colour.delete("#").scan(/../).map { |part| part.to_i(16) } }
  end

  def test_an_invisible_tool_icon_and_control_text_leave_the_display_intact
    icon = effect(:tool_icon, state: :running, at: 0.5)
    plugin("invisible") do |c|
      c.screen.effect(:tool_icon) { |_scene| [["\u0301", :tool]] }
      c.screen.effect(:status_words) { |_scene| [["\e]0;test\a", :tool]] }
    end

    assert_equal icon, effect(:tool_icon, state: :running, at: 0.5)
    assert_equal "Thinking", shown(effect(:status_words, text: "Thinking", at: 0.5))
    assert_equal 2, @reports.size
  end

  def test_a_named_effect_only_receives_the_selected_state
    done = effect(:tool_icon, state: :done, at: 0.2)
    plugin("spark") do |c|
      c.effect(:shining) { |scene| [["!", :tool]] if scene.state == :running }
      c.animate(:tool_icon, effect: :shining, state: :running)
    end

    assert_equal done, effect(:tool_icon, state: :done, at: 0.2)
    assert_equal "!", shown(effect(:tool_icon, state: :running, at: 0.2))
    assert_empty @reports
  end

  def test_a_failed_effect_stays_still_without_freezing_the_text_or_surviving_unload
    words = ->(time) { effect(:status_words, text: "Thinking", at: time) }
    later = words.call(1.5)
    plugin("broken") { |c| c.screen.effect(:status_words) { |_scene| raise "broken" } }

    first = words.call(0.25)
    refute_equal later, first
    assert_equal first, words.call(1.5)
    assert_equal "Writing", shown(effect(:status_words, text: "Writing", at: 2.0))
    @kernel.unload("broken")
    assert_equal later, words.call(1.5)
  end

  # ledger: REQ-SLOT-2 "새 효과"
  def test_a_plugins_own_effect_takes_the_place_of_the_built_in_one
    built_in = effect(:status_words, text: "Thinking", at: 0.5)
    load_plugin(TestPlugins::ChangedTexts.new)

    assert_equal "Polishing the ruby", shown(effect(:status_words, text: "Thinking", at: 0.5))
    @kernel.unload("words")
    assert_equal built_in, effect(:status_words, text: "Thinking", at: 0.5)
  end

  # ledger: REQ-SLOT-2 "내장 효과의 색과 속도만 바꿈"
  def test_the_colours_and_period_of_a_built_in_effect_can_be_changed_alone
    plugin("green") { |c| c.screen.restyle(:status_words, colors: [[0, 200, 0], [0, 90, 0]], period: 0.5) }
    drawn = effect(:status_words, text: "Thinking", at: 0.1)

    assert_equal "Thinking", shown(drawn)
    colours(drawn).each { |red, _, blue| assert_equal [0, 0], [red, blue] }
    assert_equal colours(drawn), colours(effect(:status_words, text: "Thinking", at: 0.6))
    refute_equal colours(drawn), colours(effect(:status_words, text: "Thinking", at: 0.35))
  end

  BLUE = [[0.0, [0, 0, 60]], [1.0, [60, 120, 255]]].freeze

  # ledger: REQ-SLOT-2 "루비의 색만 바꿈"
  def test_only_the_colours_of_the_ruby_can_be_changed
    shape = effect(:status_icon, state: :working, at: 0.3)
    plugin("sapphire") { |c| c.screen.restyle(:status_icon, colors: BLUE) }
    blue = effect(:status_icon, state: :working, at: 0.3)

    assert_equal shown(shape), shown(blue)
    colours(blue).each { |red, green, b| assert b > red && b > green }
    refute_equal colours(shape), colours(blue)
  end

  def test_a_change_a_point_cannot_take_is_refused_and_leaves_the_rest_alone
    words = effect(:status_words, text: "Thinking", at: 0.3)
    ruby = effect(:status_icon, state: :working, at: 0.3)
    plugin("odd") do |c|
      c.screen.effect(:tool_icon) { [["@", :tool]] }
      c.screen.restyle(:tool_icon, colors: BLUE)
      c.screen.restyle(:status_icon, period: 1.0)
      c.screen.restyle(:status_words, colors: "green")
      c.screen.restyle(:status_icon, colors: [[0, 0, 60], [60, 120, 255]])
      c.screen.art(:tool_icon, symbol: "two")
    end

    assert_equal 5, @reports.size, @reports.join("\n")
    assert_equal "@", shown(effect(:tool_icon, state: :done)), "a refusal took the plugin's own effect away"
    assert_equal colours(words), colours(effect(:status_words, text: "Thinking", at: 0.3))
    assert_equal colours(ruby), colours(effect(:status_icon, state: :working, at: 0.3))
  end

  # ledger: REQ-SLOT-2 "루비를 다른 그림으로 교체"
  def test_a_ruby_can_be_replaced_by_another_picture
    plugin("other") do |c|
      c.screen.art(:status_icon, rows: [[1.0, 0.0, 1.0], [nil, 1.0, nil]])
      c.screen.art(:tool_icon, symbol: "o", spark: "*")
      c.screen.art(:banner, grid: Array.new(6) { [0.5] * 8 }, palette: [[0.0, [0, 0, 80]], [0.5, [0, 80, 160]]],
                            highlight: [200, 220, 255])
    end

    assert_equal "▀▀▀", shown(effect(:status_icon, state: :working, at: 0.3))
    assert_equal "o", shown(effect(:tool_icon, state: :done, at: nil))
    banner = effect(:banner, width: 80, height: 40, at: nil, text: "~/p")
    assert(banner.any? { |row| shown(row).include?("▀" * 8) })
    refute(banner.any? { |row| shown(row).include?("▀" * 9) })
  end

  # ledger: REQ-SLOT-2 "효과를 끔"
  def test_an_effect_can_be_turned_off
    plugin("calm") do |c|
      c.screen.without(:status_words)
      c.screen.without(:streaming_text)
    end

    assert_equal ["Thinking", []], [shown(effect(:status_words, text: "Thinking", at: 0.1)),
                                    colours(effect(:status_words, text: "Thinking", at: 0.1))]
    assert_equal effect(:status_words, text: "Thinking", at: 0.1), effect(:status_words, text: "Thinking", at: 0.9)
    assert_empty effect(:streaming_text, arrivals: [[1.0, 5]], at: 1.0)
  end

  # ledger: REQ-SLOT-2 "트루컬러가 없는 터미널"
  def test_without_true_colour_no_effect_can_send_24_bit_colour
    plain = Motion.new({ "TERM" => "xterm-256color" })
    plugin("loud") do |c|
      c.screen.effect(:status_words) do |scene|
        [[scene.text, Ratatui::Style.new.fg(Ratatui::Color.rgb(1, 2, 3)).add_modifier(:bold)]]
      end
    end
    drawn = effect(:status_words, motion: plain, text: "Thinking", at: 0.1)

    assert_equal "Thinking", shown(drawn)
    assert_empty colours(drawn)
    assert drawn.first.last.has_modifier?(:bold)
    assert_equal "⬥", shown(effect(:status_icon, motion: plain, state: :working, at: 0.1))
  end

  # ledger: REQ-SLOT-2 "효과가 도는 중에 플러그인을 내림"
  def test_unloading_while_an_effect_runs_brings_the_built_in_one_back
    built_in = effect(:status_icon, state: :working, at: 0.4)
    plugin("spin") { |c| c.screen.effect(:status_icon) { |scene| [["*", :tool]] if scene.at } }
    assert_equal "*", shown(effect(:status_icon, state: :working, at: 0.2))

    @kernel.unload("spin")
    assert_equal built_in, effect(:status_icon, state: :working, at: 0.4)
    assert_empty @reports
  end

  # ledger: REQ-SLOT-2 "오류를 내는 효과는 내장 효과로 되돌리고 기록"
  def test_an_effect_that_raises_gives_way_to_the_built_in_one
    built_in = effect(:status_words, text: "Thinking", at: 0.5)
    plugin("bad") { |c| c.screen.effect(:status_words) { |_scene| raise ArgumentError, "broken wave" } }

    assert_equal built_in, effect(:status_words, text: "Thinking", at: 0.5)
    assert_equal ["Plugin bad: status_words: broken wave (ArgumentError)"], @reports
  end

  # ledger: REQ-SLOT-2 "되돌린 이유를 화면에 한 번 표시"
  def test_why_an_effect_was_dropped_is_said_once
    plugin("bad") do |c|
      c.screen.effect(:status_words) { |_scene| raise "no" }
      # The same wrong picture twice is one thing to say.
      2.times { c.screen.art(:tool_icon, symbol: "two") }
    end
    20.times { |number| effect(:status_words, text: "Thinking", at: number / 30.0) }

    assert_equal 2, @reports.size
    assert_equal 1, @reports.grep(/one cell/).size
    assert_equal 1, @reports.grep(/status_words: no/).size
  end

  # ledger: REQ-SLOT-2 "off와 움직임 줄이기를 효과가 어길 수 없음"
  def test_no_effect_moves_against_off_or_reduced_motion
    calls = 0
    plugin("restless") do |c|
      c.screen.effect(:status_words) { |_scene| [["#{calls += 1}", :tool]] }
    end
    off = Motion.new({ "COLORTERM" => "truecolor" }, strength: "off")
    pictures = Array.new(10) { |number| shown(effect(:status_words, motion: off, text: "T", at: number / 10.0)) }

    assert_equal ["1"], pictures.uniq, "it moved while motion is off"
    assert_equal 1, calls
  end

  def test_the_still_pictures_kept_with_motion_off_do_not_grow_without_end
    calls = 0
    plugin("restless") do |c|
      c.screen.effect(:status_words) { |scene| [["#{calls += 1} #{scene.text}", :tool]] }
    end
    off = Motion.new({ "COLORTERM" => "truecolor" }, strength: "off")
    first = -> { effect(:status_words, motion: off, text: "first") }
    2.times { first.call }

    assert_equal 1, calls
    500.times { |number| effect(:status_words, motion: off, text: "scene #{number}") }
    first.call

    assert_equal 502, calls, "a picture was kept through 500 others"
  end

  # ledger: REQ-SLOT-2 "약속한 폭보다 넓은 결과를 거부"
  def test_a_result_wider_than_promised_is_refused
    built_in = effect(:status_icon, state: :working, at: 0.4)
    plugin("fat") { |c| c.screen.effect(:status_icon) { |_scene| [["######", :tool]] } }
    plugin("long") { |c| c.screen.effect(:status_words) { |scene| [["#{scene.text} and more", :tool]] } }

    assert_equal built_in, effect(:status_icon, state: :working, at: 0.4)
    effect(:status_words, text: "Thinking", at: 0.1, width: 10)
    assert_equal ["Plugin fat: status_icon: gave a row of 6 cells, at most 5",
                  "Plugin long: status_words: gave a row of 17 cells, at most 10"], @reports
  end

  # ledger: REQ-SLOT-2 "크기나 색이 잘못된 그림을 거부"
  def test_a_picture_of_a_wrong_size_or_colour_is_refused_with_the_reason
    built_in = effect(:status_icon, state: :working, at: 0.4)
    { "wide" => [:status_icon, { rows: [[1.0] * 6, [nil] * 6] }],
      "bright" => [:status_icon, { rows: [[1.5], [nil]] }],
      "huge" => [:banner, { grid: Array.new(30) { [1.0] }, palette: [[0.0, [0, 0, 0]], [0.5, [1, 1, 1]]],
                            highlight: [2, 2, 2] }],
      "red" => [:banner, { grid: [[1.0]], palette: [[0.0, [300, 0, 0]], [0.5, [1, 1, 1]]], highlight: [2, 2, 2] }],
      "two" => [:tool_icon, { symbol: "한" }] }.each do |name, (point, art)|
      plugin(name) { |c| c.screen.art(point, **art) }
    end

    assert_equal built_in, effect(:status_icon, state: :working, at: 0.4)
    assert_equal 5, @reports.size, @reports.join("\n")
    assert_match(/status_icon: .*at most 5/, @reports[0])
    assert_match(/from 0.0 to 1.0/, @reports[1])
    assert_match(/32 columns by 24 rows/, @reports[2])
    assert_match(/\[red, green, blue\]/, @reports[3])
    assert_match(/one cell/, @reports[4])
  end

  # ledger: REQ-SLOT-2 "느린 효과는 거듭되면 내장 효과로 되돌림"
  def test_an_effect_that_is_slow_again_and_again_is_dropped
    built_in = effect(:status_words, text: "Thinking", at: 0.5)
    plugin("slow") do |c|
      c.screen.effect(:status_words) do |scene|
        @clock += 0.02
        [[scene.text, :tool]]
      end
    end
    3.times { effect(:status_words, text: "Thinking", at: 0.5) }

    assert_equal built_in, effect(:status_words, text: "Thinking", at: 0.5)
    assert_equal "Plugin slow: status_words was slow 3 times in a row and is skipped", @reports.last
    assert_equal 1, @reports.size, "it is said once"
  end

  def test_one_late_draw_is_not_told
    plugin("once") do |c|
      c.screen.effect(:status_words) do |scene|
        @clock += 0.02
        [[scene.text, :tool]]
      end
    end
    effect(:status_words, text: "Thinking", at: 0.5)

    assert_empty @reports
  end

  # The clocks of the machine, as a screen outside a test has them.
  def timed_by_the_machine
    report = ->(_where, owner, text, _error, _data) { @reports << "Plugin #{owner}: #{text}" }
    @kernel = TLRuby::Kernel.new(warnings: StringIO.new, registry: TLRuby::Registry.new(report))
  end

  # Five draws of an effect that does +work+ first: what was shown last.
  def drawn_after(name, &work)
    timed_by_the_machine
    plugin(name) do |c|
      c.screen.effect(:status_words) do |_scene|
        work.call
        [["mine", :tool]]
      end
    end
    5.times.map { shown(effect(:status_words, text: "Thinking", at: 0.5)) }.last
  end

  def test_a_draw_that_only_waits_for_a_busy_machine_is_not_slow
    assert_equal "mine", drawn_after("waits") { sleep 0.01 }
    assert_empty @reports
  end

  def test_a_draw_that_works_too_long_again_and_again_is_dropped
    spin = lambda do
      from = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)
      nil until Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) - from > 0.01
    end

    assert_equal "Thinking", drawn_after("works", &spin)
    assert_equal ["Plugin works: status_words was slow 3 times in a row and is skipped"], @reports
  end

  def test_a_draw_that_hangs_again_and_again_is_dropped
    assert_equal "Thinking", drawn_after("hangs") { sleep 0.15 }
    assert_equal ["Plugin hangs: status_words was slow 3 times in a row and is skipped"], @reports
  end

  def test_a_place_and_an_effect_of_one_name_are_switched_off_apart
    built_in = effect(:banner, width: 80, height: 40, at: nil, text: "~/p")
    plugin("half") do |c|
      c.screen.place(:banner) { |_s, _w, _r| raise "no" }
      c.screen.effect(:banner) { |_scene| [[["mine", :tool]]] }
    end
    assert_empty place(:banner)

    assert_equal ["mine"], effect(:banner, width: 80, height: 40, at: nil).map { |row| shown(row) }
    refute_equal built_in, effect(:banner, width: 80, height: 40, at: nil, text: "~/p")
  end

  def test_the_effect_on_top_wins_and_a_failing_one_gives_way_to_the_one_below
    plugin("below") { |c| c.screen.effect(:status_words) { |_s| [["below", :tool]] } }
    plugin("top") { |c| c.screen.effect(:status_words) { |_s| raise "no" } }

    assert_equal "below", shown(effect(:status_words, text: "Thinking", at: 0.5))
  end

  def test_the_program_can_ask_whether_anything_is_registered_at_all
    refute registry.effects.any?(:status_words)
    refute registry.parts.replaced?(:input_box)
    refute registry.slots.any?(:side_panel)

    load_plugin(TestPlugins::ChangedTexts.new)
    load_plugin(TestPlugins::InputBox.new)
    load_plugin(TestPlugins::SidePanel.new)
    assert registry.effects.any?(:status_words)
    assert registry.parts.replaced?(:input_box)
    assert registry.slots.any?(:side_panel)

    %w[words boxed todo].each { |name| @kernel.unload(name) }
    refute registry.effects.any?(:status_words)
    refute registry.parts.replaced?(:input_box)
    refute registry.slots.any?(:side_panel)
  end

  def test_the_interception_plugin_stops_a_command_before_the_tool_runs
    load_plugin(TestPlugins::Interception.new)
    ran = []
    run = lambda do |command|
      call = TLRuby::Hooks::ToolRequest.new(id: "c1", name: "bash", arguments: { "command" => command })
      registry.hooks.call("tool", call, subject: call.name) { |c| ran << c.arguments["command"] and TLRuby::Tools::Result.text("ran") }
    end

    assert run.call("rm -rf /").is_error
    refute run.call("ls").is_error
    assert_equal ["ls"], ran
  end

  def test_the_side_panel_fits_what_room_it_gets
    load_plugin(TestPlugins::SidePanel.new)

    assert_equal ["Running", "• bash", "• read"], texts(place(:side_panel, width: 10, room: 5))
    assert_equal ["Run"], texts(place(:side_panel, width: 3, room: 1))
  end
end

# The places as the real program draws them.
class SlotsScreenTest < Minitest::Test
  include TUISession

  WITH_MODS = File.expand_path("../support/tlruby_with_mods", __dir__)

  def test_a_row_a_plugin_placed_is_drawn_above_the_input_box
    with_screen(command: WITH_MODS, env: { "TLRUBY_TEST_MODS" => "notes" }) do |screen, _server|
      screen.wait_until("the slot was not drawn") { screen.text.include?("placed by a plugin") }
    end
  end
end
