# frozen_string_literal: true

require "test_helper"
require "support/tui_session"
require "support/approved_operations"

# REQ-HARNESS-1: a change reaches a file only with proof of what that file
# holds now. Every case runs the real program against the fake model server and
# judges the bytes on disk and the next request.
class HarnessFilesTest < Minitest::Test
  include TUISession
  include ApprovedOperations

  LIB = File.expand_path("../lib", __dir__)

  def setup
    @base = File.realpath(Dir.mktmpdir("tlruby-harness"))
    @home = File.join(@base, "home")
    @cwd = File.join(@base, "work")
    [@home, @cwd].each { |folder| Dir.mkdir(folder) }
  end

  def teardown
    FileUtils.rm_rf(@base)
  end

  # allium:protect-model-overwrites
  def test_whole_writes_need_a_current_read_or_own_write
    put("old.txt", "original\n")
    after_refusal = nil
    requests = converse(
      call("unseen", "write", path: "old.txt", content: "clobbered\n"),
      lambda do |_|
        after_refusal = bytes("old.txt")
        call("create", "write", path: "new.txt", content: "one\n")
      end,
      ->(_) { call("own", "write", path: "new.txt", content: "two\n") },
      call("look", "read", path: "old.txt"),
      call("read_then_write", "write", path: "old.txt", content: "replaced\n"),
      call("own_again", "write", path: "old.txt", content: "again\n"),
      says("done")
    )
    results = results_of(requests)

    assert_equal "original\n", after_refusal, "an unseen file was overwritten"
    assert_refused results.fetch("unseen")
    %w[create own look read_then_write own_again].each { |id| assert_accepted results.fetch(id) }
    assert_equal "two\n", bytes("new.txt")
    assert_equal "again\n", bytes("old.txt")
  end

  # allium:protect-model-overwrites
  def test_incomplete_or_substituted_reads_do_not_authorize_overwrites
    long = (1..3000).map { |number| "line #{number}\n" }.join
    %w[partial paged failed batched substituted blocked].each { |name| put("#{name}.txt", "a\nb\nc\n") }
    put("large.txt", long)
    put("large_part.txt", long)
    write = ->(name) { call("write_#{name}", "write", path: "#{name}.txt", content: "new\n") }
    requests = converse(
      call("r_partial", "read", path: "partial.txt", limit: 1), write.call("partial"),
      call("r_paged1", "read", path: "paged.txt", limit: 1),
      call("r_paged2", "read", path: "paged.txt", offset: 2), write.call("paged"),
      call("r_failed", "read", path: "failed.txt", offset: 99), write.call("failed"),
      calls(["r_batched", "read", { "path" => "batched.txt" }],
            ["w_batched", "write", { "path" => "batched.txt", "content" => "new\n" }]),
      call("r_substituted", "read", path: "substituted.txt"), write.call("substituted"),
      call("r_blocked", "read", path: "blocked.txt"), write.call("blocked"),
      call("r_large1", "read", path: "large.txt", limit: 1000),
      call("r_middle", "read", path: "large.txt", offset: 1001, limit: 1000),
      call("r_large2", "read", path: "large.txt", offset: 2001), write.call("large"),
      call("r_part", "read", path: "large_part.txt"), write.call("large_part"),
      says("done"),
      command: plugin_program(<<~RUBY)
        context.hook("tool_result") do |outcome|
          next unless outcome.call.name == "read" && outcome.call.arguments["path"] == "substituted.txt"

          TLRuby::Tools::Result.text("a hook answered instead of the file")
        end
        context.hook("tool_call") do |call|
          [:deny, "not this one"] if call.name == "read" && call.arguments["path"] == "blocked.txt"
        end
      RUBY
    )
    results = results_of(requests)

    # A long file is told by its name, so that a failure stays readable.
    held = %w[partial paged failed batched substituted blocked large large_part].to_h do |name|
      [name, bytes("#{name}.txt") == long ? "the long text" : bytes("#{name}.txt")]
    end
    assert_equal(
      { "partial" => "a\nb\nc\n", "paged" => "new\n", "failed" => "a\nb\nc\n", "batched" => "a\nb\nc\n",
        "substituted" => "a\nb\nc\n", "blocked" => "a\nb\nc\n", "large" => "new\n", "large_part" => "the long text" },
      held
    )
    %w[write_partial write_failed w_batched write_substituted write_blocked write_large_part].each do |id|
      assert_refused results.fetch(id)
    end

    # A read scheduled beside a write counts once its result has been shown.
    put("later.txt", "a\n")
    converse(
      calls(["r", "read", { "path" => "later.txt" }],
            ["w", "write", { "path" => "later.txt", "content" => "beside\n" }]),
      call("after", "write", path: "later.txt", content: "after delivery\n"),
      says("done")
    )
    assert_equal "after delivery\n", bytes("later.txt")
  end

  # allium:protect-model-overwrites
  def test_a_read_receipt_belongs_to_the_file_not_its_spelling
    put("README", "first\nsecond\nthird")
    File.link(File.join(@cwd, "README"), File.join(@cwd, "other"))
    File.symlink("README", File.join(@cwd, "alias"))
    put("copy", bytes("README"))
    spelling = File.directory?("/proc/self/cwd") ? "/proc/self/cwd/README" : "alias"
    history = TLRuby::Tools::FileHistory
    Dir.chdir(@cwd) do
      seen = history.new
      revision = history.current("README")
      seen.record(history::Page.new("README", revision, 0, 3, 3, ""))
      assert seen.known?(spelling, history.current(spelling))
      refute seen.known?("copy", history.current("copy"))
    end

    requests = converse(
      call("last", "read", path: "other", offset: 3),
      call("first", "read", path: spelling, limit: 1),
      call("gap", "write", path: "README", content: "too soon"),
      call("middle", "read", path: "alias", offset: 2, limit: 1),
      call("copy", "write", path: "copy", content: "another inode"),
      call("joined", "write", path: "other", content: "one\ntwo\nthree"),
      call("again", "read", path: "other", limit: 1),
      call("own", "write", path: "README", content: "kept"),
      says("done")
    )
    results = results_of(requests)
    %w[gap copy].each { |id| assert_refused results.fetch(id) }
    %w[last first middle joined again own].each { |id| assert_accepted results.fetch(id) }
    assert_equal "kept", bytes("other")
    assert File.identical?(File.join(@cwd, "README"), File.join(@cwd, "other"))
    assert_equal "first\nsecond\nthird", bytes("copy")
  end

  # allium:protect-model-overwrites
  def test_fresh_pages_do_not_mix_with_old_ones_through_aliases
    %w[partial exact fuzzy].each do |name|
      put(name, "left\nright = 'old'\n")
      File.link(File.join(@cwd, name), File.join(@cwd, "#{name}-link"))
    end
    requests = converse(
      call("first", "read", path: "partial", limit: 1),
      call("seen_exact", "read", path: "exact"),
      call("seen_fuzzy", "read", path: "fuzzy"),
      lambda do |_|
        %w[partial exact fuzzy].each { |name| put(name, "LEFT\nright = 'old'\n") }
        call("last", "read", path: "partial-link", offset: 2)
      end,
      call("mixed", "write", path: "partial", content: "mixed"),
      call("exact", "edit", path: "exact-link", edits: [{ oldText: "right", newText: "changed" }]),
      call("fuzzy", "edit", path: "fuzzy-link", edits: [{ oldText: "right = ‘old’", newText: "wrong" }]),
      call("fresh", "read", path: "partial", limit: 1),
      call("complete", "write", path: "partial-link", content: "new"),
      says("done")
    )
    results = results_of(requests)
    assert_refused results.fetch("mixed")
    assert_accepted results.fetch("exact")
    assert_match(/changed since/i, text_of(results.fetch("exact")))
    assert_equal "LEFT\nchanged = 'old'\n", bytes("exact")
    assert_refused results.fetch("fuzzy")
    assert_equal "LEFT\nright = 'old'\n", bytes("fuzzy")
    assert_accepted results.fetch("complete")
    assert_equal "new", bytes("partial")
  end

  # allium:protect-model-overwrites
  def test_only_a_lossless_read_counts_as_seeing_the_file
    put("invalid", "a\n\xffb\nc".b)
    put("valid", "a\n\uFFFDb\nc")
    requests = converse(
      call("bad", "read", path: "invalid", limit: 2),
      call("last", "read", path: "invalid", offset: 3),
      call("whole", "write", path: "invalid", content: "lost bytes"),
      call("seen", "read", path: "valid"),
      call("allowed", "write", path: "valid", content: "new text"),
      says("done")
    )
    results = results_of(requests)
    assert_includes text_of(results.fetch("bad")), "\uFFFDb"
    assert_refused results.fetch("whole")
    assert_equal "a\n\xffb\nc".b, bytes("invalid").b
    assert_accepted results.fetch("allowed")
    assert_equal "new text", bytes("valid")
  end

  # allium:protect-model-overwrites
  def test_selected_file_tools_do_not_depend_on_excluded_tools
    put("file", "first second")
    edits = [{ oldText: "second", newText: "third" }]
    requests = converse(call("change", "edit", path: "file", edits: edits), says("done"),
                        args: %w[--tools edit])

    assert_accepted results_of(requests).fetch("change")
    assert_equal "first third", bytes("file")
    writing = converse(call("write", "write", path: "file", content: "unseen"), says("done"),
                       args: %w[--tools write])
    assert_refused results_of(writing).fetch("write")
    assert_equal "first third", bytes("file")
  end

  # allium:protect-model-overwrites
  def test_stale_exact_edits_warn_and_fuzzy_edits_fail
    text = "alpha = 1\nbeta = 'two'\ntwin\nmiddle\ntwin\ntail = 3\n"
    changed = text.sub("tail = 3", "tail = 4")
    %w[exact fuzzy absent overlapping].each { |name| put("#{name}.txt", text) }
    looks = %w[exact fuzzy absent overlapping].map { |n| ["r_#{n}", "read", { "path" => "#{n}.txt" }] }
    edit = lambda do |name, old, new|
      call("e_#{name}", "edit", path: "#{name}.txt", edits: [{ oldText: old, newText: new }])
    end
    requests = converse(
      calls(*looks),
      lambda do |_|
        %w[exact fuzzy absent overlapping].each { |name| put("#{name}.txt", changed) }
        edit.call("exact", "alpha = 1", "alpha = 10")
      end,
      # Typographic quotes: only fuzzy matching finds this text.
      edit.call("fuzzy", "beta = \u2018two\u2019", "beta = 'six'"),
      edit.call("absent", "gamma = 9", "gamma = 8"),
      edit.call("overlapping", "twin", "single"),
      call("whole", "write", path: "exact.txt", content: "from memory\n"),
      says("done")
    )
    results = results_of(requests)

    assert_equal changed.sub("alpha = 1", "alpha = 10"), bytes("exact.txt"), "the unrelated change was lost"
    %w[fuzzy absent overlapping].each do |name|
      assert_equal changed, bytes("#{name}.txt"), "#{name} edit of a stale file changed it"
      assert results.fetch("e_#{name}").fetch("is_error"), "#{name} edit was reported as done"
    end
    assert_accepted results.fetch("e_exact")
    assert_match(/changed|stale/i, text_of(results.fetch("e_exact")), "no staleness warning")
    assert_refused results.fetch("whole")
  end

  # allium:protect-model-overwrites
  def test_replacing_a_symlink_target_is_stale_across_both_spellings
    %w[direct via].each do |name|
      put(name, "left\nright\n")
      File.symlink(name, File.join(@cwd, "#{name}-alias"))
    end
    change = [{ oldText: "left", newText: "new" }]
    requests = converse(
      call("direct", "read", path: "direct"),
      call("via", "read", path: "via-alias"),
      lambda do |_|
        %w[direct via].each do |name|
          put("other", "left\nexternal\n")
          File.rename(File.join(@cwd, "other"), File.join(@cwd, name))
        end
        call("first", "edit", path: "direct-alias", edits: change)
      end,
      call("second", "edit", path: "via", edits: change),
      says("done")
    )
    %w[first second].each { |id| assert_match(/changed since/i, text_of(results_of(requests).fetch(id))) }
    %w[direct via].each { |name| assert_equal "new\nexternal\n", bytes(name) }
  end

  # allium:protect-model-overwrites
  def test_a_self_overlapping_match_is_not_unique_in_a_stale_file
    put("repeated", "aaaa\nbefore")
    requests = converse(
      call("look", "read", path: "repeated"),
      lambda do |_|
        put("repeated", "aaaa\nafter")
        call("replace", "edit", path: "repeated", edits: [{ oldText: "aaa", newText: "x" }])
      end,
      says("done")
    )
    assert results_of(requests).fetch("replace").fetch("is_error")
    assert_equal "aaaa\nafter", bytes("repeated")
  end

  # allium:protect-model-overwrites
  def test_recheck_the_actual_target_inside_the_queue_and_before_commit
    %w[same.txt swap_a.txt swap_b.txt rewritten.txt unseen_b.txt linked.txt unseen_c.txt].each do |name|
      put(name, "#{name[0, 4]}-1\n")
    end
    File.symlink(File.join(@cwd, "swap_a.txt"), File.join(@cwd, "swap.txt"))
    looks = %w[same swap rewritten linked].map { |n| ["r_#{n}", "read", { "path" => "#{n}.txt" }] }
    requests = converse(
      calls(*looks),
      call("w_same", "write", path: "same.txt", content: "model\n"),
      call("w_swap", "write", path: "swap.txt", content: "model\n"),
      call("w_created", "write", path: "created.txt", content: "model\n"),
      call("w_rewritten", "write", path: "rewritten.txt", content: "model\n"),
      call("w_linked", "write", path: "linked.txt", content: "model\n"),
      says("done"),
      # The hooks act after the call was prepared and before the tool writes.
      command: plugin_program(<<~RUBY)
        context.hook("tool_call") do |call|
          next unless call.name == "write" && call.arguments["path"] == "rewritten.txt"

          call.arguments.merge("path" => "unseen_b.txt")
        end
        context.hook("tool_execute") do |call|
          next unless call.name == "write"

          case call.arguments["path"]
          when "same.txt"
            time = File.mtime("same.txt")
            File.binwrite("same.txt", "SAME-2\\n")
            File.utime(time, time, "same.txt")
          when "swap.txt"
            File.unlink("swap.txt")
            File.symlink(File.expand_path("swap_b.txt"), "swap.txt")
          when "created.txt"
            File.binwrite("created.txt", "somebody else\\n")
          when "linked.txt"
            File.unlink("linked.txt")
            File.link("unseen_c.txt", "linked.txt")
          end
        end
      RUBY
    )
    results = results_of(requests)

    assert_equal(
      { "same.txt" => "SAME-2\n", "swap_a.txt" => "swap-1\n", "swap_b.txt" => "swap-1\n",
        "created.txt" => "somebody else\n", "unseen_b.txt" => "unse-1\n", "rewritten.txt" => "rewr-1\n",
        "unseen_c.txt" => "unse-1\n" },
      %w[same.txt swap_a.txt swap_b.txt created.txt unseen_b.txt rewritten.txt unseen_c.txt]
        .to_h { |name| [name, bytes(name)] }
    )
    %w[w_same w_swap w_created w_rewritten w_linked].each { |id| assert_refused results.fetch(id) }
  end

  # allium:protect-model-overwrites
  def test_a_grant_does_not_move_to_another_already_read_file
    %w[first second third fourth].each { |name| put(name, "same bytes\n") }
    File.symlink("first", File.join(@cwd, "alias"))
    requests = converse(
      calls(*%w[first second third fourth].map { |name| ["r_#{name}", "read", { "path" => name }] }),
      call("swap", "write", path: "alias", content: "not approved for second"),
      call("link", "edit", path: "third", edits: [{ oldText: "same", newText: "different" }]),
      says("done"),
      command: plugin_program(<<~RUBY)
        context.hook("tool_execute") do |call|
          case call.name
          when "write"
            File.unlink("alias")
            File.symlink("second", "alias")
          when "edit"
            File.unlink("third")
            File.link("fourth", "third")
          end
        end
      RUBY
    )

    assert_equal ["same bytes\n"] * 4, %w[first second third fourth].map { |name| bytes(name) }
    %w[swap link].each { |name| assert_refused results_of(requests).fetch(name) }
  end

  # allium:protect-model-overwrites
  def test_a_grant_is_rechecked_after_the_diff_even_if_two_names_open_the_same_file
    put("one", "untouched\n")
    File.link(File.join(@cwd, "one"), File.join(@cwd, "two"))
    File.symlink("one", File.join(@cwd, "alias"))
    requests = converse(
      call("seen", "read", path: "alias"),
      call("late", "write", path: "alias", content: "changed"),
      says("done"),
      command: plugin_program(<<~RUBY)
        require "tlruby/tools/edit_diff"
        describe = TLRuby::Tools::EditDiff.method(:describe)
        TLRuby::Tools::EditDiff.define_singleton_method(:describe) do |*arguments|
          File.unlink("alias")
          File.symlink("two", "alias")
          describe.call(*arguments)
        end
      RUBY
    )

    assert_equal "untouched\n", bytes("one")
    assert_refused results_of(requests).fetch("late")
  end

  # allium:protect-model-overwrites
  def test_a_failed_result_cannot_promote_a_write_or_edit_receipt
    put("original", "first line")
    requests = converse(
      call("look", "read", path: "original"),
      call("edit", "edit", path: "original", edits: [{ oldText: "first", newText: "changed" }]),
      call("check_edit", "write", path: "original", content: "overwritten"),
      call("create", "write", path: "new", content: "published"),
      ->(_) { call("check_write", "write", path: "new", content: "overwritten") },
      says("done"),
      command: plugin_program(<<~RUBY)
        context.hook("tool_result") do |outcome|
          next unless %w[create edit].include?(outcome.call.id)

          TLRuby::Tools::Result.text("The hook reported failure", is_error: true)
        end
      RUBY
    )

    results = results_of(requests)
    %w[edit create].each { |id| assert results.fetch(id).fetch("is_error") }
    %w[check_edit check_write].each { |id| assert_refused results.fetch(id) }
    assert_equal "changed line", bytes("original")
    assert_equal "published", bytes("new")
  end

  # allium:protect-model-overwrites
  def test_a_delivered_edit_keeps_a_whole_read_current
    put("original", "first line")
    requests = converse(
      call("look", "read", path: "original"),
      call("edit", "edit", path: "original", edits: [{ oldText: "first", newText: "changed" }]),
      call("after", "write", path: "original", content: "rewritten"),
      says("done")
    )
    %w[look edit after].each { |id| assert_accepted results_of(requests).fetch(id) }
    assert_equal "rewritten", bytes("original")
  end

  # allium:protect-model-overwrites
  def test_failed_writes_and_session_changes_never_grant_an_overwrite
    put("twice.txt", "a\n")
    requests = converse(
      call("look", "read", path: "twice.txt"),
      lambda do |_|
        put("twice.txt", "b\n")
        call("first", "write", path: "twice.txt", content: "model\n")
      end,
      call("second", "write", path: "twice.txt", content: "model\n"),
      call("broken", "write", path: "broken.txt", content: "model\n"),
      ->(_) { call("retry", "write", path: "broken.txt", content: "model\n") },
      says("done"),
      command: plugin_program(<<~RUBY)
        failed = false
        context.hook("tool_execute") do |call|
          next unless call.arguments["path"] == "broken.txt" && !failed

          failed = true
          File.binwrite("broken.txt", "somebody else\\n")
          raise "the write broke"
        end
      RUBY
    )
    results = results_of(requests)
    held = { "refused write" => bytes("twice.txt"), "failed write" => bytes("broken.txt") }
    refusals = %w[first second broken retry].to_h { |id| [id, results.fetch(id)] }

    # Reopening, forking, /new and /rewind all start without the earlier proofs.
    %w[--continue --fork].each do |way|
      held[way], refusals[way] = after_reopening(way)
    end
    %w[/new /rewind].each do |way|
      held[way], refusals[way] = after_screen_change(way)
    end

    assert_equal({ "refused write" => "b\n", "failed write" => "somebody else\n", "--continue" => "kept\n",
                   "--fork" => "kept\n", "/new" => "kept\n", "/rewind" => "kept\n" }, held)
    refusals.each { |way, result| assert result.fetch("is_error"), "#{way} was reported as done" }
    refusals.except("broken").each_value { |result| assert_refused result }
  end

  private

  # What a write does to a file that only the saved session had read.
  def after_reopening(way)
    name = "#{way.delete("-")}.txt"
    put(name, "kept\n")
    FileUtils.rm_rf(File.join(@home, ".tlruby/agent/sessions"))
    converse(call("seen", "read", path: name), says("read it"))
    arguments = way == "--fork" ? [way, saved_session] : [way]
    again = converse(call("reuse", "write", path: name, content: "model\n"), says("done"), args: arguments)
    [bytes(name), results_of(again).fetch("reuse")]
  end

  # The same after the conversation changes under the running screen.
  def after_screen_change(way)
    name = "screen_#{way.delete("/")}.txt"
    put(name, "kept\n")
    replies = [call("seen", "read", path: name), says("read-it"),
               call("reuse", "write", path: name, content: "model\n"), says("tried-it")]
    with_screen(*replies, home: @home, project: @cwd) do |screen, server, _|
      ready(screen)
      ask(screen, "look")
      answered(screen, "read-it")
      ask(screen, way)
      if way == "/rewind"
        screen.wait_for("→ look")
        screen.key(:enter)
        screen.wait_gone("→ look")
        screen.key(:enter)
      else
        screen.wait_gone("read-it")
        ask(screen, "write it")
      end
      answered(screen, "tried-it")

      return [bytes(name), results_of(server.requests).fetch("reuse")]
    end
  end

  def put(name, content) = File.binwrite(File.join(@cwd, name), content)

  def bytes(name) = File.binread(File.join(@cwd, name)).force_encoding(Encoding::UTF_8)

  # Authorize only the exact mutation so file receipts, not the absence
  # of an approval screen, decide whether the model can replace a file.
  def calls(*operations, pause: nil)
    operations.each do |id, tool, arguments|
      next unless %w[write edit].include?(tool)

      final = id == "w_rewritten" ? arguments.merge("path" => "unseen_b.txt") : arguments
      approve_operation(@home, @cwd, tool, final)
    end
    super
  end

  def call(id, tool, **arguments) = calls([id, tool, arguments.transform_keys(&:to_s)])

  # Runs one prompt through the real program, the model saying +replies+ in turn.
  def converse(*replies, args: [], command: FakeLLM::EXE)
    FakeLLM.run(*replies) do |url, server|
      out, err, status = FakeLLM.tlruby(url, *args, "-p", "go", home: @home, chdir: @cwd, command: command)
      assert status.success?, "#{out}\n#{err}"
      server.requests
    end
  end

  # exe/tlruby with a plugin whose apply method is +body+.
  def plugin_program(body)
    path = File.join(@base, "tlruby_with_hooks")
    File.write(path, <<~RUBY, perm: 0o755)
      #!/usr/bin/env ruby
      require #{File.join(LIB, "tlruby").dump}
      class HarnessHooks
        def name = "harness-hooks"
        def apply(context)
      #{body}
        end
      end
      exit TLRuby::CLI.run(ARGV, plugins: [HarnessHooks.new])
    RUBY
    path
  end

  def saved_session
    Dir.glob(File.join(@home, ".tlruby/agent/sessions/**/*.jsonl")).fetch(0)
  end

  # Every tool result the model was shown, by the id of its call.
  def results_of(requests)
    requests.flat_map { |request| request.json.fetch("messages") }
            .flat_map { |message| message["content"].is_a?(Array) ? message["content"] : [] }
            .select { |block| block["type"] == "tool_result" }
            .to_h { |block| [block.fetch("tool_use_id"), { "is_error" => false }.merge(block)] }
  end

  def text_of(result)
    content = result.fetch("content")
    content.is_a?(String) ? content : content.filter_map { |block| block["text"] }.join
  end

  def assert_accepted(result) = refute(result.fetch("is_error"), text_of(result))

  # An error that asks for a read and claims no replacement.
  def assert_refused(result)
    assert result.fetch("is_error"), "reported as done: #{text_of(result)}"
    assert_match(/\bread\b/i, text_of(result), "no instruction to read the file again")
    refute_match(/Successfully/, text_of(result))
  end
end
