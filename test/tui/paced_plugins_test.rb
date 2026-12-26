# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"

# Where the even pace of an answer and the rows of work meet what plugins do:
# content a hook puts in the place of what arrived, places and replaced parts
# of the status row, and what is noted while a frame is drawn.
class PacedPluginsTest < Minitest::Test
  SENTENCE = "alpha bravo charlie delta echo foxtrot golf hotel india juliett"
  INSTEAD = "kilo lima mike"

  Named = Struct.new(:name, :applying) do
    def apply(context) = applying.call(context)
  end

  # Draws a status row that leaves out what is running.
  class Bare
    def draw(given) = TLRuby::TUI::Parts::Drawn.new(rows: [[["BAR #{given.model}"[0, given.width], :dim]]], cursor: nil)
  end

  # Draws what is running, as the built-in one does.
  class Told
    def draw(given) = TLRuby::TUI::Parts::Drawn.new(rows: [[["TOLD ", :dim], *given.lead]], cursor: nil)
  end

  def setup
    report = ->(_where, owner, text, _error, _data) { @clocked&.app&.notice("#{owner}: #{text}", :error) }
    # The clock stands still: how fast the machine is must not switch a plugin of
    # these tests off. What a plugin may take is judged where the clock is told.
    @kernel = TLRuby::Kernel.new(warnings: StringIO.new, registry: TLRuby::Registry.new(report, clock: -> { 0.0 }))
  end

  def plugin(name, &applying) = @kernel.load(Named.new(name, applying))

  def plugged(**app) = ClockedApp.new(registry: @kernel.registry, **app)

  # An app whose answer has arrived and is not all shown yet.
  def streaming(clocked = ClockedApp.new)
    clocked.start_answer
    clocked.draw
    clocked.answer(SENTENCE)
    clocked.advance(0.03)
    refute_includes screen(clocked), "juliett", "nothing was still waiting"
    clocked
  end

  def screen(clocked) = clocked.lines.join("\n")

  def ended(clocked, *content)
    message = TLRuby::LLM::AssistantMessage.new(model: ClockedApp::MODEL, content: content, stop_reason: "stop")
    clocked.app.receive(TLRuby::Agent::Event.new(type: "message_end", message: message))
    clocked.settle
    clocked
  end

  def copy_source(clocked) = clocked.app.instance_variable_get(:@transcript).last_answer.call

  def test_content_put_in_the_place_of_an_answer_while_it_appears_replaces_all_of_it
    clocked = ended(streaming, TLRuby::LLM::Text.new(INSTEAD))

    assert_includes screen(clocked), INSTEAD
    refute_includes screen(clocked), "alpha"
    assert_equal INSTEAD, copy_source(clocked)
  end

  def test_content_that_goes_on_from_the_answer_is_added_to_it
    clocked = ended(streaming, TLRuby::LLM::Text.new("#{SENTENCE} kilo"))

    assert_includes screen(clocked), "#{SENTENCE} kilo"
    assert_equal 1, screen(clocked).scan("alpha").size
  end

  def test_an_answer_that_was_taken_out_leaves_nothing_of_itself
    clocked = ended(streaming)

    refute_includes screen(clocked), "alpha"
  end

  def test_thinking_that_was_taken_out_leaves_the_answer_in_its_place
    clocked = ClockedApp.new
    clocked.start_answer
    message = TLRuby::LLM::AssistantMessage.new(model: ClockedApp::MODEL,
                                                content: [TLRuby::LLM::Thinking.new(SENTENCE)])
    clocked.app.receive(TLRuby::Agent::Event.new(type: "message_update", message: message))
    clocked.settle
    ended(clocked, TLRuby::LLM::Text.new(INSTEAD))

    assert_includes screen(clocked), INSTEAD
    refute_includes screen(clocked), "alpha"
    assert_equal 1, screen(clocked).scan(INSTEAD).size
  end

  def test_what_is_noted_while_a_frame_is_drawn_comes_after_all_the_text_said_before_it
    @clocked = streaming(plugged)
    plugin("broken") { |c| c.screen.place(:status_items) { |_s, _w, _r| raise "no room here" } }
    @clocked.advance(0.01)
    @clocked.draw
    # The frame after the one that noted it, long before all the text was due.
    @clocked.advance(0.01)
    @clocked.draw

    assert_includes screen(@clocked), "juliett"
    assert_operator @clocked.row_of("juliett"), :<, @clocked.row_of("no room here")
  end

  def test_the_key_stays_on_a_narrow_screen_with_items_of_a_plugin_in_the_status_row
    plugin("branch") { |c| c.screen.place(:status_items) { |_s, _w, _r| [[["a-branch-name", :dim]]] } }
    clocked = running(plugged(cols: 40, profile: "work"))

    assert_shown clocked, "Thinking", "esc to interrupt", "profile work"
  end

  def test_the_key_stays_where_a_replaced_status_row_leaves_out_what_is_running
    plugin("bar") { |c| c.screen.replace(:status_line, version: 1, with: Bare.new) }
    [80, 40].each do |cols|
      clocked = running(plugged(cols: cols))

      assert_shown clocked, "BAR claude-opus-5-5", "Thinking", "esc to interrupt"
      assert_equal 1, screen(clocked).scan("Thinking").size
    end
  end

  def test_the_key_of_a_wait_stays_where_a_replaced_status_row_leaves_it_out
    plugin("bar") { |c| c.screen.replace(:status_line, version: 1, with: Bare.new) }
    clocked = plugged(cols: 40)
    clocked.app.receive(TLRuby::Agent::Event.new(type: "limit_wait_start", resets_at: Time.now + 3600))
    clocked.settle

    assert_shown clocked, "BAR", "esc to stop waiting", "Resumes at"
  end

  def test_a_replaced_status_row_that_tells_the_key_gets_no_row_above_it
    plugin("told") { |c| c.screen.replace(:status_line, version: 1, with: Told.new) }
    clocked = running(plugged)

    assert_shown clocked, "TOLD", "esc to interrupt"
    assert_equal 1, screen(clocked).scan("esc to interrupt").size
  end

  def test_words_of_a_plugin_are_shown_on_a_row_of_work_that_names_its_key
    plugin("words") { |c| c.screen.effect(:status_words) { |_scene| [["Polishing", :tool]] } }
    [80, 30].each do |cols|
      clocked = running(plugged(cols: cols))

      assert_shown clocked, "Polishing", "esc to interrupt"
      refute_includes screen(clocked), "Thinking"
    end
  end

  private

  # As after a prompt was sent: the app has a run under way.
  def running(clocked)
    clocked.app.instance_variable_set(:@running, true)
    clocked.start_answer
    clocked.settle
    clocked
  end

  def assert_shown(clocked, *words)
    words.each { |said| assert_includes screen(clocked), said }
  end
end
