# frozen_string_literal: true

# The discovery, validation and prompt cases are adapted from Pi
# (packages/coding-agent/test/skills.test.ts and its fixtures at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "json"
require "rbconfig"
require "support/fake_llm"
require "support/timing"
require "support/screen_folder"
require "support/tui_session"
require "tlruby/skills"
require "tlruby/skill_settings"

class SkillsTest < Minitest::Test
  include Timing

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-skills"))
    @home = File.join(@dir, "home")
    @repo = File.join(@dir, "repo")
    @cwd = File.join(@repo, "sub")
    FileUtils.mkdir_p([@home, @cwd, File.join(@repo, ".git")])
  end

  def teardown
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @dir).each do |name|
      path = File.join(@dir, name)
      File.chmod(0o700, path) if !File.symlink?(path) && File.exist?(path)
    end
    FileUtils.remove_entry(@dir)
  end

  def user = File.join(@home, ".tlruby/agent/skills")
  def agents = File.join(@home, ".agents/skills")
  def project = File.join(@cwd, ".tlruby/skills")
  def agent_of(home) = (File.join(home, ".tlruby/agent") if home.to_s.start_with?("/"))

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def skill(folder, name, description: "Does #{name}.", body: "Body of #{name}.", extra: "")
    front = "#{"description: #{description}\n" if description}#{extra}"
    write(File.join(folder, name, "SKILL.md"), "---\n#{front}---\n\n#{body}\n")
  end

  def load(trusted: true, home: @home, cwd: @cwd, settings: self.settings)
    TLRuby::Skills.load(home: home, cwd: cwd, trusted: trusted, agent_dir: agent_of(home), settings: settings)
  end

  def names(found = load) = found.skills.map(&:name)

  def reasons(notes) = notes.map { |note| [note.path, note.reason] }

  def test_skills_of_the_user_are_offered_with_name_description_and_path
    first = skill(user, "pdf-tools", description: "Reads PDF files.")
    second = skill(agents, "notes")

    found = load

    assert_equal [["pdf-tools", "Reads PDF files.", first], ["notes", "Does notes.", second]],
                 found.skills.map { |one| [one.name, one.description, one.path] }
    assert_empty found.skipped
    assert_empty found.warnings
    assert_equal File.dirname(first), found.find("pdf-tools").base_dir
  end

  def test_the_prompt_lists_skills_in_pis_format_and_escapes_xml
    path = skill(user, "xml", description: "'Use <special> & \"quoted\" it''s'")

    assert_equal <<~PROMPT.chomp, load.prompt


      The following skills provide specialized instructions for specific tasks.
      Use the read tool to load a skill's file when the task matches its description.
      Resolve relative paths against the skill's directory (parent of SKILL.md). Use absolute paths in tool calls.

      <available_skills>
        <skill>
          <name>xml</name>
          <description>Use &lt;special&gt; &amp; &quot;quoted&quot; it&apos;s</description>
          <location>#{path}</location>
        </skill>
      </available_skills>
    PROMPT
  end

  # allium:skill-body-on-demand
  def test_the_body_is_read_only_when_the_skill_is_used
    path = skill(user, "late", body: "old body")
    found = load
    File.write(path, "---\ndescription: d\n---\n\n new body \n")

    refute_includes found.prompt, "body"
    assert_equal "<skill name=\"late\" location=\"#{path}\">\nReferences are relative to #{File.dirname(path)}.\n\n" \
                 "new body\n</skill>", found.expand("/skill:late")
  end

  def test_a_skill_command_sends_the_body_and_the_arguments
    path = skill(user, "pdf", body: "# PDF\n\nRead it.")

    assert_equal "<skill name=\"pdf\" location=\"#{path}\">\nReferences are relative to #{File.dirname(path)}.\n\n" \
                 "# PDF\n\nRead it.\n</skill>\n\nextract report.pdf", load.expand("/skill:pdf  extract report.pdf ")
  end

  def test_text_that_names_no_known_skill_is_left_alone
    skill(user, "pdf")
    found = load

    ["/skill:nothing go", "/skill:", "hello /skill:pdf", "/pdf", "/skill:pdf\nrest"].each do |text|
      assert_equal text, found.expand(text)
    end
  end

  # allium:skill-body-on-demand
  def test_a_skill_that_cannot_be_read_when_used_is_an_error_naming_the_file
    path = skill(user, "gone")
    found = load
    File.delete(path)

    error = assert_raises(TLRuby::Skills::Unreadable) { found.expand("/skill:gone") }
    assert_includes error.message, path
  end

  def test_a_skill_without_a_description_is_left_out_with_the_reason
    none = skill(user, "none", description: nil, extra: "name: none\n")
    blank = skill(user, "blank", description: "'  '")
    bare = write(File.join(user, "bare/SKILL.md"), "# No front matter\n")

    found = load

    assert_empty found.skills
    assert_equal [[bare, "description is required"], [blank, "description is required"],
                  [none, "description is required"]], reasons(found.skipped)
  end

  def test_a_name_over_64_characters_is_offered_with_a_warning
    long = "this-is-a-very-long-skill-name-that-exceeds-the-sixty-four-character-limit-set-by-the-standard"
    path = skill(user, "long-name", extra: "name: #{long}\n")

    found = load

    assert_equal [long], names(found)
    assert_equal [[path, "name exceeds 64 characters (#{long.length})"]], reasons(found.warnings)
  end

  def test_names_that_break_the_naming_rules_are_offered_with_warnings
    skill(user, "a", extra: "name: Invalid_Name\n")
    skill(user, "b", extra: "name: bad--name\n")
    skill(user, "c", extra: "name: -edge-\n")

    found = load

    assert_equal %w[Invalid_Name bad--name -edge-], names(found)
    assert_equal ["name contains invalid characters (must be lowercase a-z, 0-9, hyphens only)",
                  "name must not contain consecutive hyphens", "name must not start or end with a hyphen"],
                 found.warnings.map(&:reason)
  end

  def test_the_folder_names_a_skill_that_does_not_name_itself
    skill(user, "different", extra: "name: other-name\n")
    skill(user, "from-folder")
    skill(user, "number", extra: "name: 12\n")

    assert_equal %w[other-name from-folder number], names
    assert_empty load.warnings
  end

  def test_a_long_description_is_offered_with_a_warning
    skill(user, "wordy", description: "a" * 1025)

    found = load

    assert_equal ["wordy"], names(found)
    assert_equal ["description exceeds 1024 characters (1025)"], found.warnings.map(&:reason)
  end

  def test_unknown_fields_are_ignored_and_a_block_description_keeps_its_lines
    write(File.join(user, "multi/SKILL.md"),
          "---\ndescription: |\n  Line one\n  Line two\nauthor: someone\nversion: 2\n---\nBody\n")

    found = load

    assert_equal "Line one\nLine two\n", found.skills.first.description
    assert_empty found.warnings + found.skipped
  end

  def test_invalid_yaml_leaves_a_skill_out_and_says_where
    path = write(File.join(user, "broken/SKILL.md"), "---\ndescription: [unclosed bracket\n---\nBody\n")

    found = load

    assert_equal [path], found.skipped.map(&:path)
    assert_match(/at line \d+/, found.skipped.first.reason)
  end

  def test_skills_in_subfolders_are_found
    skill(user, "group/child")
    skill(user, "deep/er/still/grand-child")

    assert_equal %w[grand-child child], names
  end

  def test_a_folder_with_a_skill_file_is_one_skill
    skill(user, "root")
    skill(user, "root/nested-child")

    assert_equal ["root"], names
  end

  def test_a_markdown_file_directly_in_tlrubys_skill_folder_is_a_skill
    write(File.join(user, "loose.md"), "---\nname: loose\ndescription: d\n---\n")
    write(File.join(user, "readme.md"), "# no description, so not a skill\n")
    write(File.join(user, "group/inside.md"), "---\nname: inside\ndescription: d\n---\n")

    found = load

    assert_equal ["loose"], names(found)
    assert_empty found.skipped
  end

  def test_in_agents_folders_markdown_counts_below_the_top_only
    write(File.join(agents, "top.md"), "---\nname: top\ndescription: d\n---\n")
    write(File.join(agents, "group/inside.md"), "---\nname: inside\ndescription: d\n---\n")

    assert_equal ["inside"], names
  end

  def test_dot_folders_node_modules_and_ignored_paths_are_not_walked
    skill(user, ".hidden")
    skill(user, "node_modules/dependency")
    skill(user, "from-gitignore")
    skill(user, "from-ignore")
    skill(user, "from-fdignore")
    skill(user, "group/private-one")
    skill(user, "kept")
    write(File.join(user, ".gitignore"), "from-gitignore/\n")
    write(File.join(user, ".ignore"), "from-ignore\n")
    write(File.join(user, ".fdignore"), "from-fd*\n")
    write(File.join(user, "group/.gitignore"), "private-*\n")

    assert_equal ["kept"], names
  end

  def test_links_to_folders_and_files_are_followed_and_each_file_counts_once
    outside = File.join(@dir, "outside")
    path = skill(outside, "linked")
    FileUtils.mkdir_p([user, agents])
    File.symlink(File.join(outside, "linked"), File.join(user, "linked"))
    File.symlink(File.join(outside, "linked"), File.join(agents, "again"))
    File.symlink(File.join(outside, "nowhere"), File.join(user, "broken"))

    found = load

    assert_equal [File.join(user, "linked/SKILL.md")], found.skills.map(&:path)
    assert_empty found.skipped + found.warnings
    assert_equal File.realpath(path), File.realpath(found.skills.first.path)
  end

  def test_links_that_point_back_at_themselves_are_reported_and_do_not_loop
    skill(user, "good")
    File.symlink(".", File.join(user, "self"))
    File.symlink("..", File.join(user, "good-parent"))
    File.symlink("spin", File.join(user, "spin"))
    FileUtils.mkdir_p(File.join(user, "knot"))
    File.symlink("SKILL.md", File.join(user, "knot/SKILL.md"))
    FileUtils.mkdir_p([File.join(user, "x"), File.join(user, "y")])
    File.symlink("../y", File.join(user, "x/to-y"))
    File.symlink("../x", File.join(user, "y/to-x"))

    found = load

    assert_equal ["good"], names(found)
    paths = found.skipped.map { |note| note.path.delete_prefix("#{user}/") }
    assert_equal %w[good-parent knot/SKILL.md self spin], paths.sort
  end

  def test_the_first_skill_found_keeps_a_shared_name_and_the_other_is_reported
    first = skill(File.join(user, "first"), "calendar")
    second = skill(File.join(user, "second"), "calendar")

    found = load

    assert_equal [first], found.skills.map(&:path)
    assert_equal [[second, "name \"calendar\" collision: #{first} is used"]], reasons(found.skipped)
  end

  def test_a_trusted_projects_skills_come_before_the_users
    mine = skill(user, "deploy", description: "mine")
    theirs = skill(project, "deploy", description: "theirs")

    found = load

    assert_equal [theirs], found.skills.map(&:path)
    assert_equal [mine], found.skipped.map(&:path)
  end

  def test_agents_folders_are_read_up_to_the_repository_root
    skill(File.join(@cwd, ".agents/skills"), "here")
    skill(File.join(@repo, ".agents/skills"), "root")
    skill(File.join(@dir, ".agents/skills"), "above-the-repository")

    assert_equal %w[here root], names
  end

  def test_without_a_repository_agents_folders_are_read_all_the_way_up
    FileUtils.rmdir(File.join(@repo, ".git"))
    skill(File.join(@dir, ".agents/skills"), "above")

    assert_equal ["above"], names
  end

  def test_the_users_agents_folder_is_the_users_even_above_the_project
    cwd = File.join(@home, "work")
    FileUtils.mkdir_p(cwd)
    skill(agents, "own")

    assert_equal ["own"], names(load(trusted: false, cwd: cwd))
    assert_equal ["own"], names(load(trusted: true, cwd: cwd))
  end

  # allium:skill-body-on-demand
  def test_an_untrusted_projects_skills_are_not_read
    skill(user, "mine")
    skill(project, "theirs")
    skill(File.join(@cwd, ".agents/skills"), "agents-here")
    skill(File.join(@repo, ".agents/skills"), "agents-root")
    write(File.join(project, "broken/SKILL.md"), "---\n[\n---\n")

    found = load(trusted: false)

    assert_equal ["mine"], names(found)
    assert_empty found.skipped + found.warnings
    refute_includes found.prompt, "theirs"
    assert_equal "/skill:theirs", found.expand("/skill:theirs")
  end

  def test_a_project_opened_through_a_link_gets_the_folders_of_the_real_project
    skill(File.join(@repo, ".agents/skills"), "real-root")
    elsewhere = File.join(@dir, "elsewhere")
    skill(File.join(elsewhere, ".agents/skills"), "beside-the-link")
    File.symlink(@cwd, File.join(elsewhere, "link"))

    assert_equal ["real-root"], names(load(cwd: File.join(elsewhere, "link")))
  end

  def test_pis_folders_are_never_read
    skill(File.join(@home, ".pi/agent/skills"), "pi-user")
    skill(File.join(@cwd, ".pi/skills"), "pi-project")

    assert_empty names
  end

  def test_without_a_usable_home_only_the_project_is_read
    skill(user, "mine")
    skill(project, "theirs")

    ["", nil, "relative"].each { |home| assert_equal ["theirs"], names(load(home: home)) }
  end

  def test_missing_folders_give_nothing_and_no_complaint
    found = load

    assert_empty found.skills + found.skipped + found.warnings
    assert_equal "", found.prompt
  end

  def test_a_skill_the_model_may_not_call_is_left_out_of_the_prompt_but_runs_by_command
    skill(user, "manual", extra: "disable-model-invocation: true\n", body: "by hand")
    skill(user, "auto")

    found = load

    assert_equal [true, false], found.skills.map(&:model_invocation?)
    refute_includes found.prompt, "manual"
    assert_includes found.prompt, "<name>auto</name>"
    assert_includes found.expand("/skill:manual"), "by hand"
  end

  def test_the_prompt_is_empty_when_no_skill_may_be_called_by_the_model
    skill(user, "manual", extra: "disable-model-invocation: true\n")

    assert_equal "", load.prompt
  end

  def test_an_unreadable_skill_does_not_stop_the_others
    skip "root reads anything" if Process.uid.zero?

    locked = skill(user, "locked")
    skill(user, "open")
    closed = File.join(user, "closed-folder")
    FileUtils.mkdir_p(closed)
    File.chmod(0o000, locked)
    File.chmod(0o000, closed)

    found = load

    assert_equal ["open"], names(found)
    assert_equal [closed, locked], found.skipped.map(&:path).sort
    assert(found.skipped.all? { |note| note.reason.include?("cannot be read") })
  end

  def test_every_skill_left_out_is_listed_with_its_path_and_reason
    none = skill(user, "none", description: nil)
    aliased = write(File.join(user, "aliased/SKILL.md"), "---\na: &a x\ndescription: *a\n---\n")

    assert_equal [[aliased, "front matter uses aliases, which are not allowed"], [none, "description is required"]],
                 reasons(load.skipped)
  end

  def test_nothing_shown_from_names_or_front_matter_has_control_characters
    skill(user, "esc", description: "\"a\\e[31mred\\a b\"", extra: "name: \"e\\e]0;x\\avil\\nname\"\n")
    hostile = skill(user, "bad\e[2Jfolder")

    found = load

    assert_equal ["evil name"], names(found)
    assert_equal "ared b", found.skills.first.description
    assert_equal [File.join(user, "badfolder")], found.skipped.map(&:path)
    assert_match "control characters", found.skipped.first.reason
    shown = found.prompt + (found.skipped + found.warnings).map { |note| note.path + note.reason }.join
    refute_match(/[[:cntrl:]&&[^\n]]/, shown)
    assert File.exist?(hostile)
  end

  def test_a_skill_file_at_the_top_of_a_folder_under_a_hostile_path_is_left_out
    cwd = File.join(@dir, "bad\e[2Jproject")
    write(File.join(cwd, ".tlruby/skills/SKILL.md"), "---\nname: top\ndescription: d\n---\n")

    found = load(cwd: cwd)

    assert_empty found.skills
    assert_equal ["path has control characters"], found.skipped.map(&:reason)
    refute_match(/[[:cntrl:]]/, found.skipped.first.path)
  end

  def test_a_file_name_that_is_not_utf8_is_left_out_with_the_reason
    skill(user, "fine")
    FileUtils.mkdir_p(File.join(user, "bad\xFF".b))

    found = load

    assert_equal ["fine"], names(found)
    assert_equal ["file name is not valid UTF-8"], found.skipped.map(&:reason)
  end

  def test_korean_folder_and_file_names_work
    path = skill(user, "회의록", description: "회의록을 정리합니다.")

    found = load(home: @home.b)

    assert_equal [["회의록", "회의록을 정리합니다.", path]], found.skills.map { |one| [one.name, one.description, one.path] }
    assert_includes found.expand("/skill:회의록 요약"), "요약"
  end

  def claude = File.join(@home, ".claude", "skills")

  def project_claude = File.join(@cwd, ".claude", "skills")

  def settings(mine = {}, theirs = {}, env: {})
    TLRuby::SkillSettings.read(mine, theirs, home: @home, cwd: @cwd, env: env, agent_dir: agent_of(@home))
  end

  def claude_on(env: {}) = settings({ "claudeSkills" => true }, env: env)

  def raw(folder, front, body: "Body\n") = write(File.join(folder, "SKILL.md"), "---\n#{front}---\n#{body}")

  def described(found) = found.skills.to_h { |one| [one.name, one.description] }

  def test_an_unquoted_description_with_a_colon_is_read
    raw(File.join(user, "rag"), "name: rag\ndescription: Production-grade patterns: prompt engineering, RAG\n",
        body: "Do it.\n")

    found = load

    assert_equal({ "rag" => "Production-grade patterns: prompt engineering, RAG" }, described(found))
    assert_empty found.warnings + found.skipped
    assert_match "Do it.", found.expand("/skill:rag")
  end

  def test_a_description_over_several_lines_is_read
    raw(File.join(user, "folded"), "description: >\n  Use when: x\n  and y\nargument-hint: [a] [b]\n")
    raw(File.join(user, "literal"), "description: |\n  one\n  two\nargument-hint: [a] [b]\n")
    raw(File.join(user, "plain"), "description: Use when doing x.\n  Triggers: a, b\n\n  More: c\nname: plain\n")
    raw(File.join(user, "quoted"), "description: \"one: two\n  three\"\nlicense: Apache: 2.0\n")

    found = load

    assert_equal({ "folded" => "Use when: x and y\n", "literal" => "one\ntwo\n",
                   "plain" => "Use when doing x. Triggers: a, b\nMore: c", "quoted" => "one: two three" },
                 described(found))
    assert_empty found.warnings + found.skipped
  end

  def test_claude_only_keys_are_ignored_without_a_warning
    keys = "allowed-tools:\n- Read\n- Bash(git:*)\nmodel: opus\nuser-invocable: false\ncontext: fork\n" \
           "agent: Explore\nhooks:\n  PreToolUse:\n    - matcher: Bash\nwhen_to_use: Always\n"
    raw(File.join(claude, "valid"), "name: valid\ndescription: Valid.\n#{keys}")
    raw(File.join(claude, "loose"), "name: loose\ndescription: Loose: yes\nargument-hint: [a] [b]\n#{keys}")

    found = load(settings: claude_on)

    assert_equal({ "loose" => "Loose: yes", "valid" => "Valid." }, described(found))
    assert_empty found.warnings + found.skipped
  end

  def test_the_model_stays_shut_out_of_a_skill_read_line_by_line
    raw(File.join(user, "quiet"), "description: Quiet: very\ndisable-model-invocation: true # by hand\n")
    raw(File.join(user, "open"), "description: Open: very\ndisable-model-invocation: false\n")

    found = load

    assert_equal [false, true], [found.find("quiet").model_invocation?, found.find("open").model_invocation?]
    refute_includes found.prompt, "Quiet: very"
    assert_empty found.warnings + found.skipped
  end

  def test_reading_line_by_line_takes_a_flag_and_an_empty_key_as_yaml_would
    raw(File.join(user, "text"), "name:\ndescription: Text: flag\ndisable-model-invocation: \"false\"\n")
    raw(File.join(user, "percent"), "description: % of work: all\n")

    found = load

    assert_equal %w[percent text], names(found).sort
    assert_predicate found.find("text"), :model_invocation?
    assert_equal "% of work: all", found.find("percent").description
    assert_empty found.warnings + found.skipped
  end

  def test_what_cannot_be_read_line_by_line_is_dropped_with_a_notice
    unsure = raw(File.join(user, "unsure"), "description: Unsure: very\ndisable-model-invocation: true: no\n")
    named = raw(File.join(user, "named"), "name: \"unterminated\ndescription: Named: badly\n")
    stray = raw(File.join(user, "stray"), "description: Stray: line\nand more of it\n")

    found = load

    assert_equal({ "named" => "Named: badly", "stray" => "Stray: line", "unsure" => "Unsure: very" },
                 described(found))
    refute_predicate found.find("unsure"), :model_invocation?
    assert_equal [[named, "front matter is not strict YAML; dropped: name"],
                  [stray, "front matter is not strict YAML; dropped: 1 line that is no key"],
                  [unsure, "front matter is not strict YAML; dropped: disable-model-invocation " \
                           "(the skill is not offered to the model)"]], reasons(found.warnings)
  end

  def test_a_description_whose_meaning_is_not_plain_keeps_the_strict_error
    values = ["[unclosed", "\"unclosed: x", "| x: y", "&a x: y", "!ruby/object:Object x: y", "*a x: y"]
    values.each_with_index { |value, at| raw(File.join(user, "s#{at}"), "description: #{value}\n") }

    found = load

    assert_empty found.skills
    assert_equal values.size, found.skipped.size
    found.skipped.each { |note| assert_match(/not valid YAML at line \d+|aliases|not allowed/, note.reason) }
  end

  def test_markdown_emphasis_at_the_start_of_a_description_is_text
    raw(File.join(user, "bold"), "description: **Important**: read this\n")

    assert_equal({ "bold" => "**Important**: read this" }, described(load))
  end

  def test_a_trusted_projects_claude_skills_are_read_by_themselves_up_to_the_repository_root
    skill(project_claude, "near")
    skill(File.join(@repo, ".claude", "skills"), "root")
    skill(File.join(@dir, ".claude", "skills"), "beyond")
    write(File.join(project_claude, "README.md"), "---\ndescription: Not a skill.\n---\n")
    write(File.join(project_claude, "group", "notes.md"), "---\ndescription: Not a skill either.\n---\n")

    assert_equal %w[near root], names
  end

  def test_an_untrusted_projects_claude_skills_are_not_read
    skill(project_claude, "near")
    skill(File.join(@repo, ".claude", "skills"), "root")

    found = load(trusted: false, settings: claude_on)

    assert_empty found.skills
    assert_empty found.skipped
  end

  def test_the_users_claude_skills_are_read_only_when_turned_on
    skill(claude, "mine")
    write(File.join(claude, "README.md"), "---\ndescription: Not a skill.\n---\n")

    assert_empty names
    assert_empty names(load(settings: settings({ "claudeSkills" => false })))
    assert_equal ["mine"], names(load(settings: claude_on))
    assert_equal ["mine"], names(load(trusted: false, settings: claude_on))
  end

  def test_the_users_claude_folder_is_not_taken_for_a_projects
    skill(claude, "mine")
    inside = File.join(@home, "work")
    FileUtils.mkdir_p(inside)
    File.symlink(File.join(@home, ".claude"), File.join(@repo, ".claude"))

    assert_empty names(load(cwd: inside))
    assert_empty names(load(cwd: @home))
    assert_empty names
  end

  def test_claude_config_dir_is_where_claudes_skills_are
    elsewhere = File.join(@dir, "elsewhere")
    skill(File.join(elsewhere, "skills"), "moved")
    skill(claude, "left-behind")
    env = { "CLAUDE_CONFIG_DIR" => elsewhere }

    assert_equal ["moved"], names(load(settings: claude_on(env: env)))
    assert_empty names(load(settings: settings(env: env)))
    assert_equal ["left-behind"], names(load(settings: claude_on(env: { "CLAUDE_CONFIG_DIR" => "" })))

    relative = load(settings: claude_on(env: { "CLAUDE_CONFIG_DIR" => ".claude" }))

    assert_empty relative.skills
    assert_equal [[".claude", "CLAUDE_CONFIG_DIR is not an absolute path: Claude's skills are not read"]],
                 reasons(relative.skipped)
  end

  def test_folders_listed_under_skills_in_the_settings_are_read
    skill(File.join(@home, "team"), "tilde")
    skill(File.join(@dir, "shared"), "absolute")
    write(File.join(@dir, "shared", "loose.md"), "---\nname: loose\ndescription: Lone.\n---\n")
    skill(File.join(@home, ".tlruby", "agent", "beside"), "from-agent-dir")
    skill(File.join(@cwd, ".tlruby", "extra"), "from-project-dir")
    one = write(File.join(@dir, "one", "single.md"), "---\nname: single\ndescription: One file.\n---\nBody\n")
    mine = { "skills" => ["~/team", "#{@dir}/shared", "beside", " #{one} "] }
    chosen = settings(mine, { "skills" => ["extra"] })

    found = load(settings: chosen)

    assert_equal %w[absolute from-agent-dir from-project-dir loose single tilde], names(found).sort
    assert_empty found.warnings + found.skipped
    assert_equal %w[absolute from-agent-dir loose single tilde], names(load(trusted: false, settings: chosen)).sort
  end

  # allium:scoped-skill-patterns
  def test_what_is_left_out_is_named_with_the_reason
    missing = File.join(@dir, "missing")
    text = write(File.join(@dir, "notes.txt"), "x")
    bare = write(File.join(@dir, "bare.md"), "# nothing\n")
    broken = write(File.join(@dir, "broken.md"), "---\n[\n---\n")
    empty = %w[! + -]

    found = load(settings: settings({ "skills" => [missing, text, bare, broken, "!old/**", "a*", *empty] }))

    assert_empty found.skills
    notes = reasons(found.skipped)
    invalid, others = notes.partition { |path, _| empty.include?(path) }
    assert_equal empty.sort, invalid.map(&:first).sort
    invalid.each { |_, reason| assert_match(/pattern|selector/i, reason) }
    invalid.each { |_, reason| refute_equal "patterns in the skills setting are not supported", reason }
    assert_equal [[missing, "is listed in the skills setting but not found"], [text, "is not a markdown file"],
                  [bare, "description is required"]], others[0, 3]
    assert_equal 4, others.size, "a valid pattern was reported"
    assert_equal broken, others.last.first
    assert_match "not valid YAML", others.last.last
  end

  # allium:scoped-skill-patterns
  def test_skill_patterns_filter_eligible_names_and_relative_paths_in_order
    team = File.join(@home, "team")
    %w[alpha draft old/drop old/keep old/deep/er release-a release-가 release-ab].each { |name| skill(team, name) }
    chosen = ->(*entries) { names(load(settings: settings({ "skills" => ["~/team", *entries] }))).sort }
    all = %w[alpha draft drop er keep release-a release-ab release-가]

    assert_equal all, chosen.call("*")
    assert_equal %w[alpha keep release-a release-ab release-가], chosen.call("!old/**", "+old/keep", "-draft")
    assert_equal all - %w[drop er keep], chosen.call("+old/keep", "!old/**")
    assert_equal all - %w[drop keep], chosen.call("!old/*")
    assert_equal %w[release-a release-가], chosen.call("release-?")
    assert_equal %w[keep release-a release-가], chosen.call("release-?", "+old/keep")

    skill(user, "draft-default")
    skill(project, "draft")
    scoped = load(settings: settings({ "skills" => ["~/team", "-draft", "-draft-default"] }))

    assert_equal all, names(scoped).sort
    assert_equal File.join(project, "draft/SKILL.md"), scoped.find("draft").path

    one = File.join(@dir, "one")
    two = File.join(@dir, "two")
    skill(one, "blocked/same")
    second = skill(two, "open/same")
    first = skill(one, "dup")
    later = skill(two, "dup")
    ordered = load(settings: settings({ "skills" => ["!blocked/**", one, two] }))

    assert_equal second, ordered.find("same")&.path
    assert_equal first, ordered.find("dup")&.path
    assert_equal [[later, "name \"dup\" collision: #{first} is used"]], reasons(ordered.skipped)
  end

  # allium:scoped-skill-patterns
  def test_a_skill_filter_never_admits_an_untrusted_disabled_or_ignored_source
    team = File.join(@home, "team")
    skill(team, "plain")
    skill(team, "shut")
    skill(team, "ignored/inside")
    skill(team, "silent", extra: "disable-model-invocation: true\n")
    write(File.join(team, ".gitignore"), "ignored/\n")
    skill(File.join(@home, "outside"), "escaped")
    skill(project, "theirs")
    mine = { "skills" => ["~/team", "+theirs", "+ignored/**", "+inside", "+../outside/**", "+escaped", "+shut",
                          "+silent", "!nothing-matches"],
             "skillOverrides" => { "shut" => "off" } }

    found = load(trusted: false, settings: settings(mine, { "skills" => ["!plain"] }))

    assert_empty found.skipped, "a valid pattern was reported"
    assert_equal %w[plain shut silent], names(found).sort
    refute_includes found.prompt, "<name>shut</name>"
    refute_includes found.prompt, "<name>silent</name>"
    assert_raises(TLRuby::Skills::Off) { found.expand("/skill:shut") }

    trusted = load(settings: settings({}, { "skills" => ["!plain", "!theirs"] }))

    assert_empty trusted.skipped
    assert_empty names(trusted), "the project's filter did not apply to its own skill"

    skill(user, "plain")

    assert_equal ["plain"], names(load(settings: settings({}, { "skills" => ["!plain", "!theirs"] })))
  end

  # allium:scoped-skill-patterns
  def test_overlapping_skill_filters_do_not_duplicate_files_or_reread_bodies
    team = File.join(@home, "team")
    paths = (0...200).map { |number| skill(team, "skill-#{number}", body: "old body #{number}") }
    skill(team, "outside-the-filters")
    entries = ["~/team", "~/team", "skill-*", "*-1*", "skill-1??", "+skill-7", "+skill-*", "!outside-*"]

    found = load(settings: settings({ "skills" => entries }))

    assert_equal paths.sort, found.skills.map(&:path).sort
    assert_empty found.skipped + found.warnings
    refute_includes found.prompt, "old body"
    File.write(paths[7], "---\ndescription: d\n---\nnew body\n")
    assert_includes found.expand("/skill:skill-7"), "new body"
  end

  def test_a_name_in_several_places_goes_to_the_first_found_and_names_both
    listed = File.join(@dir, "listed")
    project_listed = File.join(@dir, "project-listed")
    order = [project_listed, project, File.join(@cwd, ".agents", "skills"), project_claude,
             listed, user, agents, claude]
    paths = order.map { |folder| skill(folder, "same") }
    chosen = settings({ "skills" => [listed], "claudeSkills" => true }, { "skills" => [project_listed] })

    order.each_with_index do |folder, at|
      found = load(settings: chosen)

      assert_equal [paths[at]], found.skills.map(&:path)
      losers = found.skipped.reject { |note| note.reason.include?("not found") }
      assert_equal(paths.drop(at + 1).map { |path| [path, "name \"same\" collision: #{paths[at]} is used"] },
                   reasons(losers))
      FileUtils.rm_rf(folder)
    end
  end

  def test_the_same_file_reached_twice_is_not_a_collision
    skill(claude, "once")

    found = load(settings: settings({ "claudeSkills" => true, "skills" => ["~/.claude/skills"] }))

    assert_equal ["once"], names(found)
    assert_empty found.skipped
  end

  def test_a_skill_file_that_cannot_be_read_is_reported_and_the_rest_load
    locked = skill(claude, "locked")
    skill(claude, "fine")
    File.chmod(0o000, locked)

    found = load(settings: claude_on)

    assert_equal ["fine"], names(found)
    assert_equal [locked], found.skipped.map(&:path)
    assert_match "cannot be read", found.skipped.first.reason
  end

  def test_the_characters_added_to_every_prompt_can_be_shown
    assert_equal 0, load.prompt_chars
    assert_nil load.listing

    skill(user, "shown")
    one = load.prompt_chars
    skill(user, "silent", extra: "disable-model-invocation: true\n")
    found = load

    assert_equal found.prompt.strip.length, found.prompt_chars
    assert_equal one, found.prompt_chars
    assert_operator one, :>, "shown".length + "Does shown.".length
    assert_equal "Skills: 2 (1 offered to the model, #{one} characters in every prompt)", found.listing
  end

  # The count is made without writing the prompt and keeps what it counted: it
  # has to stay the prompt's own length through every state.
  def test_the_characters_counted_are_those_of_the_prompt_through_every_state
    %w[first second third].each { |name| skill(user, name, description: "Reads <#{name}> & \"writes\" 한글.") }
    found = load

    states = TLRuby::SkillSettings::STATES
    [states.fetch(1), states.fetch(2), states.fetch(3), states.fetch(0)].each do |state|
      found.restate(TLRuby::SkillSettings.new(overrides: { "second" => state }))

      assert_equal found.prompt.strip.length, found.prompt_chars, state
      assert_equal state, found.find("second").state
    end
    found.restate(TLRuby::SkillSettings.new(overrides: %w[first second third].to_h { |name| [name, states.last] }))
    assert_equal ["", 0], [found.prompt, found.prompt_chars]
  end

  # allium:skill-body-on-demand
  def test_two_hundred_skills_load_within_200_milliseconds
    moved = File.join(@dir, "claude-config")
    200.times do |number|
      raw(File.join(moved, "skills", "skill-#{number}"),
          "name: skill-#{number}\ndescription: Patterns: #{"long words here " * 30}\nargument-hint: [a] [b]\n",
          body: "line\n" * 200)
    end
    script = File.expand_path("support/skills_times.rb", __dir__)

    p95 = best_p95("loading 200 skills, CPU") do
      output, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), script,
                                       @home, @cwd, moved)
      assert_predicate status, :success?, output
      count, times = JSON.parse(output.lines.last)
      assert_equal 200, count
      times
    end

    assert_time(p95, :<=, 200)
  end

  def test_five_hundred_skills_load_within_300_milliseconds
    500.times { |number| skill(user, "skill-#{number}", body: "line\n" * 200) }
    script = File.expand_path("support/skills_times.rb", __dir__)

    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), script, @home, @cwd)

    assert_predicate status, :success?, output
    count, times = JSON.parse(output.lines.last)
    assert_equal 500, count
    assert_time(timing("loading 500 skills, CPU", times).median, :<=, 300)
  end
end

# The skills as the program offers them.
class SkillsWiringTest < Minitest::Test
  include TUISession

  def lay_skill(home, folder, name, body: "Steps of #{name}.")
    path = File.join(home, folder, name, "SKILL.md")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "---\ndescription: Does #{name}.\n---\n#{body}\n")
    path
  end

  def lay_filters(home, *entries)
    path = File.join(home, ".tlruby/agent/settings.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate("skills" => entries))
  end

  # allium:skill-body-on-demand
  def test_a_related_request_offers_metadata_then_reads_only_the_chosen_skill
    Dir.mktmpdir("tlruby-skill-home") do |folder|
      home = File.realpath(folder)
      chosen = lay_skill(home, ".tlruby/agent/skills", "pdf", body: "CHOSEN-BODY")
      other = lay_skill(home, ".tlruby/agent/skills", "notes", body: "OTHER-BODY")
      read = FakeLLM.reply(FakeLLM.tool_events(["call-1", "read", { "path" => chosen }]))
      FakeLLM.run(read, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
        _out, err, status = FakeLLM.tlruby(url, "-p", "read this report.pdf", home: home, chdir: home)

        assert_equal 0, status.exitstatus, err
        first, second = server.requests.map(&:json)
        offered = JSON.generate(first)
        ["<name>pdf</name>", "<description>Does pdf.</description>", "<location>#{chosen}</location>",
         "<location>#{other}</location>"].each { |wanted| assert_includes offered, wanted }
        refute_includes offered, "CHOSEN-BODY"
        refute_includes offered, "OTHER-BODY"
        assert_includes JSON.generate(second.fetch("messages")), "CHOSEN-BODY"
        refute_includes JSON.generate(second), "OTHER-BODY"
      end
    end
  end

  # allium:scoped-skill-patterns
  def test_the_program_lists_offers_and_runs_only_the_filtered_skills
    ScreenFolder.make do |base|
      home = File.join(base, "home")
      %w[kept-tool hidden-tool later-tool].each { |name| lay_skill(home, "team", name) }
      lay_filters(home, "~/team", "!hidden-*", "!later-*")
      with_screen(says("one"), says("two"), says("three"), says("four"), says("five"), home: home) do |screen, server|
        ready(screen)
        ask(screen, "/skill:kept-tool alpha")
        answered(screen, "one")
        offered = server.requests[0].json.fetch("system").to_json

        assert_includes offered, "<name>kept-tool</name>"
        refute_includes offered, "<name>hidden-tool</name>"
        refute_includes offered, "<name>later-tool</name>"
        assert_includes server.requests[0].last_said, "Steps of kept-tool."

        ask(screen, "/kept-tool beta")
        answered(screen, "two")
        assert_includes server.requests[1].last_said, "Steps of kept-tool."

        lay_filters(home, "~/team", "!hidden-*", "!kept-*")
        ask(screen, "/skills")
        screen.wait_for("characters in every prompt")
        screen.wait_for("later-tool")
        refute_includes screen.text, "hidden-tool"
        screen.key(:esc)
        screen.wait_gone("characters in every prompt")
        ask(screen, "/skill:later-tool gamma")
        answered(screen, "three")
        offered = server.requests[2].json.fetch("system").to_json

        assert_includes offered, "<name>later-tool</name>"
        refute_includes offered, "<name>kept-tool</name>"
        assert_includes server.requests[2].last_said, "Steps of later-tool."

        ask(screen, "/later-tool delta")
        answered(screen, "four")
        assert_includes server.requests[3].last_said, "Steps of later-tool."

        ask(screen, "/kept-tool epsilon")
        answered(screen, "five")
        refute_includes server.requests[4].last_said, "Steps of kept-tool."
      end
    end
  end

  def test_a_skill_of_the_user_is_offered_to_the_model
    Dir.mktmpdir("tlruby-skill-home") do |home|
      path = File.join(home, ".tlruby/agent/skills/pdf/SKILL.md")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "---\ndescription: Reads PDF files.\n---\n\nRead it.\n")
      FakeLLM.run(text: "ok") do |url, server|
        _out, err, status = FakeLLM.tlruby(url, "-p", "hi", home: home, chdir: home)

        assert_equal 0, status.exitstatus, err
        assert_includes JSON.generate(server.requests.first.json.fetch("system")), "<name>pdf</name>",
                        "the skill was not offered"
      end
    end
  end
end
