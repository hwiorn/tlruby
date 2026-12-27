# frozen_string_literal: true

require "test_helper"
require "json"
require "support/images"
require "support/fake_llm"
require "tlruby"
require "tlruby/agent/loop"
require "tlruby/cli/resources"
require "tlruby/session/store"
require "tlruby/llm/plugin"
require "tlruby/tools/read"
require "tlruby/tools/edit"
require "tlruby/tools/write"
require "tlruby/tools/bash"
require "tlruby/tools/find"
require "tlruby/tools/ls"
require "tlruby/tools/grep"

class SpillTest < Minitest::Test
  Tools = TLRuby::Tools
  LLM = TLRuby::LLM
  MAX = 12 * 1024

  class Probe
    attr_reader :name

    def initialize(name, &produce)
      @name = name
      @produce = produce
    end

    def description = "Produces a fixture result"
    def parameters = { "type" => "object", "properties" => {} }
    def changed_path(_arguments) = nil
    def execute(_arguments, signal:) = @produce.call(signal)
  end

  class Register
    def initialize(tools, &configure)
      @tools = tools
      @configure = configure
    end

    def name = "spill-fixtures"

    def apply(context)
      @tools.each { |tool| context.tool(tool) }
      @configure&.call(context)
    end
  end

  def setup
    @old = ENV["TMPDIR"]
    @cwd = File.realpath(Dir.mktmpdir("tlruby-spill"))
    @tmp = File.join(@cwd, "outputs")
    Dir.mkdir(@tmp, 0o700)
    ENV["TMPDIR"] = @tmp
    @bash = Tools::Bash.new(cwd: @cwd, tmp_dir: @tmp)
  end

  def teardown
    @bash.close
    ENV["TMPDIR"] = @old
    FileUtils.remove_entry(@cwd)
  end

  def pipeline(*tools, &configure)
    kernel = TLRuby::Kernel.new
    kernel.load(Tools::Pipeline::Plugin.new)
    kernel.load(Register.new(tools, &configure))
    kernel.service("tools").tap(&:start_files)
  end

  def run_call(line, name, arguments = {}, signal: nil)
    line.call(LLM::ToolCall.new(id: "tool", name: name, arguments: arguments.transform_keys(&:to_s)), signal: signal)
  end

  def text(result) = result.content.grep(LLM::Text).map(&:text).join

  def saved(result)
    path = result.details[:fullOutputPath]
    assert path && File.file?(path), "the selected output was not saved: #{text(result)[-130..]}"
    assert_equal @tmp, File.dirname(path)
    assert_equal 0o600, File.stat(path).mode & 0o777
    assert_equal Process.euid, File.stat(path).uid
    assert_includes text(result), path
    assert_equal path, text(result)[%r{#{Regexp.escape(@tmp)}/[^\s\]"]+}]
    assert_operator text(result).bytesize, :<=, MAX
    assert_predicate text(result), :valid_encoding?
    File.read(path)
  end

  def test_spill_threshold_counts_all_text_but_preserves_images_and_errors
    picture = LLM::Image.new(data: [TestImages.png(1, 1)].pack("m0"), mime_type: "image/png")
    [MAX - 1, MAX, MAX + 1].each do |size|
      first = "한" * 2000
      last = "a" * (size - first.bytesize - 6) + "끝쪽"
      tool = Probe.new("sample") do
        Tools::Result.new([LLM::Text.new(first), picture, LLM::Text.new(last)], is_error: true)
      end
      result = run_call(pipeline(tool), "sample")
      assert result.is_error
      assert_equal [picture.data], result.content.grep(LLM::Image).map(&:data)
      if size <= MAX
        assert_equal first + last, text(result)
        assert_empty Dir.children(@tmp)
      else
        assert_equal first + last, saved(result)
        assert_equal 1, Dir.children(@tmp).size
      end
    end
  end

  def test_model_budget_preserves_short_results_with_many_lines_and_wide_matches
    line = pipeline(Tools::Read.new(cwd: @cwd), Tools::Grep.new(cwd: @cwd), @bash)
    body = (1..2300).map { |number| "#{number}\n" }.join
    File.write(File.join(@cwd, "short"), body)
    wide = "needle " + "x" * 11_000
    File.write(File.join(@cwd, "wide"), wide)
    read = run_call(line, "read", { path: "short" })
    grep = run_call(line, "grep", { path: "wide", pattern: "needle" })
    bash = run_call(line, "bash", { command: "seq 1 2300" })
    expected = [body, "wide:1: #{wide}", body]
    shown = [read, grep, bash].map { |result| text(result) }
    assert_equal expected.map(&:bytesize), shown.map(&:bytesize)
    assert_equal expected, shown
    assert_empty Dir.children(@tmp)
  end

  def test_builtins_preserve_full_selected_output_before_display_cuts
    line = pipeline(Tools::Read.new(cwd: @cwd), @bash, Tools::Grep.new(cwd: @cwd),
                    Tools::Ls.new(cwd: @cwd), Tools::Find.new(cwd: @cwd))
    wanted = (1..3_000).map { |i| "row-#{i} #{'a' * 26}" }.join("\n")
    File.write(File.join(@cwd, "long.txt"), "not selected\n#{wanted}\nnot selected")
    read = run_call(line, "read", { path: "long.txt", offset: 2, limit: 3000 })
    assert_equal wanted, saved(read)
    grep = "needle #{'g' * 64_000} LAST-MATCH"
    File.write(File.join(@cwd, "matches.txt"), "#{grep}\nneedle hidden\n")
    matches = run_call(line, "grep", { path: "matches.txt", pattern: "needle", limit: 1 })
    assert_equal "matches.txt:1: #{grep}", saved(matches)
    assert_includes text(matches), "limit"
    folder = File.join(@cwd, "names")
    Dir.mkdir(folder)
    names = 505.times.map do |i|
      name = format("%05d-", i) + "f" * 130
      File.write(File.join(folder, name), "")
      name
    end
    listing = run_call(line, "ls", { path: "names", limit: 500 })
    assert_equal names.take(500), saved(listing).split("\n")
    found = run_call(line, "find", { path: "names", pattern: "*", limit: 600 })
    assert_equal names, saved(found).split("\n").sort
    bash = run_call(line, "bash", { command: "seq 1 25000; exit 3" })
    assert_equal (1..25_000).map { |i| "#{i}\n" }.join, saved(bash)
    assert bash.is_error
    assert_includes text(bash), "Command exited with code 3"
  end

  def test_mcp_plugin_and_hook_results_use_the_same_final_bound
    known = "SPLIT-VALUE-UNIQUE-111"
    TLRuby::KeyMask::SHARED.add(known)
    wrong = File.join(@cwd, "unrelated")
    File.write(wrong, "safe")
    plugin = Probe.new("mcp_fixture") do
      Tools::Result.new([LLM::Text.new("SPLIT-VALUE-"), LLM::Text.new("UNIQUE-111" + "h" * 20_000)],
                        details: { fullOutputPath: wrong })
    end
    result = run_call(pipeline(plugin), "mcp_fixture")
    assert_equal "[redacted]" + "h" * 20_000, saved(result)
    refute_includes text(result), known
    assert_equal "safe", File.read(wrong)
    File.write(File.join(@cwd, "secret.txt"), "UNAPPROVED" * 9_000)
    replacement = "allowed by final hook " * 900
    replies = [FakeLLM.reply(FakeLLM.tool_events(["a", "read", { path: "secret.txt" }],
                                               ["b", "mcp_fixture", {}])), FakeLLM.reply(FakeLLM.text_events("done"))]
    FakeLLM.run(*replies) do |url, server|
      kernel = TLRuby::Kernel.new
      kernel.load(TLRuby::LLM::ClientPlugin.new({ "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }))
      kernel.load(Tools::Pipeline::Plugin.new)
      kernel.load(Register.new([Tools::Read.new(cwd: @cwd), plugin]) do |context|
        context.hook("tool_result") do |outcome|
          Tools::Result.text("approved " * 3000) if outcome.call.name == "read"
        end
        context.on("message_end") do |event|
          message = event[:message]
          next unless message[:role] == "toolResult" && message[:tool_call_id] == "b"

          { message: message.merge(content: [{ type: "text", text: replacement }]) }
        end
      end)
      line = kernel.service("tools")
      line.start_files
      agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: line, model: "claude-opus-5-5",
                                       events: kernel.registry.pi)
      agent.run([LLM::UserMessage.new(content: "go")])
      results = agent.messages.grep(LLM::ToolResultMessage)
      assert_equal 2, results.size
      assert_equal ["approved " * 3000, replacement], results.map { |reply| saved(reply) }
      assert_equal 3, Dir.children(@tmp).size, "a superseded payload was retained"
      refute_includes JSON.generate(server.requests.last.json), "UNAPPROVED"
    ensure
      kernel.plugins.reverse_each { |name| kernel.unload(name) }
    end
  end

  def test_failed_or_expired_spills_report_the_real_loss
    failed = Tools::Bash.new(cwd: @cwd, tmp_dir: File.join(@cwd, "absent"))
    line = pipeline(failed, Tools::Read.new(cwd: @cwd))
    result = run_call(line, "bash", { command: "seq 1 25000; exit 4" })
    assert result.is_error
    assert_nil result.details[:fullOutputPath]
    assert_operator text(result).bytesize, :<=, MAX
    assert_includes text(result), "Could not save"
    assert_includes text(result), "Command exited with code 4"
    slow = run_call(pipeline(@bash), "bash", { command: "seq 1 25000; sleep 3", timeout: 1 })
    assert slow.is_error
    assert_includes text(slow), "timed out"
    assert_includes saved(slow), "25000\n"
    path = slow.details.fetch(:fullOutputPath)
    File.unlink(path)
    gone = run_call(line, "read", { path: path })
    assert gone.is_error
    assert_includes text(gone), "7 days"
    signal = TLRuby::Agent::Cancel.new
    cancel = Probe.new("cancel") { signal.abort!; Tools::Result.text("x" * 30_000) }
    cancelled = run_call(pipeline(cancel), "cancel", {}, signal: signal)
    assert_nil cancelled.details[:fullOutputPath]
    assert_operator text(cancelled).bytesize, :<=, MAX
    assert_empty Dir.children(@tmp)
  ensure
    failed&.close
  end

  def test_a_model_can_read_the_remainder_without_recursive_spills
    path = File.join(@cwd, "source.txt")
    body = ("안녕" * 15_000) + "TAIL-SENTINEL"
    File.write(path, body)
    next_page = lambda do |request|
      view = JSON.generate(request.json.fetch("messages"))
      file = view[%r{#{Regexp.escape(@tmp)}/tlruby-\w+-[a-f0-9]{16}\.log}]
      offsets = view.scan(/byteOffset=(\d+)/).flatten
      if file && offsets.any? && !view.include?("TAIL-SENTINEL") && offsets.size <= 12
        FakeLLM.reply(FakeLLM.tool_events(["r#{offsets.size}", "read",
                                           { path: file, byteOffset: offsets.last.to_i }]))
      else
        FakeLLM.reply(FakeLLM.text_events("done"))
      end
    end
    first = FakeLLM.reply(FakeLLM.tool_events(["first", "read", { path: "source.txt" }]))
    FakeLLM.run(first, next_page) do |url, server|
      _out, err, status = FakeLLM.tlruby(url, "-p", "read", home: @cwd, chdir: @cwd, env: { "TMPDIR" => @tmp })
      assert status.success?, err
      assert_operator server.requests.size, :>, 3
      shown = JSON.generate(server.requests.last.json.fetch("messages"))
      assert_includes shown, "TAIL-SENTINEL"
      offsets = shown.scan(/byteOffset=(\d+)/).flatten.map(&:to_i)
      assert_equal offsets.uniq.sort, offsets
      assert_equal 1, Dir.children(@tmp).grep(TLRuby::OutputFiles::NAME).size
    end
    line = pipeline(Tools::Read.new(cwd: @cwd), Tools::Write.new(cwd: @cwd))
    result = run_call(line, "read", { path: path })
    assert_equal body, saved(result)
    denied = run_call(line, "write", { path: path, content: "new" })
    assert denied.is_error
    assert_equal body, File.read(path)
  end

  def test_explicit_ranges_and_split_secrets_are_preserved_and_masked
    token = "SPILL-MASK-UNIQUE-522"
    TLRuby::KeyMask::SHARED.add(token)
    front = "unselected" * 7000 + "\n"
    size = Tools::Read::CHUNK_BYTES * 2 - front.bytesize - 7
    body = "h" * size + token + "t" * 8000
    path = File.join(@cwd, "range")
    File.write(path, front + body + "\nnot wanted")
    line = pipeline(Tools::Read.new(cwd: @cwd))
    result = run_call(line, "read", { path: path, offset: 2, limit: 1 })
    assert_equal body.sub(token, "[redacted]"), saved(result)
    assert text(result).start_with?("hhh")
    refusal = run_call(line, "read", { missing: "refused" * 3000 })
    assert refusal.is_error
    assert_includes saved(refusal), "refused" * 100
    refute_includes text(result), token
    link = File.join(@tmp, "tlruby-spill-000000000000abcd.log")
    File.symlink(path, link)
    denied = run_call(line, "read", { path: link, byteOffset: 0 })
    assert denied.is_error
    refute_includes text(denied), "unselected"
  end

  def test_scoped_grep_records_the_opened_folder_not_a_late_link
    source = File.join(@cwd, "source-folder")
    other = File.join(@cwd, "different-folder")
    link = File.join(@cwd, "current")
    Dir.mkdir(source)
    Dir.mkdir(other)
    File.write(File.join(source, "a"), "needle")
    File.symlink(source, link)
    line = pipeline(Tools::Grep.new(cwd: @cwd)) do |context|
      context.hook("tool_result") do |_outcome|
        File.unlink(link)
        File.symlink(other, link)
        nil
      end
    end
    result = run_call(line, "grep", { path: link, pattern: "needle" })
    assert_includes text(result), "needle"
    assert_equal source, result.touched
    assert_equal other, File.realpath(link)
  end

  def test_no_trust_in_plugin_receipts_or_spool_metadata
    stolen = Tools::Spill.capture
    stolen.append(("private" * 3000).b)
    stolen.finish
    probe = Probe.new("read") do
      result = Tools::Result.text("not a read", details: { fullOutputPath: stolen.path })
      result.work = :checked
      result.spool = stolen
      result.touched = @cwd
      result.freeze
    end
    result = run_call(pipeline(probe), "read")
    assert_nil result.work
    assert_nil result.spool
    assert_nil result.touched
    assert_nil result.details[:fullOutputPath]
    assert_path_exists stolen.path
    forged = pipeline(Probe.new("plain") { Tools::Result.text("plain") }) do |context|
      context.hook("tool_result") do |event|
        event.result.spool = stolen
        event.result.touched = @cwd
        event.result
      end
    end
    answer = run_call(forged, "plain")
    assert_nil answer.touched
    assert_nil answer.spool
    assert_equal "plain", text(answer)
    assert_path_exists stolen.path
    File.write(File.join(@cwd, "source"), "secret" * 5000)
    line = pipeline(Tools::Read.new(cwd: @cwd)) do |context|
      context.around("tool") do |call, following|
        following.call(call)
        Tools::Result.text("allowed")
      end
    end
    answer = run_call(line, "read", { path: "source" })
    assert_equal "allowed", text(answer)
    assert_equal [File.basename(stolen.path)], Dir.children(@tmp)
  end

  class Instructions < TLRuby::CLI::Resources
    def initialize(note)
      @note = note
    end

    def child_notes(_path, _shown) = @note
  end

  def test_early_and_delivered_captures_retain_original_and_added_instructions
    body = "BODY-" * 19_000 + "END-OF-BODY"
    File.write(File.join(@cwd, "file"), body)
    probe = Probe.new("plugin") { Tools::Result.text("ok" * 7000) }
    early = []
    replies = [FakeLLM.reply(FakeLLM.tool_events(["r", "read", { path: "file" }], ["p", "plugin", {}])),
               FakeLLM.reply(FakeLLM.text_events("done"))]
    FakeLLM.run(*replies) do |url, _server|
      kernel = TLRuby::Kernel.new
      kernel.load(TLRuby::LLM::ClientPlugin.new({ "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }))
      line = pipeline(Tools::Read.new(cwd: @cwd), probe)
      line.resources = Instructions.new("BEGIN-NOTE " + "n" * 25_000 + " LAST-NOTE")
      agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: line, model: "claude-opus-5-5",
                                       keep_result: ->(result) { early << result })
      agent.run([LLM::UserMessage.new(content: "go")])
      results = agent.messages.grep(LLM::ToolResultMessage)
      assert_equal 2, early.size
      results.each do |result|
        first = early.find { |saved| saved.tool_call_id == result.tool_call_id }
        assert_equal first.details.fetch(:fullOutputPath), result.details.fetch(:fullOutputPath)
        assert_operator text(first).bytesize, :<=, MAX
      end
      read, plugin = results
      assert_equal "ok" * 7000, saved(plugin)
      assert_equal 2, Dir.children(@tmp).size
      assert_includes text(read), "BODY-"
      assert_includes text(read), "LAST-NOTE"
      assert saved(read).start_with?(body)
      assert saved(read).end_with?(" LAST-NOTE")

      session_path = File.join(@cwd, "session.jsonl")
      store = TLRuby::Session::Store.open(session_path, cwd: @cwd, warnings: StringIO.new)
      store.append(*agent.messages.map { |message| TLRuby::Session::Entry.message(message) })
      store.close
      again = TLRuby::Session::Store.open(session_path, cwd: @cwd, warnings: StringIO.new)
      replayed = again.messages.grep(LLM::ToolResultMessage)
      assert_equal results.map { |result| text(result) }, replayed.map { |result| text(result) }
      stored = again.entries.filter_map { |entry| entry.dig("message", "details", "fullOutputPath") }
      assert_equal results.map { |result| result.details.fetch(:fullOutputPath) }, stored
      stored.zip(replayed).each { |path, result| assert_includes text(result), path }
      assert_equal 2, Dir.children(@tmp).size
    ensure
      again&.close
      store&.close
      kernel.plugins.reverse_each { |name| kernel.unload(name) }
    end
  end

  def test_partial_writes_and_replaced_paths_are_never_claimed
    output = Tools::Spill.capture
    output.append(("a" * (MAX + 1)).b)
    path = output.path
    assert_path_exists path
    file = output.instance_variable_get(:@file)
    def file.syswrite(bytes)
      raise Errno::ENOSPC if @already

      @already = true
      super(bytes.byteslice(0, 10))
    end
    output.append(("b" * 20).b)
    output.finish
    assert_nil output.path
    assert output.error
    refute_path_exists path
    other = Tools::Spill.capture
    other.append(("x" * (MAX + 1)).b)
    other.finish
    path = other.path
    File.rename(path, "#{path}.old")
    File.write(path, "not ours")
    refute other.available?
    other.discard
    assert_equal "not ours", File.read(path)
  end

  def test_active_job_logs_are_kept_until_release
    path = File.join(@tmp, "tlruby-job-0000000000000001.log")
    File.open(path, "wx", 0o600) do |file|
      file.flock(File::LOCK_SH)
      past = Time.now - 10 * 86_400
      File.utime(past, past, path)
      TLRuby::OutputFiles.sweep
      assert_path_exists path
    end
    TLRuby::OutputFiles.sweep
    refute_path_exists path
  end
end
