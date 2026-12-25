# frozen_string_literal: true

require "test_helper"
require "support/session_records"
require "tlruby/session/branches"
require "tlruby/tui/pickers"

class SessionBranchesTest < Minitest::Test
  include SessionRecords

  def branches = TLRuby::Session::Branches

  # u1 - a1 - u2 - a2, and a second question after a1, which is the newest.
  def forked
    [spoken("u1", nil, "user", words("one")), spoken("a1", "u1", "assistant", words("first"), stopReason: "stop"),
     spoken("u2", "a1", "user", words("two")), spoken("a2", "u2", "assistant", words("second"), stopReason: "stop"),
     spoken("u3", "a1", "user", words("instead"))]
  end

  def drawn(entries, **options)
    branches.rows(entries, **options).map { |row| "#{row.lead}#{"• " if row.on_path}#{row.text}" }
  end

  def test_the_branch_in_use_comes_first_and_the_branches_are_drawn
    assert_equal ["• user: one", "• assistant: first", "├─ • user: instead", "└─ user: two",
                  "      assistant: second"], drawn(forked)
  end

  def test_bookkeeping_and_answers_of_tool_calls_alone_are_left_out
    call = { "type" => "toolCall", "id" => "c", "name" => "read",
             "arguments" => { "path" => "/home/u/a.rb", "offset" => 2, "limit" => 3 } }
    entries = [spoken("u1", nil, "user", words("q")),
               record("model_change", "m1", "u1", provider: "a", modelId: "b"),
               spoken("a1", "m1", "assistant", [call], stopReason: "toolUse"),
               spoken("t1", "a1", "toolResult", words("r"), toolCallId: "c", toolName: "read"),
               record("label", "l1", "t1", targetId: "u1", label: "시작")]

    assert_equal ["• [시작] user: q", "• [read: ~/a.rb:2-4]"], drawn(entries, home: "/home/u")
  end

  def test_the_path_to_an_entry_ends_at_it_even_in_a_file_that_goes_round
    entries = [record("custom", "a", "b"), record("custom", "b", "a")]

    assert_equal %w[b a], branches.path_to(entries, "a").map { |entry| entry["id"] }
    assert_empty branches.path_to(entries, "none")
  end

  def test_the_users_messages_of_every_branch_are_offered_to_fork_from
    assert_equal [%w[u1 one], %w[u2 two], %w[u3 instead]], branches.user_messages(forked)
  end

  def test_going_to_a_message_of_the_users_goes_before_it_and_gives_its_text
    assert_equal %w[a1 two], branches.target(forked, "u2")
    assert_equal [nil, "one"], branches.target(forked, "u1")
    assert_equal ["a2", nil], branches.target(forked, "a2")
    assert_raises(TLRuby::Session::Error) { branches.target(forked, "none") }
  end

  def test_a_fork_from_the_first_message_holds_nothing_yet
    source = TLRuby::Session::Store.new(cwd: "/work", entries: forked)
    made, text = branches.fork(source, "u1", cwd: "/work", warnings: $stderr)

    assert_empty made.entries
    assert_equal "one", text
    assert_equal 5, source.entries.size
  end

  def test_only_a_message_of_the_users_can_be_forked_from
    source = TLRuby::Session::Store.new(cwd: "/work", entries: forked)

    %w[a1 none].each do |id|
      error = assert_raises(TLRuby::Session::Error) { branches.fork(source, id, cwd: "/work", warnings: $stderr) }

      assert_equal "Invalid entry ID for forking: #{id}", error.message
    end
  end

  def test_the_tree_list_starts_at_the_entry_in_use_and_drops_the_branches_while_searching
    picker = TLRuby::TUI::Pickers.branches(branches.rows(forked))

    assert_equal "u3", picker.selected.value
    assert_includes picker.rows.map { |row| row.map(&:first).join }, "  └─ user: two"
    picker.type("two")

    assert_equal "→ user: two", picker.rows.fetch(2).map(&:first).join
  end

  def test_the_other_lists_start_where_one_would_look_first
    levels = TLRuby::TUI::Pickers.thinking(%w[off low high], current: "high")

    assert_equal "high", levels.selected.value
    assert_equal "u3", TLRuby::TUI::Pickers.forks(branches.user_messages(forked)).selected.value
  end
end
