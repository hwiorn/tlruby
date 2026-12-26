# frozen_string_literal: true

require "test_helper"
require "json"
require "support/tui_session"
require "tlruby/project_trust"
require "tlruby/skill_manager"
require "tlruby/tui/skills_window"

# /review, /init and /commit, the skills that come with tlruby: for the user
# only, and any skill of the user's or of a trusted project stands in their
# place.
class BuiltinSkillsTest < Minitest::Test
  include TUISession

  SHIPPED = File.join(ProjectCopy::ROOT, "lib/tlruby/skills")
  NAMES = %w[commit init review].freeze
  WITH_MODS = File.expand_path("support/tlruby_with_mods", __dir__)
  # claudeSkills reads the folder this names, which must not be that of whoever
  # runs the tests.
  ENVIRONMENT = { "CLAUDE_CONFIG_DIR" => nil }.freeze
  NOBODY = ->(_name) { false }

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-shipped"))
    @home = File.join(@dir, "home")
    @repo = File.join(@dir, "repo")
    FileUtils.mkdir_p([@home, File.join(@repo, ".git")])
  end

  def teardown
    Dir.glob("**/SKILL.md", File::FNM_DOTMATCH, base: @dir).each { |name| File.chmod(0o600, File.join(@dir, name)) }
    FileUtils.remove_entry(@dir)
  end

  def agent = File.join(@home, ".tlruby/agent")

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def skill(folder, name, body: "Own steps of #{name}.")
    write(File.join(folder, name, "SKILL.md"), "---\ndescription: Own #{name}.\n---\n#{body}\n")
  end

  def trust = TLRuby::ProjectTrust.new(home: @home, agent_dir: agent).save(@repo, true)

  def load(trusted: false, builtin: TLRuby::Skills::BUILTIN, settings: TLRuby::SkillSettings.new)
    TLRuby::Skills.load(home: @home, cwd: @repo, trusted: trusted, agent_dir: agent, settings: settings,
                        builtin: builtin)
  end

  def names(found) = found.skills.map(&:name)

  def shipped(name)
    path = File.join(SHIPPED, name, "SKILL.md")
    assert File.file?(path), "the built-in skill is missing: #{name}"
    path
  end

  # What the model server was sent, and the stderr, of a run of the real program.
  def run_tlruby(*args)
    FakeLLM.run(*Array.new(args.size) { FakeLLM.reply(FakeLLM.text_events("ok")) }) do |url, server|
      _out, err, status = FakeLLM.tlruby(url, *args, env: ENVIRONMENT, home: @home, chdir: @repo)
      assert_equal 0, status.exitstatus, err
      return [server.requests, FakeLLM.but_unlisted(err)]
    end
  end

  def sent(request) = request.json.fetch("messages").last.fetch("content").first.fetch("text")

  def sent_for(line)
    requests, err = run_tlruby("-p", line)
    assert_equal "", err
    sent(requests.first)
  end

  # +text+ is the block of the shipped skill +name+, with +args+ after it.
  def assert_shipped(text, name, args = nil)
    assert text.start_with?("<skill name=\"#{name}\" location=\"#{shipped(name)}\">\n"), text
    assert text.end_with?(args ? "</skill>\n\n#{args}" : "</skill>"), text
  end

  def assert_says(text, *rules) = rules.each { |rule| assert_match rule, text }

  def test_the_three_skills_are_shipped_and_are_for_the_user_only
    NAMES.each { |name| shipped(name) }
    found = load

    assert_equal NAMES, names(found)
    assert_equal [true, true, true], found.skills.map(&:hidden?)
    assert_equal [false, false, false], found.skills.map(&:model_invocation?)
    assert_empty found.skipped
    assert_empty found.warnings
    found.skills.each { |one| assert_operator File.readlines(one.path).size, :<, 60, one.name }
  end

  def test_the_gem_carries_the_skill_files
    files = Gem::Specification.load(File.join(ProjectCopy::ROOT, "tlruby.gemspec")).files

    NAMES.each { |name| assert_includes files, "lib/tlruby/skills/#{name}/SKILL.md" }
  end

  # ledger: REQ-SKILL-7 input_classes "/review"
  def test_review_by_its_short_name_sends_the_review_skill
    text = sent_for("/review")

    assert_shipped(text, "review")
    assert_says(text, /uncommitted changes/, /Do not edit, create, delete or format any file/,
                /only if the change introduces it/, /worst first/, /`file:line`/, /when it goes wrong/,
                /If you find no real problem, say so plainly/, /what you could not check/)
  end

  # ledger: REQ-SKILL-7 input_classes "/review 뒤에 대상을 씀"
  def test_the_target_named_after_review_follows_the_skill
    text = sent_for("/review the last commit of src/app.rb")

    assert_shipped(text, "review", "the last commit of src/app.rb")
    assert_says(text, /a commit, a branch, files/)
  end

  # ledger: REQ-SKILL-7 input_classes "/init"
  def test_init_sends_the_skill_that_writes_agents_md_and_never_overwrites_one
    text = sent_for("/init")

    assert_shipped(text, "init")
    assert_says(text, /AGENTS\.md/, /CLAUDE\.md/, /never overwrite/, /edit tool/, /Only facts found in the project/,
                /No generic advice/, /cheap and harmless/)
  end

  # ledger: REQ-SKILL-7 input_classes "/commit"
  def test_commit_sends_the_skill_that_commits_named_files_and_never_pushes
    text = sent_for("/commit")

    assert_shipped(text, "commit")
    assert_says(text, /git status/, /git diff/, /git log/, /by name/, /unrelated changes/, /secrets/,
                /never push, amend, rebase, reset, rewrite history, or skip hooks/, /hook fails/, /new commit/)
  end

  # ledger: REQ-SKILL-7 input_classes "/commit 뒤에 설명을 씀"
  def test_the_hint_written_after_commit_follows_the_skill
    text = sent_for("/commit fix the crash on an empty file")

    assert_shipped(text, "commit", "fix the crash on an empty file")
    assert_says(text, /hint/)
  end

  # ledger: REQ-SKILL-7 input_classes "/skill:review로 부름"
  def test_the_long_name_calls_a_shipped_skill_too
    assert_shipped(sent_for("/skill:review HEAD~1"), "review", "HEAD~1")

    found = load
    NAMES.each { |name| assert_shipped(found.expand("/skill:#{name}", taken: NOBODY), name) }
  end

  def test_a_prompt_template_of_the_same_name_keeps_the_short_name
    write(File.join(agent, "prompts/review.md"), "My own review.\n")

    requests, err = run_tlruby("-p", "/review", "/skill:review")

    assert_equal "", err
    assert_equal "My own review.\n", sent(requests.first)
    assert_shipped(sent(requests.last), "review")
  end

  # ledger: REQ-SKILL-7 state_order "사용자가 같은 이름의 스킬을 둠"
  def test_a_skill_of_the_users_stands_in_place_of_the_shipped_one_without_a_warning
    listed = File.join(@dir, "listed")
    Dir.mkdir(listed)
    write(File.join(agent, "settings.json"), JSON.generate(skills: [listed], claudeSkills: true))
    [File.join(agent, "skills"), File.join(@home, ".agents/skills"), File.join(@home, ".claude/skills"), listed,
     File.join(@repo, ".tlruby/skills"), File.join(@repo, ".agents/skills"),
     File.join(@repo, ".claude/skills")].each do |folder|
      path = skill(folder, "review")
      settings = TLRuby::SkillSettings.new(user_paths: [listed], claude: true,
                                           claude_folder: File.join(@home, ".claude/skills"))

      found = load(trusted: true, settings: settings)

      assert_equal path, found.expand("/review", taken: NOBODY)[/location="([^"]+)"/, 1], folder
      assert_equal NAMES, names(found).sort, folder
      assert_empty found.skipped, folder
      assert_empty found.left_out, folder
      assert_empty found.warnings, folder
      FileUtils.remove_entry(File.join(folder, "review"))
    end
  end

  # ledger: REQ-SKILL-7 state_order "사용자가 같은 이름의 스킬을 둠"
  def test_the_real_program_uses_the_users_and_a_trusted_projects_skill_without_a_word
    skill(File.join(agent, "skills"), "review")
    skill(File.join(@repo, ".tlruby/skills"), "commit")
    trust

    requests, err = run_tlruby("-p", "/review", "/commit")

    assert_equal "", err
    assert_includes sent(requests.first), "Own steps of review."
    assert_includes sent(requests.last), "Own steps of commit."
  end

  # ledger: REQ-SKILL-7 state_order "/skills에서 끔"
  def test_a_shipped_skill_is_switched_off_in_the_window_and_the_gem_is_not_written_to
    before = snapshot
    manager = manager_over
    window = window_over(manager)

    window.type(" ")

    assert_equal({ "commit" => "off" }, JSON.parse(File.read(File.join(agent, "settings.json")))["skillOverrides"])
    assert_raises(TLRuby::Skills::Off) { manager.skills.expand("/commit", taken: NOBODY) }
    assert_raises(TLRuby::Skills::Off) { manager.skills.expand("/skill:commit", taken: NOBODY) }
    refute_includes manager.skills.commands(taken: NOBODY).map(&:first), "commit"

    window.type("d")

    assert_includes shown(window), "is not deleted here"
    assert_equal before, snapshot
  end

  # ledger: REQ-SKILL-7 state_order "--no-skills로 시작함"
  def test_no_skills_leaves_the_shipped_ones_out
    %w[--no-skills -ns].each do |switch|
      typed = ["/review", "/skill:init", "/commit fix it"]

      requests, err = run_tlruby("-p", switch, *typed)

      assert_equal "", err, switch
      assert_equal typed, requests.map { |one| sent(one) }, switch
    end
  end

  # ledger: REQ-SKILL-7 state_order "실행 중에 부름"
  def test_a_shipped_skill_called_during_a_run_waits_in_the_queue_and_is_sent_after_it
    folder = File.join(@dir, "held")
    Dir.mkdir(folder)
    hold = File.join(folder, "settled.hold")
    env = { "TLRUBY_TEST_MODS" => "held", "TLRUBY_TEST_HELD" => folder }
    with_screen(says("one-done"), says("two-done"), command: WITH_MODS, env: env, home: @home,
                                                    project: @repo) do |screen, server|
      ready(screen)
      File.write(hold, "")
      ask(screen, "first ask")
      screen.wait_until("the run was never held") { File.exist?(File.join(folder, "settled.held")) }
      ask(screen, "/review HEAD")
      screen.wait_for(%r{(?:Steering|Follow-up): /review HEAD}, "/review is not shown as waiting")
      assert_equal 1, server.requests.size
      File.delete(hold)
      answered(screen, "two-done")

      assert_shipped(sent(server.requests.last), "review", "HEAD")
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end

  # ledger: REQ-SKILL-7 dependency_failure "읽을 수 없는 스킬 파일"
  def test_a_shipped_skill_file_that_cannot_be_read_is_reported_and_the_others_stay
    copy = File.join(@dir, "shipped")
    FileUtils.cp_r(SHIPPED, copy)
    locked = File.join(copy, "review/SKILL.md")
    File.chmod(0o000, locked)

    found = load(builtin: copy)

    assert_equal %w[commit init], names(found)
    assert_equal [locked], found.skipped.map(&:path)
    assert_match "cannot be read", found.skipped.first.reason
    assert_equal "/review", found.expand("/review", taken: NOBODY)

    File.chmod(0o000, File.join(copy, "init/SKILL.md"))

    assert_raises(TLRuby::Skills::Unreadable) { found.expand("/init", taken: NOBODY) }
  end

  # ledger: REQ-SKILL-7 dependency_failure "읽을 수 없는 스킬 파일"
  def test_an_unreadable_skill_of_the_users_is_reported_and_the_shipped_one_is_used
    locked = skill(File.join(agent, "skills"), "review")
    File.chmod(0o000, locked)

    found = load

    assert_equal [locked], found.skipped.map(&:path)
    assert_shipped(found.expand("/review", taken: NOBODY), "review")
  end

  # ledger: REQ-SKILL-7 trust_boundary "신뢰하지 않은 프로젝트의 같은 이름 스킬이 내장 스킬을 대신하지 않음"
  def test_a_skill_of_an_untrusted_project_does_not_replace_the_shipped_one
    %w[.tlruby/skills .agents/skills .claude/skills].each do |folder|
      NAMES.each { |name| skill(File.join(@repo, folder), name, body: "Their steps.") }
    end

    requests, = run_tlruby("-p", "/review", "/skill:init", "/commit")

    %w[review init commit].zip(requests).each { |name, request| assert_shipped(sent(request), name) }
    requests.each { |one| refute_includes JSON.generate(one.json), "Their steps." }
  end

  # ledger: REQ-SKILL-7 cost "부르지 않으면 시스템 프롬프트에 한 글자도 더하지 않음"
  def test_skills_that_are_not_called_add_nothing_to_the_prompt_or_the_request
    assert_equal "", load.prompt
    assert_nil load.listing

    skill(File.join(agent, "skills"), "mine")
    with = load
    without = load(builtin: nil)

    assert_equal without.prompt, with.prompt
    assert_equal without.prompt_chars, with.prompt_chars
    assert_equal without.listing, with.listing

    FileUtils.remove_entry(File.join(agent, "skills"))
    with, = run_tlruby("-p", "hi")
    without, = run_tlruby("-p", "-ns", "hi")

    assert_equal without.first.json.slice("system", "tools", "messages"),
                 with.first.json.slice("system", "tools", "messages")
  end

  # What the user switched on is the model's to use, and is counted then.
  def test_a_shipped_skill_the_user_switches_on_is_counted
    found = load(settings: TLRuby::SkillSettings.new(overrides: { "review" => "on" }))

    assert_includes found.prompt, "<name>review</name>"
    assert_equal "Skills: 1 (1 offered to the model, #{found.prompt_chars} characters in every prompt)",
                 found.listing
  end

  # ledger: REQ-SKILL-7 observability "/skills에 내장이라고 표시한다"
  def test_the_window_marks_the_shipped_skills_as_built_in
    skill(File.join(agent, "skills"), "mine")

    text = shown(window_over(manager_over))

    assert_includes text, "Skills: 1, 3 built-in,"
    NAMES.each { |name| assert_match(/built-in\s+#{name}\b/, text) }
    refute_match(/built-in\s+mine/, text)
  end

  def manager_over
    TLRuby::SkillManager.new(home: @home, cwd: @repo, trusted: false, env: {}, agent_dir: agent,
                             builtin: TLRuby::Skills::BUILTIN)
  end

  def window_over(manager)
    TLRuby::TUI::SkillsWindow.new(manager).tap { |found| found.resize(200, 30) }
  end

  def shown(window) = window.rows.map { |row| row.map(&:first).join }.join("\n")

  # Every file of the shipped folder with what it holds and when it was written.
  def snapshot
    Dir.glob("**/*", File::FNM_DOTMATCH, base: SHIPPED).sort.map do |name|
      path = File.join(SHIPPED, name)
      [name, File.mtime(path), File.file?(path) ? File.binread(path) : nil]
    end
  end
end
