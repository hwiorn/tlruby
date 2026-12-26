# frozen_string_literal: true

# The store and detection cases are adapted from Pi (packages/coding-agent/test/
# trust-manager.test.ts and project-trust-saved-decision.test.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "json"
require "support/acp_app"
require "support/fake_llm"
require "support/tui_session"
require "tlruby/config"
require "tlruby/cli/args"
require "tlruby/cli/resources"
require "tlruby/project_trust"
require "tlruby/skills"
require "tlruby/prompt_templates"
require "tlruby/skill_settings"

class ProjectTrustTest < Minitest::Test
  Trust = TLRuby::ProjectTrust

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-trust"))
    @home = File.join(@dir, "home")
    @cwd = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, File.join(@cwd, ".git")])
  end

  def teardown
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @dir).each do |name|
      path = File.join(@dir, name)
      File.chmod(0o700, path) if File.exist?(path) && !File.symlink?(path)
    end
    FileUtils.remove_entry(@dir)
  end

  def agent = File.join(@home, ".tlruby/agent")
  def trust = Trust.new(home: @home, agent_dir: agent)
  def file = File.join(@home, ".tlruby/agent/trust.json")

  def give_skills(folder = @cwd)
    FileUtils.mkdir_p(File.join(folder, ".tlruby/skills/s"))
    File.write(File.join(folder, ".tlruby/skills/s/SKILL.md"), "---\ndescription: d\n---\n")
  end

  # Asks through +answer+ and says which folders were asked about.
  def resolve(cwd = @cwd, answer:)
    asked = [] #: Array[String]
    found = trust.resolve(cwd) do |folder|
      asked << folder
      answer
    end
    [found, asked]
  end

  def skill_settings(theirs = {}, env: {})
    TLRuby::SkillSettings.read({}, theirs, home: @home, cwd: @cwd, env: env, agent_dir: agent)
  end

  def test_a_project_with_claude_skills_alone_is_asked_about
    folder = File.join(@cwd, ".claude/skills")
    FileUtils.mkdir_p(folder)

    assert trust.required?(@cwd)
    asked = [] #: Array[String]
    trust.resolve(@cwd) do |_folder, used|
      asked.concat(used)
      false
    end
    assert_equal [folder], asked
  end

  def test_folders_a_projects_settings_list_are_asked_about
    listed = File.join(@dir, "elsewhere")
    FileUtils.mkdir_p(listed)
    settings = skill_settings({ "skills" => [listed, File.join(@dir, "missing")] })

    refute trust.required?(@cwd)
    assert trust.required?(@cwd, skills: settings)
    asked = [] #: Array[String]
    answer = trust.resolve(@cwd, skills: settings) do |_folder, used|
      asked.concat(used)
      false
    end
    refute_predicate answer, :trusted?
    assert_equal [listed], asked
  end

  def test_the_users_claude_folders_are_no_reason_to_ask
    FileUtils.mkdir_p(File.join(@home, ".claude/skills"))
    moved = File.join(@cwd, "config/.claude")
    FileUtils.mkdir_p(File.join(moved, "skills"))
    inside = File.join(@home, "work")
    FileUtils.mkdir_p(inside)

    refute trust.required?(inside)
    refute trust.required?(@home)
    refute trust.required?(File.dirname(moved), skills: skill_settings(env: { "CLAUDE_CONFIG_DIR" => moved }))
    assert trust.required?(File.dirname(moved))
  end

  def test_a_trusted_folder_is_remembered_in_a_private_file_in_pis_format
    give_skills
    old = File.umask(0)
    found, asked = resolve(answer: true)
    File.umask(old)

    assert_predicate found, :trusted?
    assert_empty found.notices
    assert_equal [@cwd], asked
    assert_equal "{\n  \"#{@cwd}\": true\n}\n", File.read(file)
    assert_equal trust.path, file
    assert_equal 0o600, File.stat(file).mode & 0o777
    assert_equal 0o700, File.stat(File.dirname(file)).mode & 0o777
    assert_equal %w[trust.json trust.json.lock], Dir.children(File.dirname(file)).sort
    assert_equal 0o600, File.stat("#{file}.lock").mode & 0o777
  end

  def test_a_refused_folder_stays_refused
    give_skills

    found, = resolve(answer: false)
    again, asked = resolve(answer: true)

    refute_predicate found, :trusted?
    refute_predicate again, :trusted?
    assert_empty asked
    assert_equal false, trust.decision(@cwd)
    assert_empty found.notices + again.notices
  end

  def test_a_question_left_unanswered_trusts_nothing_and_saves_nothing
    give_skills

    found, = resolve(answer: nil)
    again, asked = resolve(answer: true)

    refute_predicate found, :trusted?
    assert_equal [@cwd], asked
    assert_predicate again, :trusted?
  end

  def test_without_a_way_to_ask_nothing_is_trusted_and_the_user_is_told
    give_skills

    found = trust.resolve(@cwd)

    refute_predicate found, :trusted?
    assert_equal 1, found.notices.size
    assert_includes found.notices.first, @cwd
    assert_match "not used", found.notices.first
    refute_path_exists file
  end

  def test_a_saved_answer_is_not_asked_again
    give_skills
    resolve(answer: true)

    found, asked = resolve(answer: false)

    assert_predicate found, :trusted?
    assert_empty asked
    assert_predicate trust.resolve(@cwd), :trusted?
  end

  def test_an_answer_that_cannot_be_saved_holds_for_this_run_with_a_notice
    skip "root writes anywhere" if Process.uid.zero?

    give_skills
    folder = File.dirname(file)
    FileUtils.mkdir_p(folder)
    File.write(file, "{}\n")
    File.chmod(0o400, file)
    File.write("#{file}.lock", "")
    File.chmod(0o000, "#{file}.lock")

    found, asked = resolve(answer: true)

    assert_predicate found, :trusted?
    assert_equal [@cwd], asked
    assert_equal 1, found.notices.size
    assert_match "could not be saved", found.notices.first
    assert_equal "{}\n", File.read(file)
  end

  def test_a_home_that_cannot_be_written_to_still_applies_the_answer
    give_skills
    File.write(File.join(@home, ".tlruby"), "a file where the folder should be")

    found, = resolve(answer: true)

    assert_predicate found, :trusted?
    assert_match "could not be saved", found.notices.join
  end

  def test_a_save_in_progress_elsewhere_is_waited_for_only_so_long
    give_skills
    resolve(answer: false)
    File.open("#{file}.lock") do |holder|
      holder.flock(File::LOCK_EX)

      error = assert_raises(Trust::Unwritable) { trust.save(@cwd, true) }
      assert_match "lock", error.message
    end
    assert_equal false, trust.decision(@cwd)
  end

  def test_saves_from_many_processes_keep_every_answer
    folders = (1..6).map { |number| File.join(@dir, "p#{number}") }
    FileUtils.mkdir_p(folders)

    children = folders.map do |folder|
      fork do
        trust.save(folder, true)
        exit!(0)
      rescue Trust::Unwritable
        exit!(1)
      end
    end

    children.each { |child| assert_predicate Process.wait2(child).last, :success? }
    assert_equal folders, JSON.parse(File.read(file)).keys
  end

  def test_the_file_is_replaced_and_never_written_over
    give_skills
    trust.save(@cwd, true)
    File.open(file) do |before|
      trust.save(@dir, false)

      assert_equal "{\n  \"#{@cwd}\": true\n}\n", before.read
    end
    assert_equal [@dir, @cwd], JSON.parse(File.read(file)).keys
  end

  # As a settings file kept with one's dotfiles: the link stays a link.
  def test_a_trust_file_that_is_a_link_is_written_where_it_leads
    give_skills
    kept = File.join(@dir, "dotfiles", "trust.json")
    FileUtils.mkdir_p([File.dirname(kept), agent])
    File.write(kept, "{}\n")
    File.symlink(kept, file)

    trust.save(@cwd, true)

    assert File.symlink?(file), "the link was replaced by a file"
    assert_equal({ @cwd => true }, JSON.parse(File.read(kept)))
    assert_equal 0o600, File.stat(kept).mode & 0o777
    assert_equal true, trust.decision(@cwd)
  end

  def test_a_trust_file_link_to_a_file_not_there_yet_makes_it
    give_skills
    kept = File.join(@dir, "dotfiles", "trust.json")
    FileUtils.mkdir_p([File.dirname(kept), agent])
    File.symlink(kept, file)

    trust.save(@cwd, true)

    assert File.symlink?(file)
    assert_equal({ @cwd => true }, JSON.parse(File.read(kept)))
  end

  def test_a_project_cannot_mark_itself_trusted
    give_skills
    said_yes = JSON.generate(@cwd => true, "trust" => true, "trusted" => true)
    %w[.tlruby/trust.json .tlruby/agent/trust.json .tlruby/settings.json .pi/trust.json trust.json].each do |name|
      FileUtils.mkdir_p(File.dirname(File.join(@cwd, name)))
      File.write(File.join(@cwd, name), said_yes)
    end

    Dir.chdir(@cwd) do
      [@home, "", nil, ".", "home"].each do |home|
        theirs = (File.join(home, ".tlruby/agent") unless home.to_s.empty?)
        found = Trust.new(home: home, agent_dir: theirs).resolve(@cwd)

        refute_predicate found, :trusted?, home.inspect
      end
    end
  end

  def test_a_folder_opened_through_a_link_is_the_same_folder
    give_skills
    link = File.join(@dir, "link")
    File.symlink(@cwd, link)
    resolve(link, answer: true)

    found, asked = resolve(answer: false)

    assert_predicate found, :trusted?
    assert_empty asked
    assert_equal [@cwd], JSON.parse(File.read(file)).keys
    assert_equal true, trust.decision(link)
  end

  def test_a_link_to_an_untrusted_folder_inside_a_trusted_one_is_not_trusted
    outside = File.join(@dir, "outside")
    give_skills(outside)
    trust.save(@cwd, true)
    File.symlink(outside, File.join(@cwd, "inner"))

    assert_nil trust.decision(File.join(@cwd, "inner"))
  end

  # Pi
  def test_decisions_are_inherited_from_parent_folders
    child = File.join(@cwd, "child")
    FileUtils.mkdir_p(child)
    assert_nil trust.decision(child)

    trust.save(@cwd, true)
    assert_equal true, trust.decision(child)

    trust.save(child, false)
    assert_equal false, trust.decision(child)

    trust.save(child, nil)
    assert_equal true, trust.decision(child)
    assert_equal [@cwd], JSON.parse(File.read(file)).keys
  end

  def test_a_file_pi_wrote_is_read
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "\uFEFF{\n  \"#{@cwd}\": true,\n  \"#{@dir}\": null\n}\n")

    assert_equal true, trust.decision(@cwd)
    assert_nil trust.decision(@dir)
  end

  def test_a_broken_file_means_not_trusted_with_a_message_and_is_not_overwritten
    give_skills
    FileUtils.mkdir_p(File.dirname(file))
    ["{ not json", "[]", "{\"#{@cwd}\": \"yes\"}", "\xFF\xFE".b].each do |content|
      File.binwrite(file, content)

      found, asked = resolve(answer: true)

      refute_predicate found, :trusted?, content.inspect
      assert_empty asked
      assert_includes found.notices.join, file
      refute_match "yes", found.notices.join
      assert_raises(Trust::Unreadable) { trust.save(@cwd, true) }
      assert_equal content.b, File.binread(file)
    end
  end

  def test_an_unreadable_file_means_not_trusted_with_a_message
    give_skills
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, JSON.generate(@cwd => true))
    File.chmod(0o000, file)
    skip "root reads anything" if Process.uid.zero?

    found, asked = resolve(answer: true)

    refute_predicate found, :trusted?
    assert_empty asked
    assert_match "cannot be read", found.notices.join

    File.delete(file)
    File.mkfifo(file)
    refute_predicate trust.resolve(@cwd), :trusted?
  end

  # Pi
  def test_only_skills_and_templates_need_trust
    nested = File.join(@cwd, "nested")
    FileUtils.mkdir_p([File.join(@home, ".agents/skills"), File.join(@cwd, ".tlruby"), nested])
    File.write(File.join(@cwd, "AGENTS.md"), "x")
    File.write(File.join(@cwd, ".tlruby/settings.json"), "{}")
    refute trust.required?(@cwd)
    refute trust.required?(@home)

    [".tlruby/skills", ".tlruby/prompts", ".agents/skills"].each do |name|
      FileUtils.mkdir_p(File.join(@cwd, name))
      assert trust.required?(@cwd), name
      FileUtils.rmdir(File.join(@cwd, name))
    end
    FileUtils.mkdir_p(File.join(@cwd, ".agents/skills"))
    assert trust.required?(nested)
  end

  def test_a_link_to_the_users_own_agents_folder_is_not_the_projects
    FileUtils.mkdir_p([File.join(@home, ".agents/skills"), File.join(@cwd, ".agents")])
    File.symlink(File.join(@home, ".agents/skills"), File.join(@cwd, ".agents/skills"))

    refute trust.required?(@cwd)
  end

  # Pi
  def test_a_folder_with_nothing_to_trust_is_not_asked_about
    [[nil, true], [false, false], [true, true]].each do |saved, expected|
      trust.save(@cwd, saved)
      found, asked = resolve(answer: false)

      assert_equal expected, found.trusted?, saved.inspect
      assert_empty asked
      assert_empty found.notices
    end
  end

  def test_what_the_answer_allows_is_what_gets_loaded
    give_skills
    FileUtils.mkdir_p(File.join(@cwd, ".tlruby/prompts"))
    File.write(File.join(@cwd, ".tlruby/prompts/p.md"), "x")

    [false, true].each do |answer|
      trust.save(@cwd, answer)
      trusted = trust.resolve(@cwd).trusted?

      skills = TLRuby::Skills.load(home: @home, cwd: @cwd, trusted: trusted, agent_dir: agent)
      templates = TLRuby::PromptTemplates.load(cwd: @cwd, trusted: trusted, agent_dir: agent)

      assert_equal [answer ? 1 : 0] * 2, [skills.skills.size, templates.templates.size]
    end
  end

  def test_folder_names_are_shown_without_control_characters
    hostile = File.join(@dir, "evil\e[2Jfolder")
    give_skills(hostile)

    found = trust.resolve(hostile)

    refute_match(/[[:cntrl:]]/, found.notices.join)
  end

  def folder(*parts)
    path = File.join(*parts)
    FileUtils.mkdir_p(path)
    path
  end

  # What the block is given, or nil when nothing was asked.
  def question(cwd = @cwd, **options)
    asked = nil
    Trust.new(home: @home, agent_dir: agent, **options).resolve(cwd) do |project, used|
      asked = [project, used]
      nil
    end
    asked
  end

  # Someone who is not the owner of what these tests make.
  def other_user = Process.euid + 1

  def test_the_question_names_the_project_and_every_folder_that_would_be_used
    FileUtils.rmdir(File.join(@cwd, ".git"))
    skills = folder(@cwd, ".tlruby/skills")
    prompts = folder(@cwd, ".tlruby/prompts")
    here = folder(@cwd, ".agents/skills")
    above = folder(@dir, ".agents/skills")
    folder(@home, ".agents/skills")

    assert_equal [@cwd, [skills, here, above, prompts]], question
  end

  def test_the_folders_in_the_question_are_shown_without_control_characters
    hostile = File.join(@dir, "evil\e[2Jfolder")
    folder(hostile, ".tlruby/skills")

    asked = question(hostile)

    assert_equal [File.join(@dir, "evilfolder"), [File.join(@dir, "evilfolder/.tlruby/skills")]], asked
  end

  def test_a_folder_above_the_project_that_another_user_owns_is_never_used_and_is_reported
    skip "root owns what it makes, and root's folders are used" if Process.euid.zero?

    FileUtils.rmdir(File.join(@cwd, ".git"))
    give_skills
    here = folder(@cwd, ".agents/skills/own")
    planted = folder(@dir, ".agents/skills/planted")
    [here, planted].each { |path| File.write(File.join(path, "SKILL.md"), "---\ndescription: d\n---\n") }
    above = File.join(@dir, ".agents/skills")

    _, used = question(user: other_user)

    assert_equal [File.join(@cwd, ".tlruby/skills"), File.join(@cwd, ".agents/skills")], used
    [[true, %w[s own]], [false, []]].each do |trusted, names|
      found = TLRuby::Skills.load(home: @home, cwd: @cwd, trusted: trusted, agent_dir: agent, user: other_user)

      assert_equal names, found.skills.map(&:name)
      assert_equal [[above, "is not used: another user owns it"]], found.skipped.map { |n| [n.path, n.reason] }
    end
    found = TLRuby::Skills.load(home: @home, cwd: @cwd, trusted: true, agent_dir: agent)

    assert_includes found.skills.map(&:name), "planted"
  end

  def test_nothing_is_asked_when_the_only_folder_is_another_users_above_the_project
    skip "root owns what it makes, and root's folders are used" if Process.euid.zero?

    FileUtils.rmdir(File.join(@cwd, ".git"))
    folder(@dir, ".agents/skills")

    assert_nil question(user: other_user)
    assert_equal [@cwd, [File.join(@dir, ".agents/skills")]], question
  end

  def test_a_link_another_user_made_above_the_project_is_not_followed
    skip "root owns what it makes, and root's folders are used" if Process.euid.zero?

    FileUtils.rmdir(File.join(@cwd, ".git"))
    folder(@dir, ".agents")
    File.symlink("/usr/share", File.join(@dir, ".agents/skills"))

    assert_nil question(user: other_user)
  end

  def test_folders_of_root_are_used
    assert TLRuby::ResourceFiles.owned?("/usr/share", other_user)
  end

  # tlruby's folder of the user's may be another one, as a profile's is.
  def test_answers_and_the_users_files_are_those_of_the_agent_folder_given
    profile = File.join(@dir, "profile")
    FileUtils.mkdir_p([File.join(profile, "prompts"), File.join(profile, "skills/own")])
    File.write(File.join(profile, "prompts/p.md"), "x")
    File.write(File.join(profile, "skills/own/SKILL.md"), "---\ndescription: d\n---\n")

    Trust.new(home: @home, agent_dir: profile).save(@cwd, true)
    skills = TLRuby::Skills.load(home: @home, cwd: @cwd, trusted: false, agent_dir: profile)
    templates = TLRuby::PromptTemplates.load(cwd: @cwd, trusted: false, agent_dir: profile)

    assert_path_exists File.join(profile, "trust.json")
    refute_path_exists File.join(@home, ".tlruby")
    assert_equal [%w[own], %w[p]], [skills.skills.map(&:name), templates.templates.map(&:name)]
  end
end

# Trust where there is nobody to ask: print, JSON and ACP mode.
class ProjectTrustModesTest < Minitest::Test
  NOTICE = "this folder is not trusted"

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-trust-modes"))
    @home = File.join(@dir, "home")
    @cwd = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, File.join(@cwd, ".git")])
    lay(@cwd, ".tlruby/skills/deploy/SKILL.md", "---\ndescription: Deploys.\n---\nSteps of deploy.\n")
    lay(@cwd, ".tlruby/prompts/recap.md", "Review the project.\n")
  end

  def teardown = FileUtils.remove_entry(@dir)

  def lay(folder, path, content)
    target = File.join(folder, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  def trust(yes)
    TLRuby::ProjectTrust.new(home: @home, agent_dir: File.join(@home, ".tlruby/agent")).save(@cwd, yes)
  end

  # The stderr and the requests of a run with +args+.
  def run_with(*args)
    FakeLLM.run(text: "ok") do |url, server|
      _out, err, status = FakeLLM.tlruby(url, *args, home: @home, chdir: @cwd)
      assert_equal 0, status.exitstatus, err
      return [FakeLLM.but_unlisted(err), server.requests]
    end
  end

  def system_of(requests) = JSON.generate(requests.first.json.fetch("system"))

  def test_print_mode_uses_nothing_of_a_new_project_says_it_once_and_saves_nothing
    err, requests = run_with("-p", "/recap", "/deploy")

    assert_equal 1, err.scan(NOTICE).size, err
    refute_includes system_of(requests), "<name>deploy</name>"
    assert_equal(["/recap", "/deploy"], requests.map { |one| one.json["messages"].last["content"][0]["text"] })
    refute_path_exists File.join(@home, ".tlruby/agent/trust.json")
  end

  def test_print_mode_says_it_of_a_folder_that_was_refused_before
    trust(false)

    err, requests = run_with("-p", "hi")

    assert_equal 1, err.scan(NOTICE).size, err
    refute_includes system_of(requests), "<name>deploy</name>"
  end

  def test_no_approve_uses_nothing_of_a_trusted_project
    trust(true)

    err, requests = run_with("-p", "--no-approve", "hi")

    refute_includes err, NOTICE
    refute_includes system_of(requests), "<name>deploy</name>"
  end

  def test_print_mode_uses_the_skills_and_templates_of_a_trusted_project
    trust(true)

    err, requests = run_with("-p", "/recap")

    assert_equal "", err
    assert_includes system_of(requests), "<name>deploy</name>"
    assert_equal "Review the project.\n", requests.first.json["messages"].last["content"][0]["text"]
  end

  def test_json_mode_expands_a_skill_of_a_trusted_project
    trust(true)

    _err, requests = run_with("--mode", "json", "/skill:deploy now")

    sent = requests.first.json["messages"].last["content"][0]["text"]
    assert_includes sent, "Steps of deploy."
    assert sent.end_with?("</skill>\n\nnow"), sent
  end

  def test_an_editors_session_says_that_an_untrusted_projects_skills_are_not_used
    reply = FakeLLM.reply(FakeLLM.text_events("ok"))
    FakeLLM.run(reply) do |url, server|
      app = ACPApp.new(url, @home)
      begin
        app.initialize!({ session: { notices: {} } })
        session = app.new_session(@cwd)
        app.response_to(app.prompt(session, "/deploy"))

        said = app.updates.select { |update| update["sessionUpdate"] == "notice" }
        assert_equal 1, said.count { |update| JSON.generate(update).include?(NOTICE) }, JSON.generate(said)
        refute_includes system_of(server.requests), "<name>deploy</name>"
      ensure
        app.close
        assert_empty app.violations
      end
    end
  end

  def test_an_editors_session_expands_the_skill_a_prompt_names
    trust(true)
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, server|
      app = ACPApp.new(url, @home)
      begin
        app.initialize!
        session = app.new_session(@cwd)
        app.response_to(app.prompt(session, "/deploy now"))

        assert_includes system_of(server.requests), "<name>deploy</name>"
        assert_includes server.requests.first.json["messages"].last["content"][0]["text"], "Steps of deploy."
      ensure
        app.close
        assert_empty app.violations
      end
    end
  end
end

# Trust that came with nothing to ask about is no answer: skills that appear in
# a project after the start are not used, also when /skills reads them again.
class LaterSkillsTest < Minitest::Test
  include TUISession

  OURS = %w[agents-one claude-one own-one].freeze
  NOT_USED = "Project skills and prompt templates in %s are not used: this folder is not trusted. " \
             "Start tlruby again to be asked."

  def setup
    @dir = File.realpath(ScreenFolder.make)
    @home = File.join(@dir, "home")
    @cwd = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, File.join(@cwd, ".git")])
  end

  def teardown = FileUtils.remove_entry(@dir)

  def agent = File.join(@home, ".tlruby/agent")

  def skill(folder, name)
    path = File.join(folder, name, "SKILL.md")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "---\nname: #{name}\ndescription: Does #{name}.\n---\nSteps of #{name}.\n")
  end

  # A skill in each folder of the project's that skills are read from.
  def bring(cwd = @cwd)
    skill(File.join(cwd, ".tlruby/skills"), "own-one")
    skill(File.join(cwd, ".agents/skills"), "agents-one")
    skill(File.join(cwd, ".claude/skills"), "claude-one")
  end

  def resources(*argv, trusted: nil)
    TLRuby::ProjectTrust.new(home: @home, agent_dir: agent).save(@cwd, trusted) unless trusted.nil?
    config = TLRuby::Config.load(home: @home, cwd: @cwd, env: {})
    TLRuby::CLI::Resources.new(TLRuby::CLI::Args.parse(argv), config: config, home: @home, cwd: @cwd, env: {},
                                                              agent_dir: agent)
                          .tap { |made| made.open(screen: false) }
  end

  def manager(made) = made.manager(taken: ->(_) { false })

  # The skills that are not tlruby's own, as /skills lists them.
  def listed(manager) = manager.entries.reject { |entry| entry.origin == :builtin }.map(&:name).sort

  def test_the_manager_lists_no_skill_that_appeared_in_a_project_nobody_was_asked_about
    skill(File.join(agent, "skills"), "mine")
    made = resources
    bring

    assert_equal [NOT_USED % @cwd], made.reread_templates
    found = manager(made)

    assert_equal ["mine"], listed(found)
    refute_match(/own-one|agents-one|claude-one/, found.skills.prompt)
    found.cycle(found.entries.find { |entry| entry.name == "mine" })
    assert_equal ["mine"], listed(found), "a switch read the project's skills"
    made.adopt(found.skills)
    assert_equal "/skill:own-one", made.expand("/skill:own-one") { |message| flunk message }
    assert_empty made.reread_templates
  end

  def test_the_same_is_said_and_held_without_prompt_templates
    made = resources("--no-prompt-templates")
    bring

    assert_equal [NOT_USED % @cwd], made.reread_templates
    assert_empty listed(manager(made))
  end

  def test_a_path_the_projects_settings_list_is_held_to_the_same
    FileUtils.mkdir_p(File.join(@cwd, ".tlruby"))
    File.write(File.join(@cwd, ".tlruby/settings.json"), JSON.generate("skills" => ["listed"]))
    made = resources
    skill(File.join(@cwd, ".tlruby/listed"), "listed-one")

    assert_equal [NOT_USED % @cwd], made.reread_templates
    assert_empty listed(manager(made))
  end

  def test_a_folder_trusted_before_gives_the_skills_that_appear_later
    made = resources(trusted: true)
    bring

    assert_empty made.reread_templates
    assert_equal OURS, listed(manager(made))
  end

  def test_no_approve_gives_none_of_them_in_a_trusted_folder
    made = resources("--no-approve", trusted: true)
    bring

    assert_empty made.reread_templates
    assert_empty listed(manager(made))
  end

  def test_opening_skills_neither_lists_nor_sends_the_skills_that_appeared
    skill(File.join(agent, "skills"), "mine")
    with_screen(says("done"), env: { "CLAUDE_CONFIG_DIR" => nil }, home: @home, project: @cwd, rows: 60,
                              cols: 200) do |screen, server|
      ready(screen)
      bring
      ask(screen, "/skills")
      screen.wait_for("this folder is not trusted")
      screen.wait_for("Space: on, name-only")
      refute_match(/own-one|agents-one|claude-one/, screen.text)
      screen.type("   ")
      screen.wait_for(/\boff\b.*mine/)
      refute_match(/own-one|agents-one|claude-one/, screen.text)
      screen.key(:esc)
      screen.wait_gone("characters in every prompt")
      ask(screen, "hello")
      answered(screen, "done")

      refute_match(/own-one|agents-one|claude-one/, server.requests.last.body)
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end
end
