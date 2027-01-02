# frozen_string_literal: true

require "test_helper"
require "stringio"
require "support/fake_host"
require "support/session_files"
require "support/images"
require "support/pty_screen"
require "support/timing"
require "support/tui_session"
require "tlruby/cli"
require "tlruby/tui/commands"

# A conversation in memory, /export typed at it, and --export given to the
# command. The files are real ones in a folder of the test's own.
module ExportScene
  include SessionFiles

  def setup
    @root = ScreenFolder.make
    @folder = File.join(@root, "project")
    @home = File.join(@root, "home")
    FileUtils.mkdir_p([@folder, @home])
    @host = FakeHost.new(TLRuby::Session::Store.memory(cwd: @folder))
    @commands = TLRuby::TUI::Commands.new { |text, kind| @host.notice(text, kind) }
    TLRuby::TUI::BuiltinCommands.register(@commands, @host)
  end

  def teardown
    FileUtils.chmod_R(0o700, @root)
    FileUtils.rm_rf(@root)
  end

  def session = @host.session

  def add(role, content, **fields)
    message = { "role" => role, "content" => content, "timestamp" => 1 }.merge(fields.transform_keys(&:to_s))
    session.append({ "type" => "message", "message" => message }).last.fetch("id")
  end

  def block(text) = { "type" => "text", "text" => text }

  def user(text) = add("user", [block(text)])

  def assistant(text, *blocks, stop: "stop")
    add("assistant", [block(text), *blocks], api: "anthropic-messages", provider: "anthropic",
                                              model: "claude-opus-5-5", stopReason: stop)
  end

  def talk
    user("a question of mine")
    assistant("an answer of the model")
  end

  def export(argument = "")
    Dir.chdir(@folder) { @commands.dispatch("/export #{argument}".strip, running: false) }
    @host.notices.last&.first.to_s
  end

  def at(name) = File.join(@folder, name)

  def files = Dir.children(@folder).sort

  # What the file holds, once it is certain there is one.
  def written(name)
    path = File.expand_path(name, @folder)
    assert File.file?(path), "the session was not exported to #{path}: #{@host.notices.inspect}"
    File.read(path, encoding: Encoding::UTF_8)
  end

  def refused
    text, kind = @host.notices.last
    assert_equal :error, kind, "nothing was refused: #{@host.notices.inspect}"
    text
  end

  def cli(*args, env: {})
    out = StringIO.new
    err = StringIO.new
    status = Dir.chdir(@folder) do
      TLRuby::CLI.run(args, out: out, err: err, input: StringIO.new, env: { "HOME" => @home }.merge(env))
    end
    [status, out.string, err.string]
  end

  def saved(name, *records)
    write_session(at(name), header(@folder), *records)
  end
end

class ExportTargetTest < Minitest::Test
  include ExportScene

  # ledger: REQ-EXPORT-1 "경로 없이 실행하면 HTML"
  def test_export_without_a_path_writes_html_named_by_date_and_session
    talk
    export

    id = session.id.delete("^A-Za-z0-9")[0, 8]
    assert_equal 1, files.size, "the session was not exported: #{@host.notices.inspect}"
    assert_match(/\Atlruby-session-#{Time.now.year}-\d\d-\d\d-\d{6}-#{id}\.html\z/, files.first)
    assert_includes written(files.first), "an answer of the model"
  end

  # ledger: REQ-EXPORT-1 ".jsonl 경로"
  def test_a_jsonl_path_writes_a_session_file_with_one_linear_branch
    first = user("kept question")
    assistant("an abandoned answer")
    session.move_to(first)
    assistant("the answer on this branch")
    export("copy.jsonl")

    head, *entries = written("copy.jsonl").lines.map { |line| JSON.parse(line) }
    assert_equal ["session", 3, session.id, @folder], head.values_at("type", "version", "id", "cwd")
    assert_equal [nil, entries.first["id"]], entries.map { |entry| entry["parentId"] }
    warnings = StringIO.new
    reopened = TLRuby::Session::Store.open(at("copy.jsonl"), cwd: @folder, warnings: warnings)
    assert_equal ["", ["kept question", "the answer on this branch"]], [warnings.string, texts(reopened.messages)]
    reopened.close
  end

  def test_a_name_given_on_another_branch_goes_with_the_jsonl
    first = user("kept question")
    session.rename("named later")
    session.move_to(first)
    assistant("answer")
    export("named.jsonl")

    reopened = TLRuby::Session::Store.open(at("named.jsonl"), cwd: @folder, warnings: StringIO.new)
    assert_equal "named later", reopened.name, "the session was not exported with its name"
    reopened.close
  end

  # ledger: REQ-EXPORT-1 ".html 경로"
  def test_an_html_path_writes_the_page_there
    talk
    Dir.mkdir(at("pages"))
    export("pages/talk.html")

    page = written("pages/talk.html")
    assert page.start_with?("<!DOCTYPE html>"), "the session was not exported as a page"
    assert_includes page, "a question of mine"
    assert_includes page, "an answer of the model"
    assert_includes page, "prefers-color-scheme: dark"
  end

  # ledger: REQ-EXPORT-1 "모르는 확장자"
  def test_an_unknown_ending_is_refused_with_the_two_that_work
    talk
    ["notes.md", "notes", "my file.html", "page.HTML.bak"].each do |argument|
      export(argument)

      assert_includes refused, ".html or .jsonl", "#{argument.inspect} was not refused"
    end
    assert_empty files, "a refused export left a file"

    status, out, err = cli("--export", saved("s.jsonl", said("a1", nil, "user", "hi")), "page.txt")
    assert_equal [1, ""], [status, out]
    assert_includes err, ".html or .jsonl"
  end

  # ledger: REQ-EXPORT-1 "공백과 한글이 든 경로"
  def test_a_quoted_path_with_spaces_and_hangul_and_a_tilde_are_taken
    talk
    export('"내 대화 기록.html"')
    export("'둘째 대화.jsonl' and words after it are left out")
    was = ENV.fetch("HOME")
    begin
      ENV["HOME"] = @home
      export('"~/집의 기록.html"')
      export("~/plain.html")
    ensure
      ENV["HOME"] = was
    end

    assert_equal ["내 대화 기록.html", "둘째 대화.jsonl"], files, "the session was not exported: #{@host.notices.inspect}"
    assert_equal ["plain.html", "집의 기록.html"], Dir.children(@home).sort
  end

  # ledger: REQ-EXPORT-1 "대화가 없는 세션"
  def test_a_session_with_nothing_said_is_told_so
    export("empty.html")
    assert_includes refused, "Nothing to export yet"

    session.append({ "type" => "model_change", "provider" => "anthropic", "modelId" => "claude-opus-5-5" })
    export("empty.jsonl")
    assert_includes refused, "Nothing to export yet"

    status, _, err = cli("--export", saved("bare.jsonl"), "bare.html")
    assert_equal 1, status
    assert_includes err, "Nothing to export yet"
    assert_equal ["bare.jsonl"], files
  end

  # ledger: REQ-EXPORT-1 "저장하지 않는 세션"
  def test_a_session_that_is_not_saved_can_be_exported
    assert_nil session.path, "the scene is not a session that is not saved"
    talk
    export("memory.html")
    export("memory.jsonl")

    assert_includes written("memory.html"), "a question of mine"
    assert_includes written("memory.jsonl"), "a question of mine"
  end
end

class ExportPageTest < Minitest::Test
  include ExportScene
  include TestImages

  def rich_talk
    picture = [TestImages.png(3, 2)].pack("m0")
    add("system", "THE SYSTEM PROMPT")
    user("first of all")
    add("user", [block("look at this"), { "type" => "image", "data" => picture, "mimeType" => "image/png" }])
    add("bashExecution", nil, command: "ls -la", output: "total 7\n", exitCode: 2, cancelled: false, truncated: false)
    call = { "type" => "toolCall", "id" => "c1", "name" => "bash", "arguments" => { "command" => "make all" } }
    assistant("## Plan\nrun `make`\n```\nx = 1\n```", { "type" => "thinking", "thinking" => "quiet thought" }, call,
              stop: "toolUse")
    output = (1..30).map { |number| "out-line-#{number}" }.join("\n")
    add("toolResult", [block(output)], toolCallId: "c1", toolName: "bash", isError: true)
    notes
    picture
  end

  def notes
    ["The user changed the to-do list:", "Open items remain:"].each do |line|
      session.append(TLRuby::Todo::Notice.new(content: "<todo-list>\n#{line}\n</todo-list>").entry)
    end
    kept = user("kept after the summary")
    session.append({ "type" => "compaction", "summary" => "what came before", "firstKeptEntryId" => kept,
                     "tokensBefore" => 1234 })
    session.append({ "type" => "branch_summary", "summary" => "what the other branch did", "fromId" => kept })
    failed = assistant("a reply that failed", stop: "error")
    session.append({ "type" => "context_edit", "targetId" => failed, "replacement" => nil })
    assistant("cut off", stop: "aborted")
  end

  # ledger: REQ-EXPORT-1 "이미지와 셸 명령과 요약이 든 세션"
  def test_images_shell_lines_summaries_and_to_do_notices_are_shown
    require "tlruby/tui/app"
    picture = rich_talk
    export("rich.html")
    page = written("rich.html")

    assert_includes page, "<img src=\"data:image/png;base64,#{picture}\"", "the session was not exported in full"
    ["$ ls -la", "total 7", "(exit 2)", "$ make all", "quiet thought", "Plan</span>",
     "Summarized the conversation here, about 1234 tokens before", "what came before", "what the other branch did",
     TLRuby::TUI::App::TOLD_OF_CHANGES, TLRuby::TUI::App::REMINDED, "Operation aborted",
     "kept after the summary", "first of all"].each { |shown| assert_includes page, shown }
    # The code is coloured, so its parts stand in elements of their own.
    assert_match(/x\s*=\s*1/, page.gsub(/<[^>]*>/, ""))
    assert_match(%r{<details><summary>30 lines</summary><pre>out-line-1\n.*out-line-30</pre></details>}m, page)
    assert_includes page, "class=\"inline\">make</span>"
    ["THE SYSTEM PROMPT", "a reply that failed", "<todo-list>"].each { |hidden| refute_includes page, hidden }
  end

  # ledger: REQ-EXPORT-1 "되돌아간 뒤에는 지금 갈래만"
  def test_after_going_back_only_the_current_branch_is_written
    first = user("kept question")
    assistant("an abandoned answer")
    session.move_to(first)
    assistant("the answer on this branch")
    export("page.html")
    export("file.jsonl")

    ["page.html", "file.jsonl"].each do |name|
      assert_includes written(name), "the answer on this branch"
      refute_includes written(name), "an abandoned answer", "the session was not exported as its current branch"
    end
  end

  # ledger: REQ-EXPORT-1 "저장한 위치와 살펴본 뒤 보내라는 말을 표시한다"
  def test_where_the_file_is_and_to_look_at_it_before_sending_are_shown
    talk
    said = export("shown.html")

    assert_includes said, "Session exported to: #{at("shown.html")}", "the session was not exported"
    assert_includes said, "Look at the file before you give it to someone"
    assert_includes said, "other secrets"
    assert_equal :note, @host.notices.last.last

    status, out, err = cli("--export", saved("s.jsonl", said("a1", nil, "user", "hi")), "cli.jsonl")
    assert_equal [0, ""], [status, err]
    assert_includes out, "Session exported to: #{at("cli.jsonl")}"
    assert_includes out, "Look at the file before you give it to someone"
  end
end

class ExportFailureTest < Minitest::Test
  include ExportScene

  # ledger: REQ-EXPORT-1 "같은 이름의 파일이 이미 있음"
  def test_a_file_of_the_same_name_is_left_as_it_is
    talk
    File.write(at("mine.html"), "keep me")
    File.write(File.join(@root, "elsewhere"), "keep me too")
    File.symlink(File.join(@root, "elsewhere"), at("link.html"))
    File.symlink(File.join(@root, "nowhere"), at("dangling.jsonl"))
    Dir.mkdir(at("folder.html"))

    { "mine.html" => "already exists", "link.html" => "symbolic link", "dangling.jsonl" => "symbolic link",
      "folder.html" => "is a folder" }.each do |name, why|
      export(name)

      assert_includes refused, why, "#{name} was not refused"
      refute_includes refused, "\n"
    end
    assert_equal ["keep me", "keep me too"], [File.read(at("mine.html")), File.read(File.join(@root, "elsewhere"))]
    refute_path_exists File.join(@root, "nowhere")
  end

  def test_a_file_made_while_the_export_runs_is_not_replaced
    talk
    output = apart do
      File.singleton_class.prepend(Module.new do
        def link(from, to)
          File.write(to, "theirs")
          super
        end
      end)
      export("late.html")
    end

    assert_includes output, "already exists"
    assert_equal ["theirs", ["late.html"]], [File.read(at("late.html")), files], "the session was not exported safely"
  end

  def test_a_file_system_without_hard_links_is_written_whole_and_replaces_nothing
    talk
    File.write(at("taken.html"), "keep me")
    output = apart do
      File.singleton_class.prepend(Module.new { def link(*) = raise(Errno::EPERM) })
      [export("free.html"), export("taken.html")].join("\n")
    end

    assert_includes output, "already exists"
    assert_includes written("free.html"), "a question of mine"
    assert_equal ["free.html", "taken.html"], files
    assert_equal "keep me", File.read(at("taken.html"))
    assert_equal 0o600, File.stat(at("free.html")).mode & 0o777
  end

  # ledger: REQ-EXPORT-1 "쓸 수 없는 폴더"
  def test_a_folder_that_cannot_be_written_is_told_in_one_line
    skip "root may write anywhere" if Process.uid.zero?

    talk
    Dir.mkdir(at("closed"), 0o500)
    export("closed/out.html")

    assert_equal "Cannot write #{at("closed/out.html")}: Permission denied", refused, "the session was not exported"
    export("missing/out.jsonl")
    assert_equal "Cannot write #{at("missing/out.jsonl")}: No such file or directory", refused
    assert_equal ["closed"], files
  end

  # ledger: REQ-EXPORT-1 "쓰는 도중에 디스크가 참"
  def test_a_disk_that_fills_while_writing_leaves_no_half_file
    talk
    cut = apart do
      Signal.trap("XFSZ", "IGNORE")
      Process.setrlimit(:FSIZE, 1000)
      export("cut.html")
    end
    full = apart do
      File.prepend(Module.new { def fsync = raise(Errno::ENOSPC) })
      export("full.jsonl")
    end

    assert_equal "Cannot write #{at("cut.html")}: File too large", cut, "the session was not exported"
    assert_equal "Cannot write #{at("full.jsonl")}: No space left on device", full
    assert_empty files, "a half file was left"
  end

  def test_settings_that_cannot_be_read_are_told_without_a_trace
    saved("talk.jsonl", said("a1", nil, "user", "hello"))
    settings = File.join(@home, ".tlruby", "agent", "settings.json")
    FileUtils.mkdir_p(File.dirname(settings))
    File.write(settings, "{broken")
    # A process of its own, so that nothing else has loaded what the answer needs.
    out, err, status = Open3.capture3({ "HOME" => @home }, FakeLLM::EXE, "--export", "talk.jsonl", "out.html",
                                      chdir: @folder, stdin_data: "")

    assert_equal [1, ""], [status.exitstatus, out], "the session was not exported: #{err}"
    assert_equal 1, err.lines.size, err
    assert_includes err, "settings.json"
    refute_includes files, "out.html"
  end

  # ledger: REQ-EXPORT-1 "깨진 세션 파일"
  def test_a_broken_session_file_is_told_in_one_line
    File.write(at("broken.jsonl"), "not a session\n{\n")
    status, out, err = cli("--export", "broken.jsonl", "out.html")

    assert_equal [1, ""], [status, out]
    assert_equal "Error: Session file is not a valid tlruby session: #{at("broken.jsonl")}\n", err

    status, _, err = cli("--export", "gone.jsonl", "out.html")
    assert_equal 1, status
    assert_equal "Error: Cannot read #{at("gone.jsonl")}: No such file or directory\n", err

    saved("half.jsonl", said("a1", nil, "user", "still readable"))
    File.write(at("half.jsonl"), "{torn", mode: "a")
    status, _, err = cli("--export", "half.jsonl", "out.html")
    assert_equal 0, status, "the session was not exported: #{err}"
    assert_equal "warning: skipped 1 unreadable line in #{at("half.jsonl")} (line 3)\n", err
    assert_includes written("out.html"), "still readable"
    assert File.read(at("half.jsonl")).end_with?("{torn"), "the session file was changed"
  end
end

class ExportSafetyTest < Minitest::Test
  include ExportScene

  HOSTILE = "</style></pre></details><script>alert(1)</script><img src=x onerror=alert(2)> \"quote\" 'and'"
  TAGS = %w[!DOCTYPE html head meta title style body header main section div p span pre details summary img h1].freeze
  ATTRIBUTES = %w[lang charset http-equiv content name class src alt].freeze

  def hostile_talk
    user(HOSTILE)
    add("user", [{ "type" => "image", "data" => "AAAA", "mimeType" => "image/png\" onerror=\"alert(3)" },
                 { "type" => "image", "data" => "\"><script>", "mimeType" => "image/png" }])
    call = { "type" => "toolCall", "id" => "c1", "name" => "<script>", "arguments" => { "<b>" => HOSTILE } }
    assistant("# #{HOSTILE}\n- `#{HOSTILE}`\n\e]0;title\a\e[31mred\e[0m \u009b2J", call)
    add("toolResult", [block("#{HOSTILE}\n" * 20)], toolCallId: "c1", toolName: "<script>", isError: false)
    add("bashExecution", nil, command: HOSTILE, output: HOSTILE, exitCode: 0, cancelled: false, truncated: false)
    session.append({ "type" => "compaction", "summary" => HOSTILE, "firstKeptEntryId" => "x", "tokensBefore" => "<i>" })
    session.rename(HOSTILE)
  end

  # ledger: REQ-EXPORT-1 "대화에 든 HTML과 스크립트가 실행되지 않음"
  def test_html_and_scripts_in_the_conversation_run_nothing
    hostile_talk
    export("hostile.html")
    page = written("hostile.html")

    assert_includes page, "&lt;script&gt;alert(1)&lt;/script&gt;", "the session was not exported as text"
    tags = page.scan(%r{<(!?/?[A-Za-z][^\s/>]*)([^<>]*)>})
    assert_empty tags.map { |tag, _| tag.delete_prefix("/") }.uniq - TAGS
    attributes = tags.flat_map { |_, rest| rest.scan(/([^\s=]+)="[^"]*"/).flatten }
    assert_empty attributes.uniq - ATTRIBUTES - ["html"]
    assert_equal 1, page.scan("<style>").size
    refute_match(/[\e\u009b\a]/, page, "a terminal sequence was kept")
    policy = page[/http-equiv="Content-Security-Policy" content="([^"]*)"/, 1]
    assert_match(/\Adefault-src 'none'; style-src 'sha256-[^']+'; img-src data:; base-uri 'none'; form-action 'none'\z/,
                 policy)
    style = page[%r{<style>(.*)</style>}m, 1]
    assert_includes policy, "sha256-#{[Digest::SHA256.digest(style)].pack("m0")}", "the page's own style is refused"
  end

  # ledger: REQ-EXPORT-1 "HTML이 밖의 주소를 부르지 않음"
  def test_the_page_names_no_address_outside_itself
    address = "https://outside.invalid/pixel.png"
    user("see #{address} and [a link](#{address}) and ![an image](#{address}) and url(#{address})")
    add("user", [{ "type" => "image", "data" => address, "mimeType" => "image/png" },
                 { "type" => "image", "data" => "PHN2Zz4=", "mimeType" => "image/svg+xml" }])
    assistant("@import url(#{address});\n<link rel=\"preload\" href=\"#{address}\">")
    export("links.html")
    page = written("links.html")

    assert_includes page, "[a link](#{address})", "the session was not exported with its links as text"
    markup = page.scan(/<[^<>]*>/).join
    refute_match(/href|src="(?!data:)|http-equiv="refresh"|svg/i, markup)
    refute_includes markup, "outside.invalid"
    refute_match(/url\(|@import/, page[%r{<style>(.*)</style>}m, 1])
  end

  # ledger: REQ-EXPORT-1 "tlruby가 아는 API 키를 가림"
  def test_the_keys_tlruby_knows_are_in_neither_form
    key = "sk-ant-export-known-000000001"
    TLRuby::KeyMask::SHARED.add(key)
    user("my key is #{key}")
    call = { "type" => "toolCall", "id" => "c1", "name" => "bash", "arguments" => { "command" => "echo #{key}" } }
    assistant("colored \e[31m#{key[0, 9]}\e[0m#{key[9..]}", call)
    add("toolResult", [block("#{key}\n#{key[0, 5]}\r#{key[5..]}")], toolCallId: "c1", toolName: "bash", isError: false)
    add("bashExecution", nil, command: "env", output: "KEY=#{key}", exitCode: 0, cancelled: false, truncated: false)
    session.rename("about #{key}")
    export("keys.html")
    export("keys.jsonl")

    ["keys.html", "keys.jsonl"].each do |name|
      text = written(name).gsub(/\\u001b\[\d*m|\\r/, "")
      refute_includes text, key, "the session was not exported without the key in #{name}"
      assert_includes text, "my key is [redacted]"
    end
  end

  def test_the_command_line_takes_out_the_keys_of_the_settings_and_the_environment
    stored = "sk-ant-auth-json-only-000000002"
    exported = "sk-openai-environment-only-0003"
    typed = "sk-ant-typed-on-the-line-000004"
    FileUtils.mkdir_p(File.join(@home, ".tlruby", "agent"))
    File.write(File.join(@home, ".tlruby", "agent", "auth.json"),
               JSON.generate("anthropic" => { "type" => "api_key", "key" => stored }), perm: 0o600)
    saved("s.jsonl", said("a1", nil, "user", "#{stored} and #{exported} and #{typed}"))
    status, _, err = cli("--export", "s.jsonl", "out.html", "--model", "claude-opus-5-5", "--api-key", typed,
                         env: { "OPENAI_API_KEY" => exported })

    assert_equal 0, status, "the session was not exported: #{err}"
    assert_includes written("out.html"), "[redacted] and [redacted] and [redacted]"
  end

  # ledger: REQ-EXPORT-1 "다른 사용자가 읽을 수 없는 권한으로 씀"
  # A key that a command gives is known only once it is run, and --export
  # runs none: the output says which keys may still be in the file.
  def test_the_command_line_runs_no_key_command_and_says_what_it_could_not_take_out
    agent = File.join(@home, ".tlruby", "agent")
    FileUtils.mkdir_p(agent)
    marker = File.join(@home, "ran")
    File.write(File.join(agent, "auth.json"),
               JSON.generate("anthropic" => { "type" => "api_key", "key" => "!touch #{marker}; echo key" }), perm: 0o600)
    File.write(File.join(agent, "models.json"),
               JSON.generate("providers" => { "openai" => { "apiKey" => "!touch #{marker}; echo key" } }), perm: 0o600)
    saved("s.jsonl", said("a1", nil, "user", "hi"))

    status, out, err = cli("--export", "s.jsonl", "out.html")

    assert_equal 0, status, err
    refute_path_exists marker
    assert_includes out, "The keys that a command gives for anthropic, openai were not taken out: " \
                         "--export runs no command. Look for them in the file.\n"
  end

  def test_the_command_line_says_nothing_of_commands_where_no_key_comes_from_one
    saved("s.jsonl", said("a1", nil, "user", "hi"))

    status, out, err = cli("--export", "s.jsonl", "out.html")

    assert_equal 0, status, err
    refute_includes out, "command"
  end

  def test_the_file_can_be_read_by_its_owner_only
    talk
    was = File.umask(0)
    begin
      export("page.html")
      export("file.jsonl")
    ensure
      File.umask(was)
    end

    modes = ["page.html", "file.jsonl"].map do |name|
      written(name)
      File.stat(at(name)).mode & 0o777
    end
    assert_equal [0o600, 0o600], modes, "the session was not exported as a private file"
    assert_equal ["file.jsonl", "page.html"], files
  end
end

class ExportCommandLineTest < Minitest::Test
  include ExportScene

  def test_a_session_is_named_by_path_or_by_part_of_its_id
    folder = session_folder(@home, @folder)
    FileUtils.mkdir_p(folder)
    write_session(File.join(folder, "2025_x.jsonl"), header(@folder, id: "abc123-full"),
                  said("a1", nil, "user", "found by its id"))
    status, _, err = cli("--export", "abc1", "by-id.html")

    assert_equal 0, status, "the session was not exported: #{err}"
    assert_includes written("by-id.html"), "found by its id"
    status, out, = cli("--export", "abc123-full")
    assert_equal 0, status
    assert_match(/tlruby-session-[\d-]+-abc123fu\.html/, out)
    status, _, err = cli("--export", "zzz", "none.html")
    assert_equal [1, "Error: No session found matching 'zzz'\n"], [status, err]
  end

  def test_a_tilde_in_the_path_of_the_command_line_is_the_home_folder
    saved("s.jsonl", said("a1", nil, "user", "hi"))
    status, _, err = cli("--export", "s.jsonl", "~/from-cli.html")

    assert_equal 0, status, "the session was not exported: #{err}"
    assert_path_exists File.join(@home, "from-cli.html")
  end

  def test_options_of_a_run_are_refused_beside_export
    [%w[-p], %w[--mode json], %w[--acp], %w[-c], %w[-r], %w[--session x], %w[--session-id x], %w[--fork x],
     %w[--no-session], %w[--import-pi], %w[--name n], %w[@file]].each do |extra|
      status, _, err = cli("--export", "s.jsonl", *extra)

      assert_equal 1, status, "#{extra.first} was taken beside --export"
      assert_match(/--export.*cannot be combined|cannot be combined.*--export/, err)
    end
    status, _, err = cli("--export", "s.jsonl", "a.html", "b.html")
    assert_equal 1, status
    assert_includes err, "--export takes one path"
    status, _, err = cli("--export")
    assert_equal [1, "Error: --export requires a value\n"], [status, err]
    saved("only.jsonl", said("a1", nil, "user", "hello"))
    status, _, err = cli("--export", "")
    assert_equal [1, "Error: --export requires a session\n"], [status, err]
  end
end

# The run goes on and the keys go on while a file is written.
class ExportOnTheScreenTest < Minitest::Test
  include SessionFiles
  include TUISession

  # ledger: REQ-EXPORT-1 "답변이 나오는 동안 내보냄"
  def test_export_while_an_answer_arrives_writes_what_is_finished
    with_screen(long_answer(300, pause: 0.02)) do |screen, _server, project|
      ready(screen)
      ask(screen, "a long one")
      answered(screen, "word20 ")
      ask(screen, "/export during.html")
      screen.wait_for("Session exported to", "the session was not exported")
      page = File.read(File.join(project, "during.html"))
      answered(screen, "the-end", within: 30.0)

      assert_includes page, "a long one"
      refute_includes page, "the-end"
      assert_equal page, File.read(File.join(project, "during.html"))
    end
  end

  # ledger: REQ-EXPORT-1 "내보낸 JSONL을 --session으로 이어서 염"
  def test_an_exported_jsonl_is_gone_on_with_by_session
    ScreenFolder.make do |home|
      FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("first answer")),
                  FakeLLM.reply(FakeLLM.text_events("it goes on"))) do |url, server|
        _, err, status = tlruby(url, home, "-p", "first question", "--session", "talk.jsonl", chdir: home)
        assert_equal ["", 0], [err, status.exitstatus]
        _, err, status = tlruby(url, home, "--export", "talk.jsonl", "copy.jsonl", chdir: home)
        assert_equal ["", 0], [err, status.exitstatus], "the session was not exported"
        assert_equal 1, server.requests.size

        out, err, status = tlruby(url, home, "-p", "and then?", "--session", "copy.jsonl", chdir: home)
        assert_equal ["it goes on\n", "", 0], [out, err, status.exitstatus]
        said = server.requests.last.json.fetch("messages").map { |message| message.fetch("content") }.to_s
        ["first question", "first answer", "and then?"].each { |text| assert_includes said, text }
      end
    end
  end

  # ledger: REQ-EXPORT-1 "메시지 10,000개를 5초 안에 쓰고 그동안 키 입력이 막히지 않음"
  def test_ten_thousand_messages_are_written_within_5_seconds_without_holding_up_a_key
    ScreenFolder.make do |base|
      path = File.join(base, "long.jsonl")
      write_session(path, header(base), *long_conversation(5_000))
      with_screen(args: ["--session", path]) do |screen|
        ready(screen)
        screen.wait_for("answer number 5000", "the conversation never opened", within: 60.0)
        out = File.join(base, "long.html")
        screen.type("/export long.html")
        input_shows(screen, "/export long.html")
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        screen.key(:enter)
        # The first keys go in while the file is being made. None of these
        # letters is in the command line that is still to be cleared.
        keys = keystrokes(screen, "QWERTYUIOPASDF", every: 0.02)
        screen.wait_for("Session exported to", "the session was not exported")
        took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - began


        assert_time(took, :<=, 5.0 + (keys.size * 0.02), "writing 10,000 messages took #{took.round(1)} s")
        assert_time(timing("keys while 10,000 messages are exported", keys).p95, :<=, 50.0)
        assert_operator File.read(out).scan("answer number ").size, :==, 5_000
      end
    end
  end

  def long_conversation(pairs)
    (1..pairs).flat_map do |number|
      parent = number == 1 ? nil : "a#{number - 1}"
      [said("u#{number}", parent, "user", "question number #{number}"),
       said("a#{number}", "u#{number}", "assistant",
            "## Heading\nanswer number #{number} with `code` and a list\n- one\n- two\n```\nx = #{number}\n```")]
    end
  end
end
