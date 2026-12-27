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
