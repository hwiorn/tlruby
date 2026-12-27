# frozen_string_literal: true

require "test_helper"
require "support/tui_session"
require "support/approved_operations"
require "support/images"

# REQ-HARNESS-2: the instruction files of a folder below the working folder
# reach the model after the first successful call that touches it, in a trusted
# project only. Every case runs the real program against the fake model server
# and judges the requests it sends.
class ChildInstructionsTest < Minitest::Test
  include TUISession
  include ApprovedOperations

  LIB = File.expand_path("../lib", __dir__)
  KEEP_LITTLE = { "compaction" => { "keepRecentTokens" => 5 } }.freeze

  def setup
    @base = File.realpath(Dir.mktmpdir("tlruby-child"))
    @home = File.join(@base, "home")
    @project = File.join(@base, "project")
    [@home, @project].each { |folder| Dir.mkdir(folder) }
    put("AGENTS.md", "ROOT-RULE\n")
    put(".tlruby/prompts/hello.md", "Say hello.\n")
  end

  def teardown
    system("chmod", "-R", "u+rwX", @base)
    FileUtils.rm_rf(@base)
  end

  # allium:scoped-child-instructions
  def test_trusted_child_instructions_follow_the_first_relevant_result
    settings("contextFiles" => { "names" => %w[RULES.md AGENTS.md] })
    trust(true)
    put("pkg/AGENTS.md", "PKG-RULE\n@extra.md\n")
    put("pkg/extra.md", "IMPORTED-RULE\n")
    put("pkg/CLAUDE.local.md", "LOCAL-RULE\n")
    put("pkg/named/RULES.md", "CONFIGURED-RULE\n")
    put("pkg/named/AGENTS.md", "SHADOWED-RULE\n")
    put("pkg/named/deep/.cursorrules", "FALLBACK-RULE\n")
    put("pkg/named/deep/code.rb", "CODE-BODY needle\n")
    requests = converse(call("t", "read", path: "pkg/named/deep/code.rb"), says("done"))

    shown = attached(requests.last, "t")
    order = ["CODE-BODY", "PKG-RULE", "IMPORTED-RULE", "LOCAL-RULE", "CONFIGURED-RULE", "FALLBACK-RULE"]
    assert_equal order, order.sort_by { |marker| shown.index(marker) || -1 }, shown
    order.each { |marker| assert_includes shown, marker }
    refute_includes shown, "SHADOWED-RULE"
    refute_includes shown, "ROOT-RULE"
    assert_includes shown, File.join(@project, "pkg/named/RULES.md")
    first, second = requests.map { |request| without_cache_marks(request.json) }
    assert_equal first.fetch("system"), second.fetch("system"), "the earlier system text changed"
    assert_equal first.fetch("messages"), second.fetch("messages").take(first.fetch("messages").size)

    touches = {
      "edit" => { path: "pkg/named/deep/code.rb", edits: [{ oldText: "needle", newText: "pin" }] },
      "write" => { path: "pkg/named/new.rb", content: "x\n" },
      "grep" => { pattern: "BODY", path: "pkg/named/deep" }
    }
    seen = touches.to_h do |tool, arguments|
      approve_operation(@home, @project, tool, arguments) if tool == "edit"
      args = tool == "grep" ? ["--tools", "+grep"] : []
      sent = converse(call("t", tool, **arguments), says("done"), args: args)
      [tool, attached(sent.last, "t").include?("PKG-RULE")]
    end
    assert_equal({ "edit" => true, "write" => true, "grep" => true }, seen)
    disabled = converse(call("t", "grep", **touches.fetch("grep")), says("done"), args: ["--tools", "read"])
    refute_includes attached(disabled.last, "t"), "PKG-RULE"
  end

  # allium:scoped-child-instructions
  def test_no_child_instructions_without_consent_or_with_context_disabled
    put("pkg/AGENTS.md", "PKG-RULE\n")
    put("pkg/code.rb", "CODE-BODY\n")
    put("../outside/AGENTS.md", "OUTSIDE-RULE\n")
    put("../outside/code.rb", "CODE-BODY\n")
    inside = -> { converse(call("t", "read", path: "pkg/code.rb"), says("done")) }
    got = {}

    got["undecided"] = leaked?(inside.call)
    FileUtils.mv(File.join(@project, ".tlruby"), File.join(@base, "set-aside"))
    got["nothing to ask about"] = leaked?(inside.call)
    FileUtils.mv(File.join(@base, "set-aside"), File.join(@project, ".tlruby"))
    trust(false)
    got["untrusted"] = leaked?(inside.call)
    trust(true)
    got["-nc"] = leaked?(converse(call("t", "read", path: "pkg/code.rb"), says("done"), args: ["-nc"]))
    got["--no-approve"] = leaked?(converse(call("t", "read", path: "pkg/code.rb"), says("done"),
                                           args: ["--no-approve"]))
    outside = converse(call("t", "read", path: "../outside/code.rb"), says("done"))
    got["outside the project"] = JSON.generate(outside.last.json).include?("OUTSIDE-RULE")
    got["trusted"] = leaked?(inside.call)

    assert_equal({ "undecided" => false, "nothing to ask about" => false, "untrusted" => false, "-nc" => false,
                   "--no-approve" => false, "outside the project" => false, "trusted" => true }, got)
  end

  # allium:scoped-child-instructions
  def test_concurrent_calls_attach_each_child_digest_only_once
    trust(true)
    put("shared/AGENTS.md", "SHARED-RULE\n")
    put("shared/one/AGENTS.md", "ONE-RULE\n")
    put("shared/one/big.txt", "big line\n" * 1500)
    put("shared/two/AGENTS.md", "TWO-RULE\n")
    put("shared/two/small.txt", "small\n")
    requests = converse(
      calls(["missing", "read", { "path" => "shared/one/none.txt" }],
            ["big", "read", { "path" => "shared/one/big.txt" }],
            ["small", "read", { "path" => "shared/two/small.txt" }]),
      call("again", "read", path: "shared/two/small.txt"),
      says("done")
    )
    sent = requests.last
    all = JSON.generate(sent.json.fetch("messages"))

    assert_equal({ "SHARED-RULE" => 1, "ONE-RULE" => 1, "TWO-RULE" => 1 },
                 %w[SHARED-RULE ONE-RULE TWO-RULE].to_h { |rule| [rule, all.scan(rule).size] })
    refute_includes attached(sent, "missing"), "RULE", "a failed call attached instructions"
    assert_includes attached(sent, "big"), "SHARED-RULE"
    assert_includes attached(sent, "big"), "ONE-RULE"
    assert_includes attached(sent, "small"), "TWO-RULE"
    refute_includes attached(sent, "small"), "SHARED-RULE"
  end

  # allium:scoped-child-instructions
  def test_child_notes_follow_the_actual_operation_when_a_hook_redirects_the_name_afterwards
    trust(true)
    put("from/AGENTS.md", "ORIGINAL-RULE\n")
    put("to/AGENTS.md", "REDIRECTED-RULE\n")
    put("from/code", "original body")
    put("to/code", "different body")
    put("to/new", "untouched")
    command = plugin_program(<<~RUBY)
      context.hook("tool_result") do |_|
        File.unlink("via")
        File.symlink("to", "via")
        nil
      end
    RUBY
    operations = { "read" => { path: "via/code" }, "write" => { path: "via/new", content: "created" },
                   "edit" => { path: "via/code", edits: [{ oldText: "original", newText: "edited" }] } }
    link = File.join(@project, "via")
    operations.each do |tool, arguments|
      File.unlink(link) if File.symlink?(link)
      File.symlink("from", link)
      approve_operation(@home, @project, tool, arguments) if tool == "edit"
      requests = converse(call("touch", tool, **arguments), says("done"), command: command)
      shown = attached(requests.last, "touch")
      assert_includes shown, "ORIGINAL-RULE", "#{tool}: #{shown}"
      refute_includes shown, "REDIRECTED-RULE"
    end
    assert_equal "untouched", File.read(File.join(@project, "to/new"))
    assert_equal "edited body", File.read(File.join(@project, "from/code"))
  end

  # allium:scoped-child-instructions
  def test_an_image_can_be_the_first_successful_child_read
    trust(true)
    put("icons/AGENTS.md", "ICON-RULE\n")
    put("icons/one.png", TestImages.png(1, 1))
    requests = converse(call("one", "read", path: "icons/one.png"),
                        call("again", "read", path: "icons/one.png"), says("done"))

    assert_includes attached(requests.last, "one"), "ICON-RULE"
    refute_includes attached(requests.last, "again"), "ICON-RULE"
  end

  # allium:scoped-child-instructions
  def test_instruction_aliases_share_one_digest_but_refresh_a_changed_import
    trust(true)
    put("shared/guide.md", "SHARED-RULE\n@../shared/extra.md\n")
    put("shared/extra.md", "FIRST-IMPORT\n")
    %w[a b].each do |folder|
      put("#{folder}/code", "a body")
      File.symlink("../shared/guide.md", File.join(@project, folder, "AGENTS.md"))
    end
    requests = converse(
      call("first", "read", path: "a/code"),
      call("same", "read", path: "b/code"),
      lambda do |_|
        put("shared/extra.md", "SECOND-IMPORT\n")
        call("changed", "read", path: "b/code")
      end,
      call("again", "read", path: "a/code"),
      says("done")
    )

    assert_includes attached(requests.last, "first"), "FIRST-IMPORT"
    refute_includes attached(requests.last, "same"), "SHARED-RULE"
    assert_includes attached(requests.last, "changed"), "SECOND-IMPORT"
    refute_includes attached(requests.last, "again"), "SHARED-RULE"
  end

  # allium:scoped-child-instructions
  def test_child_instructions_refresh_on_change_and_committed_compaction
    settings(KEEP_LITTLE)
    trust(true)
    put("pkg/AGENTS.md", "PKG-RULE\n@extra.md\n")
    put("pkg/extra.md", "FIRST-IMPORT\n")
    put("pkg/code.rb", "CODE-BODY\n")
    look = ->(id) { call(id, "read", path: "pkg/code.rb") }
    changed = lambda do |_|
      put("pkg/extra.md", "SECOND-IMPORT\n")
      look.call("after_change")
    end
    refused = FakeLLM.raw(JSON.generate(type: "error", error: { type: "invalid_request_error", message: "no" }),
                          status: 400)
    replies = [look.call("first"), says("alpha-answer"), changed, look.call("unchanged"), says("beta-answer"),
               refused, look.call("after_failure"), says("gamma-answer"),
               says("the summary"), look.call("after_summary"), says("delta-answer")]

    with_screen(*replies, home: @home, project: @project) do |screen, server, _|
      ready(screen)
      ask(screen, "alpha question #{"word " * 20}")
      answered(screen, "alpha-answer")
      ask(screen, "beta question #{"word " * 20}")
      answered(screen, "beta-answer")
      ask(screen, "/compact")
      screen.wait_for(/could not|failed/i)
      ask(screen, "gamma question #{"word " * 20}")
      answered(screen, "gamma-answer")
      ask(screen, "/compact")
      screen.wait_for("Summarized the conversation: about")
      ask(screen, "delta question")
      answered(screen, "delta-answer")

      last = server.requests.last
      assert_includes attached(server.requests.fetch(1), "first"), "FIRST-IMPORT"
      after_beta = server.requests.fetch(4)
      assert_includes attached(after_beta, "after_change"), "SECOND-IMPORT"
      refute_includes attached(after_beta, "unchanged"), "PKG-RULE"
      refute_includes attached(server.requests.fetch(7), "after_failure"), "PKG-RULE"
      assert_includes attached(last, "after_summary"), "PKG-RULE"
      assert_includes attached(last, "after_summary"), "SECOND-IMPORT"
    end
  end

  # allium:scoped-child-instructions
  def test_child_imports_stay_bounded_and_inside_the_trusted_root
    trust(true)
    put("../outside.md", "OUTSIDE-SECRET\n")
    put("pkg/AGENTS.md",
        "PKG-RULE\n@cycle_a.md\n@locked.md\n@.env\n@../../outside.md\n@link.md\n@big.md\n@bigger.md\n@same.md\n")
    put("pkg/cycle_a.md", "CYCLE-A\n@cycle_b.md\n")
    put("pkg/cycle_b.md", "CYCLE-B\n@cycle_a.md\n")
    put("pkg/locked.md", "LOCKED-SECRET\n")
    File.chmod(0, File.join(@project, "pkg/locked.md"))
    put("pkg/.env", "ENV-SECRET\n")
    put("pkg/inside.md", "INSIDE-RULE\n")
    File.symlink("inside.md", File.join(@project, "pkg/link.md"))
    put("pkg/big.md", "B" * (300 * 1024))
    put("pkg/bigger.md", "C" * (300 * 1024))
    put("pkg/same.md", "SAME-RULE\n")
    put("pkg/sub/AGENTS.md", "SUB-RULE\n@../same.md\n")
    put("pkg/sub/code.rb", "CODE-BODY\n")
    requests, err = converse_with_errors(
      call("t", "read", path: "pkg/sub/code.rb"), says("done"),
      # The link leaves the project after the call was checked.
      command: plugin_program(<<~RUBY)
        context.hook("tool_execute") do |call|
          next unless call.name == "read"

          File.unlink("pkg/link.md")
          File.symlink(File.expand_path("../outside.md"), "pkg/link.md")
        end
      RUBY
    )
    shown = attached(requests.last, "t")

    assert_equal 2, requests.size, "the read was tried again"
    assert_includes shown, "CODE-BODY"
    %w[PKG-RULE CYCLE-A CYCLE-B SAME-RULE SUB-RULE].each { |rule| assert_equal 1, shown.scan(rule).size, rule }
    sent = JSON.generate(requests.last.json)
    %w[OUTSIDE-SECRET LOCKED-SECRET ENV-SECRET].each { |secret| refute_includes sent, secret }
    %w[locked.md .env outside.md link.md].each do |name|
      assert_match(/Warning[^\n]*#{Regexp.escape(name)}/, "#{err}\n#{shown}", "#{name} was left out unsaid")
    end
    assert_operator shown.bytesize, :<, 600 * 1024
    assert_match(/bytes|limit/, "#{err}\n#{shown}", "the size limit was not said")
  end

  private

  def put(name, content)
    path = File.expand_path(name, @project)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
  end

  def agent_file(name, value)
    path = File.join(@home, ".tlruby/agent", name)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    File.write(path, JSON.generate(value))
  end

  def settings(value) = agent_file("settings.json", value)

  def trust(answer) = agent_file("trust.json", { @project => answer })

  def call(id, tool, **arguments) = calls([id, tool, arguments.transform_keys(&:to_s)])

  def converse_with_errors(*replies, args: [], command: FakeLLM::EXE)
    FakeLLM.run(*replies) do |url, server|
      out, err, status = FakeLLM.tlruby(url, *args, "-p", "go", home: @home, chdir: @project, command: command)
      assert status.success?, "#{out}\n#{err}"
      [server.requests, err]
    end
  end

  def converse(*replies, **options) = converse_with_errors(*replies, **options).first

  def plugin_program(body)
    path = File.join(@base, "tlruby_with_hooks")
    File.write(path, <<~RUBY, perm: 0o755)
      #!/usr/bin/env ruby
      require #{File.join(LIB, "tlruby").dump}
      class ChildHooks
        def name = "child-hooks"
        def apply(context)
      #{body}
        end
      end
      exit TLRuby::CLI.run(ARGV, plugins: [ChildHooks.new])
    RUBY
    path
  end

  def leaked?(requests) = JSON.generate(requests.last.json).include?("PKG-RULE")

  def without_cache_marks(value)
    case value
    when Hash then value.except("cache_control").transform_values { |held| without_cache_marks(held) }
    when Array then value.map { |held| without_cache_marks(held) }
    else value
    end
  end

  # What the model is shown of the call +id+: its result and whatever follows
  # that result before the next one.
  def attached(request, id)
    current = nil
    texts = request.json.fetch("messages").flat_map do |message|
      content = message["content"]
      next [] unless content.is_a?(Array)

      content.filter_map do |block|
        current = block["tool_use_id"] if block["type"] == "tool_result"
        current = nil if block["type"] == "tool_use"
        next unless current == id

        inner = block["type"] == "tool_result" ? block["content"] : [block]
        inner.is_a?(String) ? inner : inner.filter_map { |held| held["text"] }.join("\n")
      end
    end
    texts.join("\n")
  end
end
