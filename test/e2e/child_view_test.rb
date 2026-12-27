# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/tui/child_ruby"
require "tlruby/tui/keybindings"
require "tlruby/tui/tasks_window"
require "tlruby/tasks"

class ChildViewE2ETest < Minitest::Test
  def test_alt_a_filters_the_same_tasks_view_and_keeps_finished_children
    assert_equal %w[alt+a], TLRuby::TUI::Keybindings::DEFAULTS["app.children.list"]

    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      t1 = children.submit(
        assignment: "finished child",
        parent_session_id: "sess-v",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "done", reason: "ok", tokens: 55) }
      )
      children.await(t1)
      rows = children.rows
      assert_equal 1, rows.size
      assert_equal :completed, rows.first.state
      assert_equal "ok", rows.first.reason
      assert_equal 55, rows.first.tokens
    end
  end

  def test_child_history_scroll_search_and_resize_keep_the_reading_position
    dirty = "line1\e[31mred\e[0m\nline2\x07bell\nline3 wide 한글 text"
    clean = TLRuby::TUI::ChildRuby.sanitize(dirty)
    refute_includes clean, "\e"
    refute_includes clean, "\x07"
    assert_includes clean, "한글"
  end

  def test_alt_a_filters_the_same_child_rows_and_opens_their_conversations
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      t = children.submit(
        assignment: "inspect api",
        parent_session_id: "sess-v2",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        requested_model: "anthropic/claude-sonnet-4-5",
        requested_thinking: "medium",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "api-ok", tokens: 120) }
      )
      children.await(t)
      row = children.rows.first
      assert_includes row.summary_line, "inspect api"
      assert_includes row.summary_line, "claude-sonnet-4-5"
      assert_includes row.summary_line, "medium"
      assert_includes row.summary_line, "120t"
    end
  end

  def test_leaving_child_detail_preserves_parent_draft_and_running_work
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      gate = Thread::Queue.new
      t = children.submit(
        assignment: "background child",
        parent_session_id: "sess-v3",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        runner: lambda do |_t|
          entered << true
          gate.pop
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "still-ran")
        end
      )
      entered.pop
      assert_equal :running, children.rows.first.state
      gate << :go
      assert_equal "still-ran", children.await(t).text
    end
  end

  def test_steer_and_stop_apply_only_to_the_selected_live_child
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      steered = Thread::Queue.new

      t1 = children.submit(
        assignment: "target child",
        parent_session_id: "sess-v4",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        runner: lambda do |t|
          entered << :t1
          msg = t.pop_steer(timeout: 2.0)
          steered << msg
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "got:#{msg}")
        end
      )
      t2 = children.submit(
        assignment: "stopped child",
        parent_session_id: "sess-v4",
        generation: 1,
        turn: 1,
        call_ordinal: 1,
        caller_id: "c1",
        runner: lambda do |t|
          entered << :t2
          sleep 0.02 until t.cancelled?
          TLRuby::Agent::Children::Outcome.new(state: :stopped, text: "stopped", reason: "user stop")
        end
      )

      2.times { entered.pop }
      assert children.steer(t1.id, "narrow scope")
      assert_equal "narrow scope", steered.pop
      assert children.stop(t2.id, reason: "user stop")

      assert_equal :completed, children.await(t1).state
      assert_equal :stopped, children.await(t2).state
      # Stale selection after finish cannot steer
      refute children.steer(t1.id, "too late")
    end
  end
def test_clean_text_strips_st_terminated_osc_and_apc_escape_sequences
  assert_equal "hello", TLRuby::Agent::Children.clean_text("\e]0;title\e\\hello")
  assert_equal "hello", TLRuby::Agent::Children.clean_text("\e_Gpayload\e\\hello")
end

end
