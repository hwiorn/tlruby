# frozen_string_literal: true

require "test_helper"
require "minitest/autorun"
require "support/clocked_app"
require "tlruby/agent/events"
require "tlruby/llm/message"

# The rows of the conversation are kept between frames. What is kept must look
# like what would be drawn anew, and a key for the input box must not void it.
class ConversationCacheTest < Minitest::Test
  MODEL = ClockedApp::MODEL
  MARKDOWN = "## Title %d\n\n- 한글 항목\n- second item\n\n```ruby\nputs %d\n```\n\nSee https://example.com now.\n"

  # The type check makes a frame many times slower and looks at the types alone.
  TYPED = ENV.keys.any? { |key| key.start_with?("RBS_TEST_") }
  FRAMES = TYPED ? 25 : 250

  def event(message) = TLRuby::Agent::Event.new(type: "message_end", message: message)

  def question(number) = event(TLRuby::LLM::UserMessage.new(content: "question #{number} 한글 🙂"))

  def answer(number)
    text = TLRuby::LLM::Text.new(format(MARKDOWN, number, number))
    event(TLRuby::LLM::AssistantMessage.new(model: MODEL, content: [text], stop_reason: "stop"))
  end

  def filled(messages = 12, cols: 80, rows: 24)
    ClockedApp.new(cols: cols, rows: rows).tap do |clocked|
      messages.times { |i| [question(i), answer(i)].each { |said| clocked.app.receive(said) } }
      clocked.draw
      clocked.settle
    end
  end

  def conversation(clocked) = clocked.app.instance_variable_get(:@conversation)

  def press(clocked, key, *modifiers)
    clocked.app.handle({ type: :key, key: key, modifiers: modifiers, kind: :press })
  end

  # How many lines of the conversation are laid out during the block.
  def laid(clocked)
    view = conversation(clocked).instance_variable_get(:@view)
    count = 0
    view.define_singleton_method(:laid) { |index| (count += 1) && super(index) }
    yield
    count
  ensure
    view.singleton_class.send(:remove_method, :laid)
  end

  def test_typing_lays_out_nothing_of_the_conversation
    clocked = filled
    press(clocked, "a")
    clocked.draw
    count = laid(clocked) do
      ["b", "한", :backspace, :left, :right, :home, :end].each do |key|
        press(clocked, key)
        clocked.jump(0.05)
        clocked.draw
      end
    end

    assert_equal 0, count
    assert_includes clocked.lines.join("\n"), "a"
  end

  def test_typing_lays_out_nothing_while_scrolled_up
    clocked = filled
    press(clocked, :page_up)
    clocked.draw
    clocked.settle

    assert_equal(0, laid(clocked) do
      press(clocked, "b")
      clocked.draw
    end)
  end

  def test_what_comes_or_moves_is_laid_out_anew
    clocked = filled
    clocked.app.receive(answer(99))
    clocked.draw

    assert_includes clocked.lines.join("\n"), "puts 99"
    before = clocked.lines
    press(clocked, :page_up)
    clocked.draw

    refute_equal before, clocked.lines
  end

  # How often +owner+ is asked for +name+ during the block.
  def calls(owner, name)
    count = 0
    probe = Module.new { define_method(name) { |*args, **options| (count += 1) && super(*args, **options, &nil) } }
    owner.singleton_class.prepend(probe)
    yield
    count
  ensure
    probe.send(:remove_method, name)
  end

  # While an answer comes in, all but its last rows stand as they were. Built
  # anew are also the input box and the rows a copy button is put on, here four.
  def test_an_answer_that_grows_builds_only_the_rows_that_changed
    clocked = filled
    text = +"The answer begins. "
    clocked.start_answer
    5.times { clocked.answer(text << "한 word ") && clocked.advance(0.05) }
    frames = 0
    built = calls(TLRuby::TUI::Cells, :line) do
      20.times do
        clocked.answer(text << "more ")
        clocked.jump(0.05)
        clocked.draw
        frames += 1
      end
    end

    assert_includes clocked.lines.join, "more"
    assert_operator built, :<=, frames * 8
  end

  # Cells of the whole screen, with their styles.
  def screen(clocked)
    terminal = clocked.instance_variable_get(:@terminal)
    terminal.buffer.content.map { |cell| [cell.symbol, cell.style] }
  end

  def step(random, number)
    case random.rand(20)
    when 0..5 then ->(c) { press(c, ["a", "한", " ", "x"][number % 4]) }
    when 6 then ->(c) { press(c, :backspace) }
    when 7 then ->(c) { press(c, %i[left right home end][number % 4]) }
    when 8 then ->(c) { press(c, :page_up) }
    when 9 then ->(c) { press(c, :page_down) }
    when 10 then ->(c) { c.app.receive(question(number)) }
    when 11, 12 then ->(c) { c.app.receive(answer(number)) }
    when 13 then ->(c) { press(c, "o", :ctrl) }
    when 14 then ->(c) { press(c, "f", :ctrl, :shift) }
    when 15 then ->(c) { press(c, :esc) }
    when 16
      action = number.even? ? :scroll_up : :scroll_down
      ->(c) { c.app.handle({ type: :mouse, action: action, button: nil, column: 5, row: 5, modifiers: [] }) }
    when 17
      column = random.rand(80)
      row = random.rand(18)
      lambda do |c|
        %i[down up].each do |action|
          c.app.handle({ type: :mouse, action: action, button: :left, column: column, row: row, modifiers: [] })
        end
      end
    when 18
      column = random.rand(80)
      row = random.rand(18)
      ->(c) { c.app.handle({ type: :mouse, action: :moved, button: nil, column: column, row: row, modifiers: [] }) }
    else ->(c) { c.app.handle({ type: :paste, text: "pasted 한글\ntwo" }) }
    end
  end

  # A search takes a few milliseconds of a frame by the real clock. Here it
  # takes one step of each, or all it needs, whatever else the computer does.
  def search_by_steps(clocked, slow)
    now = 0.0
    conversation(clocked).define_singleton_method(:monotonic) { slow ? now += 1.0 : now }
  end

  # Even seeds have a search end within a frame, odd ones over several.
  6.times do |seed|
    define_method(:"test_every_frame_looks_as_if_nothing_was_kept_#{seed}") do
      random = Random.new(seed)
      kept = filled(seed.odd? ? 40 : 12)
      anew = filled(seed.odd? ? 40 : 12)
      [kept, anew].each { |clocked| search_by_steps(clocked, seed.odd?) }
      conversation(anew).define_singleton_method(:rows) do |width, height, at: nil, cacheable: false|
        super(width, height, at: at, cacheable: cacheable && false)
      end
      searched = scrolled = 0
      FRAMES.times do |number|
        act = step(random, number)
        pause = [0.01, 0.05, 0.4].sample(random: random)
        [kept, anew].each do |clocked|
          act.call(clocked)
          clocked.jump(pause)
          clocked.draw
        end

        assert_equal screen(anew), screen(kept), "frame #{number} differs"
        searched += 1 if conversation(kept).searching?
        scrolled += 1 unless conversation(kept).instance_variable_get(:@view).following?
      end

      next if TYPED

      assert_operator searched, :>, 5
      assert_operator scrolled, :>, 20
    end
  end
end
