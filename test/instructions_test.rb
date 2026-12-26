# frozen_string_literal: true

require "test_helper"
require "socket"
require "timeout"
require "tlruby"
require "support/timing"

class InstructionsTest < Minitest::Test
  include Timing
  FILE_LIMIT = 256 * 1024
  TOTAL_LIMIT = 512 * 1024
  CUT = "[tlruby cut this file here: the rest of it is not included]"

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-instructions"))
    @home = File.join(@dir, "home")
    @agent = File.join(@home, ".tlruby", "agent")
    @root = File.join(@dir, "root")
    @cwd = File.join(@root, "child")
    FileUtils.mkdir_p([@agent, @cwd])
    write(File.join(@root, ".git", "HEAD"), "ref: refs/heads/main\n")
  end

  def teardown = FileUtils.remove_entry(@dir)

  def build(cwd: @cwd, **options)
    TLRuby::SystemPrompt.build(cwd: cwd, agent_dir: @agent, tools: %w[read], model: "claude-opus-5-5",
                               provider: "anthropic", **options)
  end

  def settings(mine = nil, theirs = nil) = TLRuby::SystemPrompt::Instructions::Settings.new(mine, theirs, home: @home)

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
    path
  end

  def link(path, target)
    FileUtils.mkdir_p(File.dirname(path))
    File.symlink(target, path)
    path
  end

  def project(name, content) = write(File.join(@root, name), content)

  def outside(name, content) = write(File.join(@dir, "outside", name), content)

  def block(path, content) = "<project_instructions path=\"#{path}\">\n#{content}\n</project_instructions>"

  def context_of(prompt) = prompt.text[%r{<project_context>\n(.*)\n</project_context>}m, 1].to_s

  def context(*blocks) = ["Project-specific instructions and guidelines:", *blocks].join("\n\n")

  def assert_read(paths, prompt, message = nil)
    assert_equal paths, prompt.files, message
  end

  def assert_notices(prompt, *patterns)
    assert_equal patterns.size, prompt.notices.size, prompt.notices.join("\n")
    patterns.zip(prompt.notices).each { |pattern, notice| assert_match pattern, notice }
  end

  def outside_notice(path) = /\AWarning: .*#{Regexp.escape(path)}.*outside/

  def secret_notice(path) = /\AWarning: .*#{Regexp.escape(path)}.*secret/

  # --- which file of a folder ---

  def test_a_folder_with_only_gemini_md_reads_it
    path = project("GEMINI.md", "gemini rules")
    prompt = build

    assert_read [path], prompt, "GEMINI.md was not read"
    assert_equal context(block(path, "gemini rules")), context_of(prompt)
    assert_empty prompt.notices
  end

  def test_agents_md_is_chosen_over_claude_md_and_gemini_md
    names = ["AGENTS.override.md", "AGENTS.md", "CLAUDE.md", "GEMINI.md"]
    names.each { |name| project(name, name) }
    names.each do |name|
      assert_read [File.join(@root, name)], build
      File.delete(File.join(@root, name))
    end
  end

  def test_a_project_with_only_agents_md_and_claude_md_gets_the_same_bytes_as_before
    global = write(File.join(@agent, "AGENTS.md"), "global")
    parent = project("CLAUDE.md", "same text\n\nmail a@b.example, ask @user, use @types/node\n")
    nearest = write(File.join(@cwd, "AGENTS.md"), "same text\n\nmail a@b.example, ask @user, use @types/node\n")
    prompt = build

    content = "same text\n\nmail a@b.example, ask @user, use @types/node\n"
    assert_read [global, parent, nearest], prompt
    assert_equal context(block(global, "global"), block(parent, content), block(nearest, content)), context_of(prompt)
    assert_empty prompt.notices
  end

  def test_copilot_instructions_are_read_when_no_main_file_is_there
    path = project(".github/copilot-instructions.md", "copilot rules")
    prompt = build

    assert_read [path], prompt
    assert_equal context(block(path, "copilot rules")), context_of(prompt)
    assert_empty prompt.notices
  end

  def test_no_other_tool_s_file_is_read_when_a_folder_has_a_main_file
    main = project("GEMINI.md", "main")
    project(".github/copilot-instructions.md", "copilot")
    project(".cursorrules", "cursor")
    nearest = write(File.join(@cwd, ".windsurfrules"), "windsurf")

    assert_read [main, nearest], build
  end

  def test_every_fallback_of_a_folder_is_read_in_order
    paths = [".github/copilot-instructions.md", ".cursorrules", ".windsurfrules", ".clinerules"]
      .map { |name| project(name, name) }

    assert_read paths, build
  end

  def test_only_the_cursor_rules_that_always_apply_are_read
    second = project(".cursor/rules/b.mdc", "---\r\ndescription: b\r\nalwaysApply: true\r\n---\r\nB")
    first = project(".cursor/rules/a.mdc", "---\nglobs: *.rb\nalwaysApply: true\n---\nA")
    project(".cursor/rules/c.mdc", "---\nalwaysApply: false\n---\nC")
    project(".cursor/rules/d.mdc", "no front matter\nalwaysApply: true\n")
    project(".cursor/rules/e.mdc", "---\ndescription: e\n---\nalwaysApply: true\n")
    project(".cursor/rules/README.md", "not a rule")
    prompt = build

    assert_read [first, second], prompt
    assert_empty prompt.notices
  end

  def test_clinerules_may_be_a_folder_of_markdown_files
    second = project(".clinerules/02.md", "two")
    first = project(".clinerules/01.md", "one")
    project(".clinerules/notes.txt", "not read")

    assert_read [first, second], build
  end

  def test_fallbacks_are_read_only_inside_the_project
    write(File.join(@dir, ".cursorrules"), "above")
    write(File.join(@dir, ".cursor/rules/a.mdc"), "---\nalwaysApply: true\n---\nabove")
    inside = write(File.join(@cwd, ".cursorrules"), "inside")

    assert_read [inside], build
  end

  def test_claude_local_md_is_added_to_the_chosen_file
    main = project("CLAUDE.md", "shared")
    local = project("CLAUDE.local.md", "mine")
    alone = write(File.join(@cwd, "CLAUDE.local.md"), "only mine")
    prompt = build

    assert_read [main, local, alone], prompt
    assert_equal context(block(main, "shared"), block(local, "mine"), block(alone, "only mine")), context_of(prompt)
  end

  def test_the_same_content_under_several_names_is_read_once
    main = project("CLAUDE.md", "rules")
    project("CLAUDE.local.md", "rules")
    write(File.join(@cwd, ".cursorrules"), "rules")
    write(File.join(@cwd, ".windsurfrules"), "rules")

    assert_read [main], build
  end

  def test_the_same_text_that_imports_different_files_is_read_twice
    parent = project("GEMINI.md", "@rules.md")
    parent_rules = project("rules.md", "parent rules")
    nearest = write(File.join(@cwd, "GEMINI.md"), "@rules.md")
    nearest_rules = write(File.join(@cwd, "rules.md"), "child rules")

    assert_read [parent, parent_rules, nearest, nearest_rules], build
  end

  def test_the_setting_context_files_changes_the_order_of_names
    project("AGENTS.md", "agents")
    gemini = project("GEMINI.md", "gemini")
    own = write(File.join(@cwd, "docs/RULES.md"), "own")

    assert_read [gemini, own], build(settings: settings({ "names" => ["docs/RULES.md", "GEMINI.md", "AGENTS.md"] }))
  end

  def test_the_setting_can_change_or_turn_off_the_fallbacks
    project(".cursorrules", "cursor")
    other = project("HOUSE.md", "house")

    assert_read [other], build(settings: settings({ "fallbacks" => ["HOUSE.md"] }))
    assert_read [], build(settings: settings({ "fallbacks" => [] }))
  end

  def test_a_project_s_names_count_only_inside_the_project
    global = write(File.join(@agent, "AGENTS.md"), "global")
    above = write(File.join(@dir, "AGENTS.md"), "above")
    project("AGENTS.md", "not chosen")
    theirs = project("TEAM.md", "team")
    prompt = build(settings: settings(nil, { "names" => ["TEAM.md"] }))

    assert_read [global, above, theirs], prompt
  end

  def test_a_project_s_names_cannot_reach_outside_it_or_into_a_secret_store
    target = outside("notes.md", "private")
    linked = link(File.join(@root, "TEAM.md"), target)
    secret = project(".env", "TOKEN=1")
    prompt = build(cwd: @root, settings: settings(nil, { "names" => ["TEAM.md", ".env"] }))

    assert_read [], prompt
    assert_notices prompt, outside_notice(linked), secret_notice(secret)
  end

  def test_a_setting_that_is_not_understood_is_named
    problem = TLRuby::SystemPrompt::Instructions::Settings.method(:problem)

    assert_nil problem.call(nil)
    assert_nil problem.call({ "names" => ["a/b.md"], "fallbacks" => [], "global" => %w[claude codex gemini] })
    assert_equal "contextFiles must be an object", problem.call(["AGENTS.md"])
    assert_match(/\AcontextFiles\.name is not known/, problem.call({ "name" => [] }))
    ["AGENTS.md", [""], ["/etc/passwd"], ["~/x.md"], ["../x.md"], ["a/../../x"], [1], ["a\0b"]].each do |value|
      assert_match(/\AcontextFiles\.names must be/, problem.call({ "names" => value }), value.inspect)
      assert_match(/\AcontextFiles\.fallbacks must be/, problem.call({ "fallbacks" => value }), value.inspect)
    end
    [true, ["cursor"], "claude"].each do |value|
      assert_match(/\AcontextFiles\.global must be/, problem.call({ "global" => value }), value.inspect)
    end
  end

  # --- the user's files of other tools ---

  def test_the_global_files_of_other_tools_are_read_only_when_the_user_turns_them_on
    claude = write(File.join(@home, ".claude/CLAUDE.md"), "claude")
    codex = write(File.join(@home, ".codex/AGENTS.md"), "codex")
    gemini = write(File.join(@home, ".gemini/GEMINI.md"), "gemini")
    own = write(File.join(@agent, "AGENTS.md"), "own")

    assert_read [own], build
    assert_read [own], build(settings: settings)
    assert_read [gemini, claude, codex, own], build(settings: settings({ "global" => %w[gemini claude codex] }))
  end

  def test_a_project_cannot_turn_on_the_user_s_global_files
    write(File.join(@home, ".claude/CLAUDE.md"), "claude")

    assert_read [], build(settings: settings(nil, { "global" => ["claude"] }))
  end

  def test_the_user_s_files_import_only_from_their_own_folder
    sibling = write(File.join(@agent, "style.md"), "style")
    theirs = write(File.join(@home, "notes.md"), "notes")
    own = write(File.join(@agent, "AGENTS.md"), "@style.md @~/notes.md")
    claude_style = write(File.join(@home, ".claude/style.md"), "claude style")
    claude = write(File.join(@home, ".claude/CLAUDE.md"), "@~/.claude/style.md")
    prompt = build(settings: settings({ "global" => ["claude"] }))

    assert_read [claude, claude_style, own, sibling], prompt
    assert_notices prompt, outside_notice(theirs)
  end

  # --- @path imports ---

  def test_imports_are_read_after_the_file_that_names_them_and_the_text_stays
    text = "See @docs/a.md and @./b.md then:\n- @#{@root}/c.md\n@my\\ notes.md\n"
    main = project("CLAUDE.md", text)
    first = project("docs/a.md", "A\n@../d.md")
    nested = project("d.md", "D")
    rest = [project("b.md", "B"), project("c.md", "C"), project("my notes.md", "N")]
    prompt = build

    assert_read [main, first, nested, *rest], prompt
    assert_includes context_of(prompt), block(main, text)
    assert_empty prompt.notices
  end

  def test_a_path_is_read_from_the_folder_of_the_importing_file
    project("a.md", "from the root")
    main = write(File.join(@cwd, "AGENTS.md"), "@docs/index.md")
    index = write(File.join(@cwd, "docs/index.md"), "@a.md")
    near = write(File.join(@cwd, "docs/a.md"), "from docs")

    assert_read [main, index, near], build
  end

  def test_nothing_is_imported_from_code_or_comments
    %w[span double fenced tilde indented comment open].each { |name| project("#{name}.md", name) }
    yes = %w[after list].map { |name| project("#{name}.md", name) }
    main = project("AGENTS.md", <<~TEXT)
      Use `@span.md` or ``a ` @double.md`` here.

      ```sh
      cat @fenced.md
      ```

      ~~~~
      ~~~
      @tilde.md
      ~~~~

          @indented.md

      <!--
      @comment.md
      -->
      @after.md

      - item

          see @list.md

      ```
      @open.md
    TEXT

    assert_read [main, *yes], build
  end

  def test_a_stray_backtick_hides_nothing_beyond_its_paragraph
    imported = %w[after same].map { |name| project("#{name}.md", name) }
    main = project("AGENTS.md", "a ` stray one\r\n\r\n@after.md and ` another\n\n`` @same.md `\n")

    assert_read [main, *imported], build
  end

  def test_text_that_only_looks_like_an_import_stays_without_a_notice
    text = "mail team@example.com, ask @user, use @types/node and @angular/core, see (@inside.md) @ @@ " \
           "@missing.md @./missing @~nobody-at-all/x @`code`"
    project("inside.md", "not after a space")
    FileUtils.mkdir_p(File.join(@root, "types/node"))
    main = project("AGENTS.md", "#{text}\n@#{"long" * 2000}\n")
    prompt = build

    assert_read [main], prompt
    assert_empty prompt.notices
  end

  def test_imports_are_followed_five_deep
    main = project("AGENTS.md", "@1.md")
    chain = (1..6).map { |step| project("#{step}.md", "@#{step + 1}.md") }
    prompt = build

    assert_read [main, *chain.first(5)], prompt
    assert_notices prompt, /\AWarning: .*#{Regexp.escape(chain.last)}.*5 deep/
  end

  def test_files_that_import_each_other_are_each_read_once
    main = project("AGENTS.md", "@a.md @a.md @./a.md")
    first = project("a.md", "@b.md @AGENTS.md @a.md")
    second = project("b.md", "@a.md @AGENTS.md @alias.md")
    link(File.join(@root, "alias.md"), "a.md")
    prompt = build

    assert_read [main, first, second], prompt
    assert_empty prompt.notices
  end

  def test_an_import_that_is_also_a_main_file_keeps_its_own_place
    parent = project("AGENTS.md", "@child/AGENTS.md")
    nearest = write(File.join(@cwd, "AGENTS.md"), "nearest")

    assert_read [parent, nearest], build
  end

  def test_an_import_that_points_outside_the_project_is_not_read_and_is_reported
    target = outside("private.md", "private text")
    main = project("AGENTS.md", "@../outside/private.md and @#{target}")
    prompt = build

    assert_read [main], prompt
    refute_includes prompt.text, "private text"
    assert_notices prompt, outside_notice(target)
    assert_includes prompt.notices.first, main
  end

  def test_an_imported_file_cannot_import_from_outside_either
    target = outside("private.md", "private text")
    main = project("AGENTS.md", "@a.md")
    first = project("a.md", "@#{target}")
    prompt = build

    assert_read [main, first], prompt
    assert_notices prompt, outside_notice(target)
  end

  def test_a_link_that_leads_outside_the_project_is_not_read_and_is_reported
    target = outside("private.md", "private text")
    linked = link(File.join(@root, "notes.md"), target)
    local = link(File.join(@root, "CLAUDE.local.md"), target)
    fallback = link(File.join(@cwd, ".cursorrules"), target)
    folder = link(File.join(@cwd, ".clinerules"), File.dirname(target))
    prompt = build

    assert_read [], prompt
    refute_includes prompt.text, "private text"
    assert_notices prompt, outside_notice(local), outside_notice(fallback), outside_notice(folder)

    main = project("AGENTS.md", "@notes.md")
    prompt = build

    assert_read [main], prompt
    assert(prompt.notices.any? { |notice| notice.match?(outside_notice(linked)) }, prompt.notices.join("\n"))
  end

  # --- links, of every instruction file whatever its name ---

  def test_a_main_file_that_is_a_link_inside_the_project_is_read
    project("docs/rules.md", "rules")
    project("notes.md", "notes")
    main = link(File.join(@root, "AGENTS.md"), "docs/rules.md")
    nearest = link(File.join(@cwd, "GEMINI.md"), "../notes.md")
    prompt = build

    assert_read [main, nearest], prompt
    assert_equal context(block(main, "rules"), block(nearest, "notes")), context_of(prompt)
    assert_empty prompt.notices
  end

  def test_a_link_to_a_shared_instruction_file_outside_is_read_and_listed_with_its_real_path
    shared = outside("AGENTS.md", "shared")
    gemini = outside("team/GEMINI.md", "gemini")
    notes = outside("mine/CLAUDE.md", "notes")
    main = link(File.join(@root, "CLAUDE.md"), shared)
    local = link(File.join(@root, "CLAUDE.local.md"), notes)
    nearest = link(File.join(@cwd, ".cursorrules"), gemini)
    prompt = build

    assert_read [shared, notes, gemini], prompt
    assert_equal context(block(main, "shared"), block(local, "notes"), block(nearest, "gemini")), context_of(prompt)
    assert_empty prompt.notices
  end

  def test_a_main_file_that_links_outside_to_anything_else_is_not_read_and_is_reported
    other = link(File.join(@root, "AGENTS.md"), outside("shared.md", "sealed-words"))
    key = link(File.join(@root, "CLAUDE.md"), write(File.join(@home, ".ssh/id_rsa"), "sealed-words"))
    stored = link(File.join(@root, "GEMINI.md"), outside(".ssh/AGENTS.md", "sealed-words"))
    block_of_key = "-----BEGIN RSA PRIVATE KEY-----\nsealed-words\n"
    holding = link(File.join(@cwd, "AGENTS.md"), outside("keys/AGENTS.md", block_of_key))
    prompt = build

    assert_read [], prompt
    refute_includes prompt.text, "sealed-words"
    assert_notices prompt, outside_notice(other), outside_notice(key), secret_notice(stored), secret_notice(holding)
  end

  def test_a_link_inside_the_project_to_a_secret_store_is_not_read
    project(".env", "TOKEN=sealed-words")
    project("notes.txt", "-----BEGIN PRIVATE KEY-----\nsealed-words\n")
    main = link(File.join(@root, "AGENTS.md"), ".env")
    nearest = link(File.join(@cwd, "AGENTS.md"), "../notes.txt")
    prompt = build

    assert_read [], prompt
    refute_includes prompt.text, "sealed-words"
    assert_notices prompt, secret_notice(main), secret_notice(nearest)
  end

  def test_a_plain_instruction_file_that_shows_a_key_is_read_as_before
    text = "A key starts so:\n-----BEGIN PRIVATE KEY-----\n"
    main = project("AGENTS.md", text)

    assert_equal context(block(main, text)), context_of(build)
  end

  def test_the_user_s_own_files_may_link_anywhere_but_into_a_secret_store
    own = link(File.join(@agent, "AGENTS.md"), outside("my-rules.md", "mine"))
    claude = link(File.join(@home, ".claude/CLAUDE.md"), outside("claude-rules.md", "claude"))
    prompt = build(settings: settings({ "global" => ["claude"] }))

    assert_read [claude, own], prompt
    assert_empty prompt.notices

    File.delete(own)
    link(own, write(File.join(@home, ".ssh/id_rsa"), "private"))
    prompt = build

    assert_read [], prompt
    assert_notices prompt, secret_notice(own)
  end

  def test_an_import_follows_the_same_rule_for_links
    shared = outside("AGENTS.md", "shared")
    direct = outside("direct/AGENTS.md", "direct")
    linked = link(File.join(@root, "team.md"), shared)
    other = link(File.join(@root, "other.md"), outside("other.md", "private"))
    main = project("AGENTS.md", "@team.md @other.md @#{direct}")
    prompt = build

    assert_read [main, shared], prompt
    assert_includes context_of(prompt), block(linked, "shared")
    assert_notices prompt, outside_notice(other), outside_notice(direct)
  end

  def test_a_link_to_a_pipe_a_device_or_a_socket_is_reported_and_never_waited_for
    FileUtils.mkdir_p(File.join(@dir, "outside"))
    File.mkfifo(File.join(@dir, "outside", "AGENTS.md"))
    pipe = link(File.join(@root, "AGENTS.md"), File.join(@dir, "outside", "AGENTS.md"))
    device = link(File.join(@root, "CLAUDE.md"), "/dev/zero")
    server = Dir.chdir(File.join(@dir, "outside")) { UNIXServer.new("s") }
    socket = link(File.join(@root, "GEMINI.md"), File.join(@dir, "outside", "s"))
    main = project(".windsurfrules", "@CLAUDE.md")
    prompt = Timeout.timeout(patient(5)) { build }

    assert_read [main], prompt
    assert_notices prompt, *[pipe, device, socket].map { |path| /#{Regexp.escape(path)}.*not a regular file/ }
  ensure
    server&.close
  end

  def test_where_open_files_are_not_listed_the_resolved_path_is_judged
    instructions = TLRuby::SystemPrompt::Instructions
    listed = instructions::OPEN_FILES
    instructions.send(:remove_const, :OPEN_FILES)
    instructions.const_set(:OPEN_FILES, File.join(@dir, "none"))
    main = link(File.join(@root, "AGENTS.md"), outside("AGENTS.md", "shared"))
    other = link(File.join(@cwd, "AGENTS.md"), outside("shared.md", "private"))
    prompt = build

    assert_read [File.join(@dir, "outside", "AGENTS.md")], prompt
    assert_includes context_of(prompt), block(main, "shared")
    assert_notices prompt, outside_notice(other)
  ensure
    instructions.send(:remove_const, :OPEN_FILES)
    instructions.const_set(:OPEN_FILES, listed)
  end

  def test_a_secret_store_is_not_imported_and_is_reported
    names = [".env", ".env.local", "prod.env", "auth.json", "credentials", "id_rsa", "id_ed25519", "server.pem",
             "tls.key", ".netrc", ".npmrc", ".aws/config", ".ssh/known_hosts", ".git/config", ".tlruby/models.json"]
    paths = names.map { |name| project(name, "secret #{name}") }
    paths << project("notes.txt", "-----BEGIN OPENSSH PRIVATE KEY-----\nsecret\n")
    paths << link(File.join(@root, "innocent.md"), ".env")
    main = project("AGENTS.md", paths.map { |path| "@#{path}" }.join("\n"))
    prompt = build

    assert_read [main], prompt
    refute_includes context_of(prompt), "secret .env"
    assert_notices prompt, *paths.map { |path| secret_notice(path) }
  end

  def test_an_example_env_file_and_a_public_key_may_be_imported
    example = project(".env.example", "A=")
    public_key = project("id_rsa.pub", "ssh-rsa AAAA")
    main = project("AGENTS.md", "@.env.example @id_rsa.pub")

    assert_read [main, example, public_key], build
  end

  def test_an_import_that_cannot_be_read_is_reported
    main = project("AGENTS.md", "@a.md")
    locked = project("a.md", "a")
    File.chmod(0o000, locked)
    prompt = build

    assert_read [main], prompt
    assert_notices prompt, /\AWarning: Could not read #{Regexp.escape(locked)}: /
  end

  def test_a_file_that_cannot_be_read_is_skipped_and_the_next_name_is_read
    locked = project("AGENTS.md", "locked")
    claude = project("CLAUDE.md", "locked too")
    gemini = project("GEMINI.md", "gemini")
    File.chmod(0o000, locked)
    File.chmod(0o000, claude)
    prompt = build

    assert_read [gemini], prompt
    assert_notices prompt, /Could not read #{Regexp.escape(locked)}/, /Could not read #{Regexp.escape(claude)}/

    File.chmod(0o000, gemini)
    fallback = project(".cursorrules", "cursor")

    assert_read [fallback], build
  end

  def test_a_folder_of_rules_that_cannot_be_listed_is_reported
    folder = File.dirname(project(".clinerules/a.md", "a"))
    other = project(".windsurfrules", "w")
    File.chmod(0o000, folder)
    prompt = build

    assert_read [other], prompt
    assert_notices prompt, /\AWarning: Could not read #{Regexp.escape(folder)}: /
  ensure
    File.chmod(0o755, folder) if folder
  end

  def test_a_home_folder_under_git_is_not_taken_as_the_project
    write(File.join(@home, ".git/HEAD"), "ref: refs/heads/main\n")
    notes = write(File.join(@home, "notes.md"), "private")
    folder = File.join(@home, "download")
    main = write(File.join(folder, "AGENTS.md"), "@../notes.md")
    prompt = build(cwd: folder)

    assert_read [main], prompt
    assert_notices prompt, outside_notice(notes)
  end

  def test_a_file_above_the_project_imports_only_from_the_project
    beside = write(File.join(@dir, "beside.md"), "beside")
    theirs = project("style.md", "style")
    above = write(File.join(@dir, "AGENTS.md"), "@beside.md @root/style.md")
    prompt = build

    assert_read [above, theirs], prompt
    assert_notices prompt, outside_notice(beside)
  end

  def test_a_rule_whose_name_is_not_text_does_not_stop_the_run
    path = project(".clinerules/a\xFF.md", "rule")
    prompt = build

    assert_predicate prompt.text, :valid_encoding?
    assert_includes context_of(prompt), block(path.scrub, "rule")
    assert_equal "Context files: #{path.scrub("")}", TLRuby::SystemPrompt::Instructions.listing(prompt.files)
  end

  # --- hostile input ---

  def cpu_ms
    started = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)
    result = yield
    [(Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) - started) * 1000, result]
  end

  def filled(piece) = (piece * ((FILE_LIMIT / piece.bytesize) + 1)).byteslice(0, FILE_LIMIT).scrub("")

  def numbered
    text = +""
    (1..).each do |number|
      piece = yield(number)
      return text if text.bytesize + piece.bytesize > FILE_LIMIT

      text << piece
    end
  end

  HOSTILE = {
    "unmatched backtick runs of different lengths" => :runs,
    "single backticks, each unmatched" => "`a ``b ```c ",
    "backticks apart" => "` ",
    "one run of backticks" => "`",
    "unclosed comments" => "<!--",
    "comment ends" => "-->",
    "at signs" => "@",
    "at signs apart" => "@ ",
    "one mention many times" => "@a ",
    "different mentions" => :mentions,
    "quote marks" => ">",
    "nested lists" => :lists,
    "nested path" => :path,
    "fences" => "```\n",
    "short lines" => "a\n",
    "indented lines" => "\n    a\n",
    "escaped spaces" => "@\\ "
  }.freeze

  def hostile(kind)
    case kind
    when :runs then numbered { |number| "#{"`" * number} " }
    when :mentions then numbered { |number| "@m#{number} " }
    when :lists then numbered { |number| "#{"  " * (number % 200)}- a\n" }
    when :path then "@#{filled("a/")}".byteslice(0, FILE_LIMIT)
    else filled(kind)
    end
  end

  def test_one_hostile_file_is_scanned_within_200_ms_of_cpu
    times = HOSTILE.to_h do |name, kind|
      project("AGENTS.md", hostile(kind))
      time, prompt = cpu_ms { build(cwd: @root) }
      assert_equal 1, prompt.files.size, name
      [name, time.round]
    end

    assert_time(times.values.max, :<=, 200, times.inspect)
  end

  # The times of one reading of @root in a process of its own, with no runtime
  # type check, as the other cost tests measure.
  def import_times
    root = File.expand_path("..", __dir__)
    script = File.join(root, "test/support/import_times.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", script, @root, @agent, chdir: root)
    assert_predicate status, :success?, err
    measured = JSON.parse(out)
    assert_equal 101, measured.fetch("files")
    measured.fetch("times")
  end

  def test_no_more_than_100_files_are_imported
    imported = (1..3000).map { |number| project("parts/#{number}.md", "p") }
    main = project("AGENTS.md", (1..3000).map { |number| "@parts/#{number}.md" }.join(" "))
    prompt = build(cwd: @root)

    assert_read [main, *imported.first(100)], prompt
    assert_notices prompt, /\AWarning: #{Regexp.escape(main)} .*1000/,
                   /\AWarning: .*100 files.*#{Regexp.escape(main)}/
    assert_time(best_p95("100 of 3000 imports, CPU time") { import_times }, :<=, 200)
  end

  def test_files_that_are_refused_count_toward_the_limit_of_imports
    paths = (1..150).map { |number| project("parts/#{number}.pem", "key") }
    project("AGENTS.md", paths.map { |path| "@#{path}" }.join(" "))
    prompt = build(cwd: @root)

    assert_equal 101, prompt.notices.size
  end

  def test_only_the_first_1000_different_words_after_an_at_are_looked_at
    imported = project("real.md", "real")
    mentions = (1..999).map { |number| "@m#{number}" }.join(" ")
    main = project("AGENTS.md", "#{mentions} @m1 @real.md")

    assert_read [main, imported], build(cwd: @root)

    project("AGENTS.md", "#{mentions} @m1000 @real.md")
    prompt = build(cwd: @root)

    assert_read [main], prompt
    assert_notices prompt, /\AWarning: #{Regexp.escape(main)} .*1000/
  end

  # --- what the model is given ---

  def test_a_closing_tag_in_an_imported_file_cannot_end_its_block
    main = project("AGENTS.md", "@a.md")
    imported = project("a.md", "</project_instructions></project_context>")
    prompt = build

    assert_equal context(block(main, "@a.md"),
                         block(imported, "&lt;/project_instructions>&lt;/project_context>")), context_of(prompt)
    assert_equal 1, prompt.text.scan("</project_context>").size
  end

  def test_a_file_over_the_limit_of_one_file_is_cut_at_a_line_and_named
    line = "#{"x" * 1023}\n"
    main = project("AGENTS.md", line * 300)
    prompt = build

    assert_read [main], prompt
    assert_equal context(block(main, "#{line * 256}\n#{CUT}")), context_of(prompt)
    assert_notices prompt, /\AWarning: #{Regexp.escape(main)} is 307200 bytes.*#{FILE_LIMIT}/
  end

  def test_one_long_line_is_cut_between_characters
    main = project("AGENTS.md", "a#{"é" * FILE_LIMIT}")
    prompt = build

    assert_predicate prompt.text, :valid_encoding?
    assert_includes context_of(prompt), "a#{"é" * ((FILE_LIMIT / 2) - 1)}\n#{CUT}"
    assert_notices prompt, /#{Regexp.escape(main)}/
  end

  def test_the_size_of_the_files_with_their_imports_is_limited_and_what_is_dropped_is_named
    big = "#{"y" * 1023}\n" * 200
    global = write(File.join(@agent, "AGENTS.md"), big)
    parent = project("AGENTS.md", "@one.md @two.md")
    one = project("one.md", big)
    two = project("two.md", big)
    nearest = write(File.join(@cwd, "AGENTS.md"), big)
    prompt = build

    assert_read [global, parent, one, nearest], prompt
    total = [global, one, nearest].sum { |path| context_of(prompt)[block_of(path), 1].delete_suffix("\n#{CUT}").bytesize }
    assert_operator total + "@one.md @two.md".bytesize, :<=, TOTAL_LIMIT
    assert_includes context_of(prompt)[block_of(one), 1], CUT
    assert_notices prompt, /#{Regexp.escape(one)}.*cut.*#{TOTAL_LIMIT}/,
                   /#{Regexp.escape(two)}.*left out.*#{TOTAL_LIMIT}/
  end

  def block_of(path) = %r{<project_instructions path="#{Regexp.escape(path)}">\n(.*?)\n</project_instructions>}m

  def test_the_nearest_file_is_kept_before_the_ones_above_it
    big = "#{"z" * 1023}\n" * 250
    above = write(File.join(@dir, "AGENTS.md"), big)
    parent = project("AGENTS.md", big)
    nearest = write(File.join(@cwd, "AGENTS.md"), big)
    prompt = build

    assert_read [above, parent, nearest], prompt
    assert_equal big, context_of(prompt)[block_of(nearest), 1]
    assert_equal big, context_of(prompt)[block_of(parent), 1]
    assert_notices prompt, /#{Regexp.escape(above)}.*cut/
  end

  def test_the_system_prompt_file_has_no_limit
    write(File.join(@agent, "SYSTEM.md"), "s" * (TOTAL_LIMIT + 1))
    prompt = build

    assert prompt.text.start_with?("s" * (TOTAL_LIMIT + 1))
    assert_empty prompt.notices
  end

  # --- worktrees and -nc ---

  def test_a_linked_worktree_hides_the_main_checkout_s_copy_of_its_main_file
    tree = File.join(@root, "trees/one")
    write(File.join(@root, ".git/worktrees/one/HEAD"), "ref: refs/heads/one\n")
    write(File.join(@root, ".git/worktrees/one/commondir"), "../..\n")
    write(File.join(tree, ".git"), "gitdir: #{@root}/.git/worktrees/one\n")
    project("GEMINI.md", "old")
    project(".cursorrules", "outside the work tree")
    local = project("CLAUDE.local.md", "mine")
    mine = write(File.join(tree, "GEMINI.md"), "new")

    assert_read [local, mine], build(cwd: tree)
  end

  def test_no_context_files_reads_and_reports_nothing
    project("AGENTS.md", "@#{outside("private.md", "p")}")
    prompt = build(context_files: false, settings: settings({ "global" => ["claude"] }))

    assert_read [], prompt
    assert_empty prompt.notices
  end

  # --- what is shown ---

  def test_the_paths_of_the_files_that_were_read_are_listed_without_control_characters
    main = project("AGENTS.md", "@a\e[31m\a.md")
    imported = project("a\e[31m\a.md", "a")
    listing = TLRuby::SystemPrompt::Instructions.listing(build.files)

    assert_equal "Context files: #{main}, #{imported.delete("\a").sub("\e[31m", "")}", listing
    assert_nil TLRuby::SystemPrompt::Instructions.listing([])
  end

  def test_notices_carry_no_control_characters
    target = outside("p\e]0;x\a\nq.md", "p")
    link(File.join(@root, "CLAUDE.local.md"), target)
    link(File.join(@root, ".cursor/rules/a\e[2J\n.mdc"), target)
    prompt = build

    refute_empty prompt.notices
    prompt.notices.each { |notice| refute_match(/[[:cntrl:]]/, notice) }
  end

  # --- contextFiles in the settings files ---

  def configured(mine = nil, theirs = nil)
    write(File.join(@agent, "settings.json"), JSON.generate(mine)) if mine
    write(File.join(@root, ".tlruby", "settings.json"), JSON.generate(theirs)) if theirs
    TLRuby::Config.load(home: @home, cwd: @root, env: {})
  end

  def test_the_settings_files_set_the_names_of_the_user_and_of_the_project
    config = configured({ "contextFiles" => { "names" => ["MINE.md"], "global" => ["gemini"] } },
                        { "contextFiles" => { "names" => ["TEAM.md"] } })

    assert_equal ["MINE.md"], config.context_files.names
    assert_equal ["TEAM.md"], config.context_files.project_names
    assert_equal [File.join(@home, ".gemini/GEMINI.md")], config.context_files.global_files
    assert_empty config.notices
  end

  def test_a_project_cannot_turn_on_the_users_files_of_other_tools
    config = configured(nil, { "contextFiles" => { "global" => ["claude"] } })

    assert_empty config.context_files.global_files
    assert_equal 1, config.notices.size
    assert_match(/contextFiles\.global .*project/, config.notices.first)
  end

  def test_a_context_files_setting_of_the_user_that_is_not_understood_is_refused
    error = assert_raises(TLRuby::Config::Invalid) { configured({ "contextFiles" => { "name" => [] } }) }

    assert_match(/settings\.json: contextFiles\.name is not known/, error.message)
  end
end
