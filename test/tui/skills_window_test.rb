# frozen_string_literal: true

require "test_helper"
require "support/git_repo"
require "json"
require "open3"
require "rbconfig"
require "support/timing"
require "tlruby/skill_manager"
require "tlruby/tui/skills_window"

# The /skills window over real files: what it shows, what its keys change, and
# what a deleted skill leaves behind.
class SkillsWindowTest < Minitest::Test
  include Timing

  CACHE = "Skills changed: the model gets the new list with the next message, and the prompt cache is made anew once."

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-manage"))
    @home = File.join(@dir, "home")
    @repo = File.join(@dir, "repo")
    FileUtils.mkdir_p([@home, File.join(@repo, ".git")])
  end

  def teardown
    # Joined, so that the file holds no opener of a block comment: the bad-case
    # check strips those before it looks for the test names.
    Dir.glob(File.join("**", "*"), File::FNM_DOTMATCH, base: @dir).each do |name|
      path = File.join(@dir, name)
      File.chmod(0o700, path) if !File.symlink?(path) && File.exist?(path)
    end
    FileUtils.remove_entry(@dir)
  end

  def own = File.join(@home, ".tlruby/agent/skills")
  def agents = File.join(@home, ".agents/skills")
  def claude = File.join(@home, ".claude/skills")
  def project = File.join(@repo, ".tlruby/skills")
  def settings_file = File.join(@home, ".tlruby/agent/settings.json")
  def trash = File.join(@home, ".tlruby/agent/trash")

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def skill(folder, name, description: "Does #{name}.", extra: "")
    write(File.join(folder, name, "SKILL.md"), "---\ndescription: #{description}\n#{extra}---\nBody of #{name}.\n")
  end

  def claude_on = write(settings_file, "{\n  \"claudeSkills\": true\n}\n")

  def manager(trusted: true, theirs: {}, taken: [], agent: File.join(@home, ".tlruby/agent"), **options)
    TLRuby::SkillManager.new(home: @home, cwd: @repo, trusted: trusted, env: {}, project_settings: theirs,
                             agent_dir: agent, taken: ->(name) { taken.include?(name) }, **options)
  end

  # tlruby's folder of the user's may be another one, as a profile's is.
  def test_the_settings_and_the_trash_are_those_of_the_agent_folder_given
    agent = File.join(@dir, "profile")
    skill(File.join(agent, "skills"), "moved")
    over = window(manager(agent: agent))

    press(over, " ")
    press(over, "d")
    answer(true)

    assert_equal({ "moved" => "name-only" },
                 JSON.parse(File.read(File.join(agent, "settings.json"))).fetch("skillOverrides"))
    assert_equal 1, Dir.glob("*", base: File.join(agent, "trash")).size
    refute_path_exists File.join(@home, ".tlruby")
  end

  def window(over = manager)
    TLRuby::TUI::SkillsWindow.new(over).tap { |found| found.resize(140, 30) }
  end

  def shown(window) = window.rows.map { |row| row.map(&:first).join }.join("\n")

  def cursor_line(window) = shown(window).lines.find { |line| line.start_with?("→ ") }.to_s

  def go_to(window, name)
    30.times do
      return window if cursor_line(window).match?(/ #{Regexp.escape(name)} /)

      window.perform("tui.select.down")
    end
    flunk "#{name} is not in the list:\n#{shown(window)}"
  end

  # A key; a question it asks is kept for #answer.
  def press(window, key)
    outcome = window.type(key)
    @asked = outcome if outcome.respond_to?(:answer)
    outcome
  end

  def answer(yes) = @asked.answer.call(yes)

  def test_what_is_typed_under_a_question_is_searched_and_neither_deletes_nor_switches
    skill(own, "dropper")
    found = go_to(window, "dropper")

    assert_predicate found, :takes_text?
    assert_equal :handled, found.fill("d")
    assert_equal :handled, found.fill("r")
    assert_match(/^> dr$/, shown(found).lines.map(&:rstrip).join("\n"))
    refute_path_exists settings_file
  end

  # What the window that Enter asks for says.
  def read(window) = window.perform("tui.select.confirm").text

  def overrides = JSON.parse(File.read(settings_file))["skillOverrides"]

  def trashed = Dir.glob("*", base: trash).sort

  def test_without_skills_the_window_says_so_and_its_keys_do_nothing
    found = window

    assert_includes shown(found), "Skills: 0, 0 characters in every prompt"
    assert_includes shown(found), "No skills"
    [" ", "d"].each { |key| assert_equal :handled, found.type(key) }
    %w[tui.select.down tui.select.confirm].each { |action| found.perform(action) }
    assert_equal :cancelled, found.perform("tui.select.cancel")
    refute File.exist?(settings_file)
  end

  def test_typing_finds_a_skill_by_its_name
    %w[pdf-tools notes deploy].each { |name| skill(own, name) }
    found = window

    %w[p d f].each { |key| found.type(key) }

    assert_includes cursor_line(found), "pdf-tools"
    refute_includes shown(found), "notes"
    refute_includes shown(found), "deploy"
    3.times { found.perform("tui.editor.deleteCharBackward") }
    assert_includes shown(found), "notes"
    found.type("/")
    %w[d e].each { |key| found.type(key) }
    assert_includes cursor_line(found), "deploy"
  end

  def test_a_skill_left_out_for_its_name_is_shown_with_both_places
    skill(own, "same")
    loser = skill(agents, "same")
    found = go_to(window(manager), "same")
    found.perform("tui.select.down")

    assert_match(/\.agents +same +left out/, cursor_line(found))
    press(found, " ")
    assert_includes shown(found), "left out, so it has no state"
    text = read(found)
    assert_includes text, "name \"same\" collision: ~/.tlruby/agent/skills/same/SKILL.md is used"
    assert_includes text, "~/.agents/skills/same/SKILL.md"
    assert File.exist?(loser)
    refute File.exist?(settings_file)
  end

  def test_a_skill_left_out_for_its_front_matter_is_shown_with_the_reason
    write(File.join(own, "broken/SKILL.md"), "---\ndescription: [unclosed\n---\n")

    found = window

    assert_match(/tlruby +broken +left out/, cursor_line(found))
    assert_includes read(found), "front matter is not valid YAML at line"
  end

  def test_enter_asks_for_a_window_of_the_text_and_leaves_the_list_as_it_is
    skill(own, "alpha")
    write(File.join(own, "long/SKILL.md"), "---\ndescription: d\n---\n#{(1..80).map { |n| "line #{n}\n" }.join}")
    found = go_to(window, "long")
    found.resize(100, 12)
    before = shown(found)

    card = found.perform("tui.select.confirm")

    assert_equal "Skill", card.title
    assert_includes card.text, "description: d"
    assert_includes card.text, "line 1\n"
    assert_includes card.text, "line 80"
    assert_equal before, shown(found)
    assert_includes cursor_line(found), "long"
  end

  def test_space_goes_through_the_four_states_in_turn
    path = skill(own, "pdf", description: "Reads PDF files.")
    before = File.read(path)
    over = manager
    found = window(over)
    seen = [[cursor_line(found)[/ pdf +(\S+)/, 1], over.skills.prompt]]

    4.times do
      press(found, " ")
      seen << [cursor_line(found)[/ pdf +(\S+)/, 1], over.skills.prompt, overrides.fetch("pdf")]
    end

    assert_equal %w[on name-only user-only off on], seen.map(&:first)
    assert_equal ["name-only", "user-invocable-only", "off", "on"], seen.drop(1).map(&:last)
    assert_includes seen[0][1], "Reads PDF files."
    refute_includes seen[1][1], "Reads PDF files."
    assert_includes seen[1][1], "<name>pdf</name>\n    <location>#{path}</location>"
    assert_equal ["", ""], [seen[2][1], seen[3][1]]
    assert_equal seen[0][1], seen[4][1]
    assert_equal before, File.read(path)
  end

  def test_a_skill_runs_by_its_name_alone
    skill(own, "pdf")
    over = manager

    sent = over.skills.expand("/pdf page 2", taken: ->(_) { false })

    assert_match(/\A<skill name="pdf" [^\n]*>\n.*Body of pdf\.\n<\/skill>\n\npage 2\z/m, sent)
    assert_equal sent, over.skills.expand("/skill:pdf page 2")
    assert_equal ["pdf"], over.skills.commands(taken: ->(_) { false }).map(&:first)
    assert_equal "/unknown", over.skills.expand("/unknown", taken: ->(_) { false })
  end

  def test_a_skill_of_tlrubys_folder_is_moved_to_the_trash_after_a_question
    path = skill(own, "gone")
    skill(own, "kept")
    found = go_to(window(manager(clock: -> { Time.new(2026, 12, 25, 9, 30, 5) })), "gone")

    press(found, "d")

    assert_includes @asked.text, "Move the skill gone to the trash?"
    assert_equal %w[No Yes], @asked.choices.map(&:title)
    refute_includes @asked.text, "git"
    assert File.exist?(path)
    answer(true)
    refute File.exist?(File.dirname(path))
    assert_equal ["20261225-093005-gone"], trashed
    assert_includes File.read(File.join(trash, "20261225-093005-gone/gone/SKILL.md")), "Body of gone."
    note = JSON.parse(File.read(File.join(trash, "20261225-093005-gone/from.json")))
    assert_equal File.dirname(path), note.fetch("from")
    refute_includes shown(found), " gone "
    assert_includes shown(found), "Moved to ~/.tlruby/agent/trash/20261225-093005-gone"
  end

  def test_a_skill_of_the_projects_folder_is_moved_and_said_to_be_tracked_by_git
    path = skill(project, "gone")
    FileUtils.remove_entry(File.join(@repo, ".git"))
    git("init", "-q")
    git("add", ".tlruby")
    found = go_to(window, "gone")

    press(found, "d")

    assert_includes @asked.text, "It is tracked by git."
    answer(true)
    refute File.exist?(path)
    assert_equal 1, trashed.size
  end

  def git(*arguments)
    environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [name, nil] }
    output, status = Open3.capture2e(environment, "git", "-C", @repo, *GIT_NO_MAINTENANCE, *arguments)
    assert_predicate status, :success?, output
  end

  def test_skills_of_other_tools_and_listed_folders_are_not_deleted
    listed = File.join(@dir, "listed")
    paths = [skill(claude, "c-user"), skill(File.join(@repo, ".claude/skills"), "c-project"),
             skill(agents, "a-user"), skill(File.join(@repo, ".agents/skills"), "a-project"), skill(listed, "elsewhere")]
    write(settings_file, JSON.generate("claudeSkills" => true, "skills" => [listed]))
    found = window

    %w[c-user c-project a-user a-project elsewhere].each do |name|
      press(go_to(found, name), "d")

      refute_includes shown(found), "to the trash?"
      assert_includes shown(found), "#{name} is not deleted here: only skills in tlruby's own folders are"
      assert_includes shown(found), "Space switches it off"
    end
    paths.each { |path| assert File.exist?(path) }
    refute File.exist?(trash)
  end

  def test_a_state_holds_after_a_restart_and_the_rest_of_the_file_is_as_it_was
    skill(own, "pdf")
    skill(own, "notes")
    write(settings_file, "{\n    \"defaultModel\": \"m\",\n    \"mine\": { \"a\":[1,2 ,3] },\n" \
                         "    \"skillOverrides\": {\n        \"other\": \"off\"\n    },\n    \"z\": null\n}\n")
    theirs = write(File.join(@repo, ".tlruby/settings.json"), "{}\n")
    found = go_to(window, "pdf")

    3.times { press(found, " ") }

    assert_equal "{\n    \"defaultModel\": \"m\",\n    \"mine\": { \"a\":[1,2 ,3] },\n" \
                 "    \"skillOverrides\": {\n        \"other\": \"off\",\n        \"pdf\": \"off\"\n    },\n" \
                 "    \"z\": null\n}\n", File.read(settings_file)
    assert_equal "{}\n", File.read(theirs)
    again = manager
    assert_equal "off", again.skills.find("pdf").state
    refute_includes again.skills.prompt, "Does pdf."
  end

  def test_a_change_during_a_run_leaves_what_the_run_was_given
    skill(own, "pdf")
    over = manager
    given = over.skills.prompt
    found = window(over)

    3.times { press(found, " ") }

    assert_includes given, "Does pdf."
    assert_equal "", over.skills.prompt
    assert_predicate over, :changed?
    assert_equal CACHE, over.notice
  end

  def test_a_refused_question_moves_nothing
    path = skill(own, "kept")
    found = window
    # Left with Esc, and answered No.
    [nil, false].each do |refused|
      press(found, "d")
      answer(refused)

      assert_includes cursor_line(found), "kept"
      assert File.exist?(path)
    end
    refute File.exist?(trash)
  end

  def test_the_same_name_can_be_deleted_twice
    skill(own, "twice")
    skill(agents, "other")
    clock = -> { Time.new(2026, 12, 25, 9, 30, 5) }
    first = go_to(window(manager(clock: clock)), "twice")
    press(first, "d")
    answer(true)
    skill(own, "twice", description: "Second.")
    second = go_to(window(manager(clock: clock)), "twice")

    press(second, "d")
    answer(true)

    assert_equal ["20261225-093005-twice", "20261225-093005-twice-2"], trashed
    assert_includes File.read(File.join(trash, "20261225-093005-twice-2/twice/SKILL.md")), "Second."
  end

  def test_an_off_skill_called_by_name_says_that_it_is_off
    skill(own, "pdf")
    write(settings_file, JSON.generate("skillOverrides" => { "pdf" => "off" }))
    skills = manager.skills

    ["/pdf", "/skill:pdf now"].each do |line|
      error = assert_raises(TLRuby::Skills::Off) { skills.expand(line, taken: ->(_) { false }) }
      assert_equal "skill pdf is off: switch it on in /skills", error.message
    end
    assert_empty skills.commands(taken: ->(_) { false })
  end

  def test_a_built_in_command_of_the_same_name_wins_and_the_skill_is_named_in_full
    skill(own, "status")
    over = manager(taken: ["status"])
    taken = ->(name) { name == "status" }

    assert_equal "/status", over.skills.expand("/status", taken: taken)
    assert_includes over.skills.expand("/skill:status", taken: taken), "Body of status."
    assert_equal ["skill:status"], over.skills.commands(taken: taken).map(&:first)
    assert_equal ["/status is another command: run the skill status as /skill:status"],
                 over.skills.shadowed(taken: taken).map(&:text)
    assert_includes cursor_line(window(over)), "/skill:status"
  end

  def test_a_deleted_skill_can_be_moved_back_from_the_trash
    path = skill(own, "back")
    found = window
    press(found, "d")
    answer(true)
    folder = File.join(trash, trashed.fetch(0))

    from = JSON.parse(File.read(File.join(folder, "from.json"))).fetch("from")
    File.rename(File.join(folder, File.basename(from)), from)

    assert_equal ["back"], manager.skills.skills.map(&:name)
    assert File.exist?(path)
  end

  def test_settings_that_cannot_be_written_leave_the_state_as_it_was
    skip "root writes anything" if Process.uid.zero?

    skill(own, "pdf")
    write(settings_file, "{}\n")
    [[settings_file, 0o400, 0o600], [File.dirname(settings_file), 0o500, 0o700]].each do |path, locked, open|
      found = window
      File.chmod(locked, path)
      press(found, " ")
      File.chmod(open, path)

      assert_match(/pdf +on /, cursor_line(found))
      assert_includes shown(found), "settings.json: cannot be written"
      assert_equal "{}\n", File.read(settings_file)
    end
    write(settings_file, "{ broken")
    over = manager
    found = window(over)
    press(found, " ")
    assert_includes shown(found), "settings.json: cannot be written"
    assert_equal "{ broken", File.read(settings_file)
  end

  def test_a_skill_that_may_not_be_removed_stays
    skip "root removes anything" if Process.uid.zero?

    path = skill(own, "held")
    found = window
    File.chmod(0o500, own)

    press(found, "d")

    assert_includes shown(found), "held cannot be removed: no permission"
    File.chmod(0o700, own)
    press(found, "d")
    File.chmod(0o500, own)
    answer(true)
    assert_includes shown(found), "no permission"
    assert File.exist?(path)
    assert_empty trashed
  end

  def test_a_link_out_of_the_skill_folder_is_moved_as_a_link
    outside = skill(File.join(@dir, "outside"), "linked")
    FileUtils.mkdir_p(own)
    File.symlink(File.dirname(outside), File.join(own, "linked"))
    lone = write(File.join(@dir, "outside/lone.md"), "---\nname: lone\ndescription: d\n---\n")
    File.symlink(lone, File.join(own, "lone.md"))
    found = window

    %w[linked lone].each do |name|
      press(go_to(found, name), "d")
      answer(true)
    end

    assert File.exist?(outside)
    assert File.exist?(lone)
    refute File.symlink?(File.join(own, "linked"))
    moved = Dir.glob("*/{linked,lone.md}", base: trash).map { |name| File.join(trash, name) }
    assert_equal 2, moved.count { |path| File.symlink?(path) }
  end

  def test_a_skill_reached_through_a_linked_folder_is_not_deleted
    outside = skill(File.join(@dir, "outside/group"), "inside")
    FileUtils.mkdir_p(own)
    File.symlink(File.join(@dir, "outside/group"), File.join(own, "group"))
    found = window

    press(found, "d")

    assert_includes shown(found), "inside is reached through a link that leads out of its skill folder"
    assert File.exist?(outside)
  end

  def test_a_skill_folder_that_is_a_link_to_another_tools_folder_is_left_alone
    path = skill(claude, "theirs")
    FileUtils.mkdir_p(File.dirname(own))
    File.symlink(claude, own)
    found = window

    press(found, "d")

    assert_includes shown(found), "theirs is in a folder that other tools use"
    assert File.exist?(path)
  end

  def test_a_projects_skill_folder_that_links_out_of_the_project_is_left_alone
    outside = skill(File.join(@dir, "outside"), "far")
    FileUtils.mkdir_p(File.join(@repo, ".tlruby"))
    File.symlink(File.join(@dir, "outside"), project)
    found = window

    press(found, "d")

    assert_includes shown(found), "far is reached through a link that leads out of the project"
    assert File.exist?(outside)
  end

  def test_a_folder_swapped_for_a_link_after_the_question_is_refused
    path = skill(own, "swapped")
    precious = skill(File.join(@dir, "precious"), "swapped")
    found = window
    press(found, "d")
    File.rename(File.dirname(path), File.join(@dir, "aside"))
    File.symlink(File.dirname(precious), File.dirname(path))

    answer(true)

    assert_includes shown(found), "swapped has changed since you were asked: nothing was moved"
    assert File.symlink?(File.dirname(path))
    assert File.exist?(precious)
    assert_empty trashed
  end

  def test_across_file_systems_the_skill_is_copied_checked_and_then_removed
    path = skill(own, "far")
    folder = File.dirname(path)
    write(File.join(folder, "scripts/run.sh"), "#!/bin/sh\n")
    File.chmod(0o755, File.join(folder, "scripts/run.sh"))
    File.symlink("scripts/run.sh", File.join(folder, "run"))
    found = window(manager(rename: ->(_, _) { raise Errno::EXDEV }))

    press(found, "d")
    answer(true)

    refute File.exist?(folder)
    copy = File.join(trash, trashed.fetch(0), "far")
    assert_includes File.read(File.join(copy, "SKILL.md")), "Body of far."
    assert_equal "scripts/run.sh", File.readlink(File.join(copy, "run"))
    assert_equal 0o755, File.stat(File.join(copy, "scripts/run.sh")).mode & 0o777
  end

  def test_only_a_markdown_files_text_is_ever_read_out
    secret = write(File.join(@dir, "key.txt"), "sk-secret-listed\n")
    write(settings_file, JSON.generate("apiKey" => "sk-secret-settings", "skills" => [secret],
                                       "skillOverrides" => { "x" => "nonsense" }))
    found = window
    assert_match(/listed +key\.txt left out/, shown(found))

    2.times do
      text = read(found)

      assert_includes text, "(not a skill file)"
      refute_includes text, "sk-secret"
      found.perform("tui.select.down")
    end
  end

  def test_a_copy_across_file_systems_that_cannot_be_removed_is_said_and_kept
    skip "root removes anything" if Process.uid.zero?

    path = skill(own, "stuck")
    write(File.join(File.dirname(path), "scripts/run.sh"), "#!/bin/sh\n")
    File.chmod(0o500, File.join(File.dirname(path), "scripts"))
    found = window(manager(rename: ->(_, _) { raise Errno::EXDEV }))

    press(found, "d")
    answer(true)

    assert_includes shown(found), "is copied to the trash but could not be removed"
    assert_equal 1, trashed.size
    assert File.exist?(File.join(trash, trashed.fetch(0), "stuck/scripts/run.sh"))
  end

  def test_a_copy_across_file_systems_that_fails_leaves_the_skill_and_no_trash
    path = skill(own, "odd")
    File.mkfifo(File.join(File.dirname(path), "pipe"))
    found = window(manager(rename: ->(_, _) { raise Errno::EXDEV }))

    press(found, "d")
    answer(true)

    assert_includes shown(found), "is neither a file, a folder nor a link: nothing was removed"
    assert File.exist?(path)
    assert_empty trashed
  end

  def test_a_description_with_control_characters_cannot_reach_the_terminal
    write(File.join(own, "bad/SKILL.md"), "---\ndescription: \"a\\e]0;title\\a\\e[2Jb\"\n---\nbody \e[31m red\a\n")
    found = window

    list = shown(found)
    text = read(found)

    refute_match(/[[:cntrl:]&&[^\n]]/, list + text)
    assert_includes text, "body"
    assert_includes text, "red"
  end

  def test_an_untrusted_projects_skills_are_neither_shown_nor_deleted
    path = skill(project, "theirs")
    skill(File.join(@repo, ".claude/skills"), "theirs-too")
    over = manager(trusted: false)
    found = window(over)

    press(found, "d")

    assert_includes shown(found), "Skills: 0,"
    refute_includes shown(found), "theirs"
    assert File.exist?(path)
  end

  def test_a_projects_settings_can_restrict_a_skill_and_never_widen_it
    skill(own, "pdf")
    skill(own, "quiet")
    write(settings_file, JSON.generate("skillOverrides" => { "quiet" => "off" }))
    over = manager(theirs: { "skillOverrides" => { "pdf" => "name-only", "quiet" => "on" } })
    found = go_to(window(over), "pdf")

    states = Array.new(3) do
      press(found, " ")
      over.skills.find("pdf").state
    end

    assert_equal %w[user-invocable-only off name-only], states
    assert_equal "on", overrides.fetch("pdf")
    assert_equal "off", over.skills.find("quiet").state
  end

  def test_a_skill_its_front_matter_keeps_from_the_model_starts_as_user_only
    skill(own, "quiet", extra: "disable-model-invocation: true\n")
    over = manager
    found = window(over)
    assert_match(/quiet +user-only /, cursor_line(found))

    states = Array.new(4) do
      press(found, " ")
      over.skills.find("quiet").state
    end

    assert_equal %w[off on name-only user-invocable-only], states
  end

  def test_a_value_that_is_not_known_is_reported_and_counts_as_on
    skill(own, "pdf")
    write(settings_file, JSON.generate("skillOverrides" => { "pdf" => "sometimes" }))

    over = manager

    assert_equal "on", over.skills.find("pdf").state
    assert_includes over.skills.skipped.map(&:reason).join, "skillOverrides.pdf is not one of on, name-only, " \
                                                             "user-invocable-only, off; the skill counts as on"
  end

  def test_every_skill_shows_the_characters_it_adds_and_the_total_is_on_top
    skill(own, "one")
    skill(agents, "two", description: "A longer description of the second skill.")
    over = manager
    found = window(over)
    total = over.skills.prompt.strip.length

    assert_includes shown(found), "Skills: 2, #{total} characters in every prompt"
    counts = shown(found).scan(/(\d+) chars/).flatten.map(&:to_i)
    entries = over.skills.prompt.scan(/^  <skill>\n.*?^  <\/skill>\n/m).map(&:length)
    assert_equal entries, counts
    press(found, " ")
    assert_includes shown(found), "Skills: 2, #{over.skills.prompt.strip.length} characters in every prompt"
    assert_operator over.skills.prompt.strip.length, :<, total
  end

  def test_a_changed_list_says_that_the_prompt_cache_is_made_anew_once
    skill(own, "pdf")
    over = manager
    found = window(over)
    refute_includes shown(found), "cache"
    assert_nil over.notice

    press(found, " ")

    assert_includes shown(found), "the prompt cache is made anew once"
    assert_equal CACHE, over.notice
    3.times { press(found, " ") }
    refute_predicate over, :changed?
    assert_nil over.notice
  end

  def test_a_key_in_a_list_of_500_skills_takes_at_most_16_milliseconds
    500.times { |number| skill(own, "skill-#{number}", description: "Patterns for #{"long words here " * 25}") }
    script = File.expand_path("../support/skills_window_times.rb", __dir__)
    # The child takes the picker from where this process took it.
    project_lib = $LOADED_FEATURES.grep(%r{/tlruby/tui/picker\.rb\z}).first.delete_suffix("/tlruby/tui/picker.rb")

    p95 = best_p95("a key over 500 skills, CPU") do
      output, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-I", project_lib,
                                       script, @home, @repo)
      assert_predicate status, :success?, output
      JSON.parse(output.lines.last)
    end

    assert_operator p95, :<=, 16
  end
end
