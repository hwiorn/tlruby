# frozen_string_literal: true

require "test_helper"
require "support/another_writer"
require "support/homes"
require "tlruby/config"
require "tlruby/session/list"
require "tlruby/tui/picker"
require "tlruby/profile"
require "tlruby/folder_import"
require "tlruby/pi_folder"

class PiImportTest < Minitest::Test
  include Homes
  include AnotherWriter

  ALL = %i[settings skills instructions keys].freeze
  SECRET = "sk-very-secret-0123456789"

  def pi = File.join(@home, ".pi", "agent")

  def target = File.join(@home, ".tlruby", "agent")

  def importer(**options)
    TLRuby::FolderImport.new(source: pi, target: target, kind: :pi, cwd: @cwd, **options)
  end

  def reasons(report) = report.skipped.to_h { [_1.name, _1.reason] }

  def taken(report) = report.taken.map(&:name)

  def in_pi(path, content, **) = put(".pi/agent/#{path}", content, **)

  def in_tlruby(path, content, **) = put(".tlruby/agent/#{path}", content, **)

  def kept?(path) = File.exist?(File.join(target, path))

  def a_full_pi_folder
    in_pi("settings.json", { "defaultProvider" => "anthropic", "defaultModel" => "m1", "theme" => "dark",
                             "editorPaddingX" => 2 })
    in_pi("models.json", { "providers" => { "local" => { "baseUrl" => "http://127.0.0.1:1", "api" => "openai-completions" } } })
    in_pi("keybindings.json", { "app.exit" => "ctrl+q" })
    in_pi("skills/review/SKILL.md", "review")
    in_pi("skills/review/run.sh", "#!/bin/sh\n", mode: 0o755)
    in_pi("skills/note.md", "note")
    in_pi("prompts/fix.md", "fix it")
    in_pi("SYSTEM.md", "system")
    in_pi("APPEND_SYSTEM.md", "append")
    in_pi("AGENTS.md", "agents")
    in_pi("auth.json", { "anthropic" => { "type" => "api_key", "key" => SECRET } }, mode: 0o600)
  end

  # --- REQ-PI-1

  def test_the_chosen_settings_models_keys_and_skills_are_copied
    a_full_pi_folder

    report = importer.import(%i[settings skills instructions])

    assert kept?("settings.json"), "nothing was imported from Pi"
    assert_equal({ "defaultProvider" => "anthropic", "defaultModel" => "m1", "theme" => "dark" },
                 json(".tlruby/agent/settings.json"))
    %w[models.json keybindings.json skills/review/SKILL.md skills/note.md prompts/fix.md SYSTEM.md APPEND_SYSTEM.md
       AGENTS.md].each { |path| assert_equal File.binread(File.join(pi, path)), read(".tlruby/agent/#{path}"), path }
    assert File.executable?(File.join(target, "skills/review/run.sh"))
    assert_predicate report, :complete?
    assert_equal 0o700, File.stat(target).mode & 0o777
  end

  def test_what_was_imported_is_read_by_tlruby
    a_full_pi_folder
    importer.import(ALL)

    config = TLRuby::Config.load(home: @home, cwd: @cwd, env: {})

    assert_equal %w[anthropic m1], [config.default_provider, config.default_model]
    refute_match(/settings.json|auth.json|models.json/, config.notices.join("\n"))
  end

  def test_the_pi_folder_is_left_byte_for_byte
    a_full_pi_folder
    in_pi("sessions/--x--/2026-01-01T00-00-00-000Z_aa.jsonl", "#{header('aa', '/x')}\n{\"half")
    before = snapshot(".pi")

    importer.import(ALL, sessions: :all)
    importer.import(ALL, sessions: :all)

    assert_equal before, snapshot(".pi")
  end

  def test_without_a_pi_folder_there_is_nothing_to_offer
    assert_nil TLRuby::PiFolder.find(@home, {}, @cwd)
    refute TLRuby::PiFolder.ask?(source: nil, target: target, screen: true)
    assert_nil importer.offer
    refute_path_exists File.join(@home, ".tlruby")
  end

  def test_pi_settings_tlruby_does_not_know_are_named
    in_pi("settings.json", { "editorPaddingX" => 2, "packages" => ["x"], "httpProxy" => "http://u:#{SECRET}@h",
                             "sessionDir" => "~/.pi/agent/elsewhere", "defaultModel" => "m1" })

    report = importer.import(%i[settings])

    assert_equal({ "defaultModel" => "m1" }, json(".tlruby/agent/settings.json"))
    %w[editorPaddingX packages httpProxy].each do |key|
      assert_equal "tlruby does not know this setting", reasons(report)["settings.json #{key}"]
    end
    assert_includes reasons(report)["settings.json sessionDir"], "its own sessions folder"
    refute_includes report.lines.join, SECRET
  end

  # What Pi writes for itself, which nobody would miss in tlruby.
  PI_OWN = {
    "$schema" => "https://example.invalid/settings.json", "lastChangelogVersion" => "0.70.0",
    "radiusIntroShown" => true, "extensionChangelogVersions" => {}, "collapseChangelog" => true,
    "enableAnalytics" => false, "enableInstallTelemetry" => false, "trackingId" => "t", "deviceId" => "d",
    "selfUpdateCommand" => "npm i", "npmCommand" => ["npm"]
  }.freeze

  def test_settings_only_pi_has_a_use_for_are_not_told_as_skipped
    in_pi("settings.json", { **PI_OWN, "editorPaddingX" => 2, "defaultModel" => "m1" })

    report = importer.import(%i[settings])

    assert_equal({ "defaultModel" => "m1" }, json(".tlruby/agent/settings.json"))
    assert_equal ["settings.json editorPaddingX"], report.skipped.map(&:name)
    assert_equal ["Imported: 1 setting", "Skipped: settings.json editorPaddingX: tlruby does not know this setting"],
                 report.lines
    PI_OWN.each_key do |key|
      assert_includes report.lines(all: true), "Skipped: settings.json #{key}: only Pi has a use for it"
    end
  end

  def test_what_was_imported_is_counted_by_its_kind_and_what_was_skipped_is_named
    a_full_pi_folder
    in_pi("prompts/omnia/plan.md", "plan")
    in_pi("prompts/ship.md", "ship")
    in_pi("auth.json", { "anthropic" => { "type" => "api_key", "key" => SECRET },
                         "openai" => { "type" => "api_key", "key" => "sk-second-0123456789" } }, mode: 0o600)
    in_tlruby("skills/review/SKILL.md", "mine")
    in_tlruby("skills/note.md", "mine")
    in_pi("skills/new/SKILL.md", "new")

    report = importer.import(ALL)

    ["Imported: 3 settings", "Imported: 1 skill", "Imported: 3 prompt templates",
     "Imported: API key for anthropic", "Imported: API key for openai", "Imported: AGENTS.md",
     "Skipped: skills/note.md, skills/review: tlruby already has it"].each do |line|
      assert_includes report.lines, line
    end
    refute_includes report.lines.join("\n"), "prompts/"
    ["Imported: settings.json theme", "Imported: skills/new", "Imported: prompts/omnia", "Imported: prompts/ship.md",
     "Skipped: skills/review: tlruby already has it"].each do |line|
      assert_includes report.lines(all: true), line
    end
  end

  def test_a_setting_tlruby_could_not_start_with_is_not_taken
    in_pi("settings.json", { "defaultModel" => 3, "retry" => { "maxRetries" => 1.5 }, "defaultThinkingLevel" => "lots",
                             "defaultTools" => "read", "defaultProvider" => "openai" })

    report = importer.import(%i[settings])

    assert_equal({ "defaultProvider" => "openai" }, json(".tlruby/agent/settings.json"))
    %w[defaultModel retry defaultThinkingLevel defaultTools].each do |key|
      assert_equal "tlruby cannot use this value", reasons(report)["settings.json #{key}"]
    end
    assert_empty TLRuby::Config.load(home: @home, cwd: @cwd, env: {}).notices.grep(/settings/)
  end

  def test_what_tlruby_already_has_is_kept
    a_full_pi_folder
    in_tlruby("settings.json", { "defaultModel" => "mine" })
    in_tlruby("models.json", "{}")
    in_tlruby("skills/review/SKILL.md", "my review")
    in_tlruby("CLAUDE.md", "my rules")

    report = importer.import(ALL)

    assert_equal({ "defaultModel" => "mine", "defaultProvider" => "anthropic", "theme" => "dark" },
                 json(".tlruby/agent/settings.json"))
    assert_equal "{}", read(".tlruby/agent/models.json")
    assert_equal "my review", read(".tlruby/agent/skills/review/SKILL.md")
    refute kept?("skills/review/run.sh")
    refute kept?("AGENTS.md")
    assert_equal "note", read(".tlruby/agent/skills/note.md")
    assert_includes reasons(report)["settings.json defaultModel"], "tlruby already has"
    assert_includes reasons(report)["models.json"], "tlruby already has"
    assert_includes reasons(report)["skills/review"], "tlruby already has"
    assert_includes reasons(report)["AGENTS.md"], "tlruby already has CLAUDE.md"
  end

  def test_a_broken_file_of_tlrubys_own_is_left_alone
    a_full_pi_folder
    in_tlruby("settings.json", "{broken")

    report = importer.import(%i[settings])

    assert_equal "{broken", read(".tlruby/agent/settings.json")
    assert_includes reasons(report)["settings.json"], "left alone"
  end

  def test_typescript_extensions_are_not_imported
    in_pi("extensions/thing.ts", "export default () => {}")
    in_pi("themes/mine.json", "{}")
    in_pi("mcp.json", "{}")

    report = importer.import(ALL)

    assert_includes reasons(report)["extensions"], "TypeScript"
    assert_includes reasons(report)["themes"], "not imported"
    assert_includes reasons(report)["mcp.json"], "not imported"
    refute kept?("extensions")
  end

  def test_a_moved_pi_folder_is_found
    moved = File.join(@home, "moved")
    put("moved/settings.json", { "defaultModel" => "there" })
    put(".pi/agent/settings.json", { "defaultModel" => "here" })

    found = TLRuby::PiFolder.find(@home, { "PI_CODING_AGENT_DIR" => "~/moved" }, @cwd)
    TLRuby::FolderImport.new(source: found, target: target, kind: :pi, cwd: @cwd).import(%i[settings])

    assert_equal moved, found
    assert_equal "there", json(".tlruby/agent/settings.json")["defaultModel"]
    assert_equal pi, TLRuby::PiFolder.find(@home, { "PI_CODING_AGENT_DIR" => "" }, @cwd)
    assert_nil TLRuby::PiFolder.find("", {}, @cwd)
  end

  def test_only_the_chosen_parts_are_copied
    a_full_pi_folder

    importer.import(%i[skills])

    assert_equal %w[prompts skills], Dir.children(target).sort
  end

  def test_the_question_is_not_asked_again_after_an_answer
    a_full_pi_folder
    assert TLRuby::PiFolder.ask?(source: pi, target: target, screen: true)

    TLRuby::PiFolder.answered(target)

    refute TLRuby::PiFolder.ask?(source: pi, target: target, screen: true)
    assert_equal [TLRuby::PiFolder::ASKED], Dir.children(target)
    TLRuby::PiFolder.answered(target)
  end

  def test_a_later_change_in_pi_does_not_reach_tlruby
    a_full_pi_folder
    importer.import(ALL)

    in_pi("settings.json", { "defaultModel" => "m2" })
    in_pi("skills/review/SKILL.md", "changed")
    in_pi("auth.json", { "anthropic" => { "type" => "api_key", "key" => "sk-new" } })

    config = TLRuby::Config.load(home: @home, cwd: @cwd, env: {})
    assert_equal "m1", config.default_model
    assert_equal "review", read(".tlruby/agent/skills/review/SKILL.md")
    assert_equal SECRET, json(".tlruby/agent/auth.json").dig("anthropic", "key")
    # Globs are joined here and below, so that the file holds no opener of a
    # block comment: the bad-case check strips those before it looks for names.
    assert_empty Dir.glob(File.join("**", "*"), base: target).select { File.symlink?(File.join(target, _1)) }
  end

  def test_importing_twice_changes_nothing
    a_full_pi_folder
    importer.import(ALL)
    before = snapshot(".tlruby")

    report = importer.import(ALL)

    assert_equal before, snapshot(".tlruby")
    assert_empty report.taken
  end

  def child(script, limit: nil)
    head = +child_head
    head << "Process.setrlimit(:FSIZE, #{limit})\n" if limit
    output = IO.popen([{ "HOME" => @home }, RbConfig.ruby, "-e", head + script], err: %i[child out], &:read)
    [Process.last_status, output]
  end

  def import_call
    "TLRuby::FolderImport.new(source: #{pi.dump}, target: #{target.dump}, kind: :pi, cwd: #{@cwd.dump})"
  end

  def large_pi_folder
    in_pi("skills/a/SKILL.md", "a")
    in_pi("skills/b/SKILL.md", "b")
    in_pi("skills/b/big.bin", "x" * 100_000)
  end

  def test_an_end_in_the_middle_leaves_no_half_file
    large_pi_folder

    status, = child("#{import_call}.import(%i[skills])", limit: 4096)

    assert_predicate status, :signaled?, "the child was not ended while it wrote"
    refute kept?("skills/b"), "a half skill was left"

    importer.import(%i[skills])

    assert_equal 100_000, File.size(File.join(target, "skills/b/big.bin"))
    assert_equal ["skills"], Dir.children(target)
  end

  def test_a_full_disk_stops_the_import_and_leaves_no_half_file
    large_pi_folder
    script = <<~RUBY
      Signal.trap("XFSZ", "IGNORE")
      report = #{import_call}.import(%i[skills])
      puts report.complete?, report.lines
    RUBY

    status, output = child(script, limit: 4096)

    assert_predicate status, :success?, output
    assert_equal "false", output.lines.first.chomp
    assert_includes output, "Skipped: skills/b: the disk is full"
    refute kept?("skills/b")
    assert_equal ["skills"], Dir.children(target)
  end

  def test_a_broken_settings_file_is_skipped_and_the_rest_comes
    a_full_pi_folder
    in_pi("settings.json", "{broken")

    report = importer.import(ALL)

    assert_includes reasons(report)["settings.json"], "not a JSON object"
    refute kept?("settings.json")
    assert kept?("models.json")
    assert kept?("skills/note.md")
  end

  def test_a_file_without_read_permission_is_skipped
    a_full_pi_folder
    File.chmod(0, File.join(pi, "skills/review/run.sh"))
    File.chmod(0, File.join(pi, "settings.json"))
    File.chmod(0, File.join(pi, "prompts"))

    report = importer.import(ALL)

    assert_includes reasons(report)["skills/review"], "Permission denied"
    assert_includes reasons(report)["settings.json"], "Permission denied"
    assert_includes reasons(report)["prompts"], "Permission denied"
    refute kept?("skills/review")
    assert kept?("skills/note.md")
    assert_equal %w[skills/note.md], Dir.glob(File.join("skills", "**", "*"), base: target).sort
  end

  def test_links_that_lead_out_of_the_pi_folder_are_skipped
    put("outside/secret.md", "outside")
    in_pi("skills/kept/SKILL.md", "kept")
    File.symlink(File.join(@home, "outside"), File.join(pi, "skills/away"))
    File.symlink(File.join(@home, "outside/secret.md"), File.join(pi, "skills/kept/more.md"))
    File.symlink(File.join(pi, "skills/kept"), File.join(pi, "skills/alias"))
    File.symlink(File.join(@home, "outside/secret.md"), File.join(pi, "SYSTEM.md"))
    File.symlink(File.join(@home, "gone"), File.join(pi, "skills/dead"))

    report = importer.import(ALL)

    assert_includes reasons(report)["skills/away"], "leads out of"
    assert_includes reasons(report)["skills/kept/more.md"], "leads out of"
    assert_includes reasons(report)["SYSTEM.md"], "leads out of"
    assert_includes reasons(report)["skills/dead"], "leads nowhere"
    assert_equal "kept", read(".tlruby/agent/skills/alias/SKILL.md")
    refute File.symlink?(File.join(target, "skills/alias"))
    refute kept?("skills/away")
    refute kept?("skills/kept/more.md")
    refute kept?("SYSTEM.md")
  end

  def test_a_link_cannot_bring_the_keys_in_as_a_skill
    auth({ "anthropic" => api_key(SECRET) })
    in_pi("skills/a/SKILL.md", "a")
    File.symlink(File.join(pi, "auth.json"), File.join(pi, "skills/keys.md"))
    File.symlink(pi, File.join(pi, "skills/a/everything"))

    report = importer.import(%i[skills])

    %w[skills/keys.md skills/a/everything].each { assert_includes reasons(report)[_1], "settings, keys or sessions" }
    assert_equal %w[skills/a skills/a/SKILL.md], Dir.glob(File.join("skills", "**", "*"), base: target).sort
  end

  def test_a_models_file_of_tlrubys_own_that_names_nothing_does_not_stop_the_keys
    auth({ "anthropic" => api_key(SECRET) })
    in_tlruby("models.json", "null")

    importer.import(%i[keys])

    assert_equal SECRET, keys_of_tlruby.dig("anthropic", "key")
  end

  def test_a_link_that_goes_round_is_skipped
    in_pi("skills/a/SKILL.md", "a")
    File.symlink(File.join(pi, "skills/a"), File.join(pi, "skills/a/again"))
    File.symlink("self", File.join(pi, "skills/self"))

    report = importer.import(%i[skills])

    assert_equal "a", read(".tlruby/agent/skills/a/SKILL.md")
    assert_includes reasons(report)["skills/a/again"], "goes round"
    assert_includes reasons(report).keys, "skills/self"
  end

  def test_a_target_that_leads_into_pi_is_left_alone
    a_full_pi_folder
    FileUtils.mkdir_p(target)
    File.symlink(File.join(pi, "settings.json"), File.join(target, "settings.json"))
    File.symlink(File.join(pi, "skills"), File.join(target, "skills"))
    File.symlink(File.join(pi, "auth.json"), File.join(target, "auth.json"))
    in_pi("prompts/only.md", "x")
    before = snapshot(".pi")

    report = importer.import(ALL)

    assert_equal before, snapshot(".pi")
    %w[settings.json auth.json].each { assert_includes reasons(report)[_1], "into the source" }
    assert_includes reasons(report)["skills/note.md"], "into the source"
  end

  def test_the_source_itself_is_never_the_target
    a_full_pi_folder
    [pi, File.join(pi, "inner"), File.join(@home, ".pi")].each do |path|
      found = TLRuby::FolderImport.new(source: pi, target: path, kind: :pi, cwd: @cwd)

      assert_raises(TLRuby::FolderImport::Refused) { found.import(ALL) }
    end
  end

  def test_files_with_control_characters_in_their_names_are_skipped
    in_pi("skills/bad\e[31m/SKILL.md", "x")
    in_pi("prompts/bad\nname.md", "x")
    in_pi("skills/ok/in\tside.md", "x")
    in_pi("skills/ok/SKILL.md", "x")

    report = importer.import(ALL)

    assert_equal %w[skills/ok skills/ok/SKILL.md],
                 Dir.glob(File.join("{skills,prompts}", "**", "*"), base: target).sort
    assert_equal 3, report.skipped.count { _1.reason.include?("control characters") }
    report.lines.each { refute_match(/[\p{Cc}\p{Cf}]/, _1) }
  end

  def test_the_report_says_what_was_taken_and_why_the_rest_was_not
    a_full_pi_folder

    report = importer.import(ALL)

    assert_includes taken(report), "settings.json defaultModel"
    assert_includes taken(report), "skills/review"
    assert_includes report.lines, "Imported: AGENTS.md"
    assert_includes report.lines, "Skipped: settings.json editorPaddingX: tlruby does not know this setting"
  end

  def test_a_mode_without_a_screen_is_not_asked
    a_full_pi_folder

    refute TLRuby::PiFolder.ask?(source: pi, target: target, screen: false)
    refute_path_exists File.join(@home, ".tlruby")
  end

  # --- REQ-PI-2

  def header(id, cwd)
    JSON.generate("type" => "session", "version" => 3, "id" => id, "timestamp" => "2026-12-01T10:00:00.000Z",
                  "cwd" => cwd)
  end

  def line(text)
    JSON.generate("type" => "message", "id" => "0000000#{text.bytesize % 10}", "parentId" => nil,
                  "timestamp" => "2026-12-01T10:00:01.000Z",
                  "message" => { "role" => "user", "content" => text, "timestamp" => 1 })
  end

  def session(id, cwd: @cwd, rest: "#{line('hello')}\n")
    name = TLRuby::Profile.session_folder_name(cwd)
    in_pi("sessions/#{name}/2026-12-01T10-00-00-000Z_#{id}.jsonl", "#{header(id, cwd)}\n#{rest}")
  end

  def listed(cwd = @cwd) = TLRuby::Session::List.new(TLRuby::Session::Store.folder(@home, cwd)).all

  def test_sessions_are_not_imported_unless_chosen
    session("aa")
    a_full_pi_folder

    importer.import(ALL)

    refute kept?("sessions")
  end

  def test_only_this_folders_sessions_can_be_taken
    session("aa")
    session("bb", cwd: "/elsewhere")

    importer.import([], sessions: :here)

    assert_equal ["aa"], listed.map(&:id)
    assert_empty listed("/elsewhere")
  end

  def test_all_sessions_can_be_taken_and_listed
    from = session("aa")
    session("bb", cwd: "/elsewhere")

    report = importer.import([], sessions: :all)

    assert_equal ["aa"], listed.map(&:id)
    assert_equal ["bb"], listed("/elsewhere").map(&:id)
    copy = File.join(TLRuby::Session::Store.folder(@home, @cwd), File.basename(from))
    assert_equal File.binread(from), File.binread(copy)
    assert_equal 0o600, File.stat(copy).mode & 0o777
    refute_nil TLRuby::Session::Store.local(TLRuby::Session::Store.folder(@home, @cwd), "aa", cwd: @cwd)
    assert_includes report.lines.join("\n"), "2 sessions"
  end

  def test_without_sessions_there_is_nothing_to_take
    in_pi("settings.json", {})

    offer = importer.offer

    assert_equal [0, 0], [offer.all.count, offer.all.bytes]
    refute_includes offer.lines.join("\n"), "sessions"
    assert_empty importer.import([], sessions: :all).taken
    refute kept?("sessions")
  end

  def test_the_same_session_is_not_imported_twice
    from = session("aa")
    importer.import([], sessions: :all)
    report = importer.import([], sessions: :all)

    assert_equal 1, listed.size
    assert_includes report.lines.join("\n"), "1 session: tlruby already has it"

    File.rename(from, from.sub("10-00-00", "11-00-00"))
    importer.import([], sessions: :all)

    assert_equal 1, listed.size, "the same id came twice under another name"
  end

  def test_a_session_continued_in_tlruby_is_not_replaced
    from = session("aa")
    importer.import([], sessions: :all)
    copy = File.join(TLRuby::Session::Store.folder(@home, @cwd), File.basename(from))
    File.write(copy, "#{line('more')}\n", mode: "a")
    continued = File.binread(copy)
    File.write(from, "#{line('in pi')}\n", mode: "a")

    importer.import([], sessions: :all)

    assert_equal continued, File.binread(copy)
  end

  def test_a_session_pi_is_writing_comes_without_its_half_line
    from = session("aa", rest: "#{line('hello')}\n{\"type\":\"mess")

    importer.import([], sessions: :all)

    copy = File.join(TLRuby::Session::Store.folder(@home, @cwd), File.basename(from))
    assert_equal "#{header('aa', @cwd)}\n#{line('hello')}\n", File.binread(copy)
    assert_equal ["aa"], listed.map(&:id)
  end

  def test_broken_session_files_are_skipped
    session("aa")
    folder = "sessions/#{TLRuby::Profile.session_folder_name(@cwd)}"
    in_pi("#{folder}/1_empty.jsonl", "")
    in_pi("#{folder}/2_junk.jsonl", "junk #{SECRET}\n")
    in_pi("#{folder}/3_other.jsonl", "{\"type\":\"message\"}\n")
    in_pi("#{folder}/4_half.jsonl", header("hh", @cwd))
    in_pi("#{folder}/notes.txt", "not a session")

    report = importer.import([], sessions: :all)

    assert_equal ["aa"], listed.map(&:id)
    assert_equal 4, report.skipped.count { _1.reason == "not a session file" }
    refute_includes report.lines.join, SECRET
  end

  def test_a_session_name_with_control_characters_is_shown_without_them
    info = JSON.generate("type" => "session_info", "id" => "99999999", "parentId" => nil,
                         "timestamp" => "2026-12-01T10:00:02.000Z", "name" => "bad\e[31m\nname")
    session("aa", rest: "#{line('hello')}\n#{info}\n")

    report = importer.import([], sessions: :all)

    report.lines.each { refute_match(/[\p{Cc}\p{Cf}]/, _1) }
    refute_match(/[[:cntrl:]]/, TLRuby::TUI::Picker.line(listed.first.title))
  end

  def test_the_offer_shows_how_many_sessions_and_how_big
    one = session("aa")
    two = session("bb", cwd: "/elsewhere")
    File.symlink(put("outside.jsonl", header("cc", @cwd)), "#{File.dirname(one)}/9_cc.jsonl")

    offer = importer.offer

    assert_equal [1, File.size(one)], [offer.here.count, offer.here.bytes]
    assert_equal [2, File.size(one) + File.size(two)], [offer.all.count, offer.all.bytes]
    assert_match(/sessions +1 here \(\d+ B\), 2 in all \(\d+ B\); not chosen/, offer.lines.join("\n"))
    refute_path_exists File.join(@home, ".tlruby")
  end

  def test_a_thousand_sessions_are_counted_within_the_budget
    1000.times { |n| session(format("s%04d", n), cwd: "/p/#{n % 20}") }
    script = <<~RUBY
      found = #{import_call}
      clock = Process::CLOCK_PROCESS_CPUTIME_ID
      3.times do
        times = Array.new(20) do
          from = Process.clock_gettime(clock)
          offer = found.offer
          raise "wrong count" unless offer.all.count == 1000
          Process.clock_gettime(clock) - from
        end
        puts times.sort[(times.size * 0.95).ceil - 1] * 1000
      end
    RUBY

    status, output = child(script)

    assert_predicate status, :success?, output
    rounds = output.lines.map(&:to_f)
    puts "\ncounting 1,000 sessions, p95 of CPU ms in three rounds: #{rounds.map { _1.round(1) }.join(', ')}"
    assert_operator rounds.min, :<=, 500
  end

  def test_names_that_begin_with_a_dot_are_not_skills_or_prompts
    in_pi("skills/a/SKILL.md", "a")
    in_pi("skills/.omnia-manifest", "{}")
    in_pi("prompts/.DS_Store", "x")

    assert_equal ["skills/a"], importer.offer.parts.find { _1.key == :skills }.names

    report = importer.import(%i[skills])

    assert_equal ["skills/a"], taken(report)
    assert_empty report.skipped
    assert_equal ["a"], Dir.children(File.join(target, "skills"))
  end

  def test_sessions_pi_keeps_elsewhere_are_named_and_not_taken
    session("s1")
    elsewhere = File.join(@home, "kept")
    put("kept/#{TLRuby::Profile.session_folder_name(@cwd)}/2026-12-01T10-00-00-000Z_s2.jsonl", "{}\n")
    line = "  sessions      Pi keeps them in ~/kept; they are not imported from there"

    in_pi("settings.json", { "sessionDir" => "~/kept" })
    offer = importer(home: @home).offer

    assert_includes offer.lines, line
    assert_equal 1, offer.all.count
    assert_includes importer(home: @home).import([], sessions: :all).lines.join("\n"), "1 session"
    refute_path_exists File.join(target, "sessions", TLRuby::Profile.session_folder_name(@cwd),
                                 "2026-12-01T10-00-00-000Z_s2.jsonl")

    in_pi("settings.json", {})
    moved = importer(home: @home, env: { "PI_CODING_AGENT_SESSION_DIR" => elsewhere }).offer

    assert_includes moved.lines, line
    refute_includes importer(home: @home).offer.lines.join("\n"), "Pi keeps them"
    refute_includes importer(home: @home, env: { "PI_CODING_AGENT_SESSION_DIR" => "#{pi}/sessions" }).offer.lines.join,
                    "Pi keeps them"
  end

  # --- REQ-PI-3

  def auth(entries, mode: 0o600) = in_pi("auth.json", entries, mode: mode)

  def api_key(key) = { "type" => "api_key", "key" => key }

  def keys_of_tlruby = json(".tlruby/agent/auth.json")

  def test_api_keys_are_copied_readable_by_the_owner_only
    auth({ "anthropic" => api_key(SECRET), "openai" => api_key("sk-two").merge("env" => { "A" => "b" }) }, mode: 0o644)
    old = File.umask(0)

    importer.import(%i[keys])

    assert_equal({ "anthropic" => api_key(SECRET), "openai" => api_key("sk-two") }, keys_of_tlruby)
    assert_equal 0o600, File.stat(File.join(target, "auth.json")).mode & 0o777
  ensure
    File.umask(old) if old
  end

  def test_a_subscription_login_is_never_copied
    auth({ "anthropic" => { "type" => "oauth", "access" => SECRET, "refresh" => "r-#{SECRET}", "expires" => 1 },
           "other" => api_key("sk-ant-oat01-#{SECRET}") })

    offer = importer.offer
    report = importer.import(%i[keys])

    refute kept?("auth.json")
    assert_empty offer.parts.find { _1.key == :keys }&.names.to_a
    assert_includes reasons(report)["the login for anthropic"], "subscription"
    assert_includes reasons(report)["the key for other"], "subscription"
    refute_includes report.lines.join + offer.lines.join, SECRET
  end

  def test_a_key_tlruby_already_has_is_not_changed
    auth({ "anthropic" => api_key("sk-pi"), "openai" => api_key("sk-pi2"), "local" => api_key("sk-pi3") })
    in_tlruby("auth.json", { "anthropic" => api_key("sk-mine"), "extra" => { "type" => "oauth" } }, mode: 0o644)
    in_tlruby("models.json", { "providers" => { "local" => { "apiKey" => "sk-model" } } }, mode: 0o600)

    report = importer.import(%i[keys])

    assert_equal({ "anthropic" => api_key("sk-mine"), "extra" => { "type" => "oauth" }, "openai" => api_key("sk-pi2") },
                 keys_of_tlruby)
    assert_equal 0o600, File.stat(File.join(target, "auth.json")).mode & 0o777
    %w[anthropic local].each { assert_includes reasons(report)["the key for #{_1}"], "tlruby already has" }
  end

  def test_a_key_got_by_a_command_is_copied_and_not_run
    ran = File.join(@home, "ran")
    auth({ "anthropic" => api_key("!touch #{ran}"), "openai" => api_key("$MY_KEY"),
           "local" => api_key("!cat ~/.pi/agent/key"), "there" => api_key("!cat #{pi}/key") })

    report = importer.import(%i[keys])

    assert_equal %w[anthropic openai], keys_of_tlruby.keys
    assert_equal "!touch #{ran}", keys_of_tlruby.dig("anthropic", "key")
    refute_path_exists ran
    %w[local there].each { assert_includes reasons(report)["the key for #{_1}"], "reads the source folder" }
  end

  def test_keys_written_in_models_json_go_to_auth_json_only_when_chosen
    provider = { "baseUrl" => "http://h", "apiKey" => SECRET, "headers" => { "Authorization" => SECRET, "X" => "$Y" },
                 "models" => [{ "id" => "m", "headers" => { "K" => SECRET } }] }
    in_pi("models.json", { "providers" => { "local" => provider, "cmd" => { "apiKey" => "!print-key" } } }, mode: 0o600)

    report = importer.import(%i[settings])

    refute_includes read(".tlruby/agent/models.json"), SECRET
    kept = json(".tlruby/agent/models.json")["providers"]
    assert_equal({ "X" => "$Y" }, kept.dig("local", "headers"))
    assert_equal "!print-key", kept.dig("cmd", "apiKey")
    refute kept?("auth.json")
    assert_includes reasons(report)["the key for local"], "not chosen"

    FileUtils.rm_rf(target)
    importer.import(%i[settings keys])

    assert_equal api_key(SECRET), keys_of_tlruby["local"]
    refute_includes read(".tlruby/agent/models.json"), SECRET
  end

  def test_without_choosing_keys_no_key_is_copied
    a_full_pi_folder

    importer.import(%i[settings skills instructions], sessions: :all)

    refute kept?("auth.json")
    Dir.glob(File.join("**", "*"), base: target).each do |name|
      full = File.join(target, name)
      refute_includes File.binread(full), SECRET, name if File.file?(full)
    end
    refute importer.offer.parts.find { _1.key == :keys }.chosen
  end

  def test_a_broken_auth_file_is_named_without_its_content
    in_pi("auth.json", "{\"anthropic\": {\"type\": \"api_key\", \"key\": \"#{SECRET}\"", mode: 0o600)

    offer = importer.offer
    report = importer.import(%i[keys])

    assert_includes reasons(report)["auth.json"], "not a JSON object"
    refute_includes report.lines.join + offer.lines.join + report.inspect + offer.inspect, SECRET
    refute kept?("auth.json")
  end

  def test_no_key_shows_in_any_text
    a_full_pi_folder
    in_pi("models.json", { "providers" => { "local" => { "apiKey" => SECRET } } })
    found = importer

    offer = found.offer
    report = found.import(ALL, sessions: :all)
    again = found.import(ALL)

    [offer.lines, report.lines, again.lines, [offer.inspect, report.inspect, found.inspect]].each do |text|
      refute_includes text.join, SECRET
    end
    assert_equal %w[auth.json], Dir.glob(File.join("**", "*"), base: target).select { |name|
      File.file?(File.join(target, name)) && File.binread(File.join(target, name)).include?(SECRET)
    }
  end

  def test_another_users_auth_file_is_not_read
    auth({ "anthropic" => api_key(SECRET) })

    found = importer(uid: Process.uid + 1)
    report = found.import(%i[keys])

    assert_includes reasons(report)["auth.json"], "another user"
    refute kept?("auth.json")
  end

  def test_only_the_provider_of_an_imported_key_is_shown
    auth({ "anthropic" => api_key(SECRET), "bad\e]0;x\aprovider" => api_key("sk-two") })

    offer = importer.offer
    report = importer.import(%i[keys])

    assert_includes report.lines, "Imported: API key for anthropic"
    assert_includes offer.lines.join("\n"), "API keys for anthropic"
    report.lines.each { refute_match(/[\p{Cc}\p{Cf}]|sk-/, _1) }
  end

  def test_an_import_waits_for_the_other_writer_and_keeps_what_it_wrote
    in_pi("settings.json", { "theme" => "dark" })
    auth({ "anthropic" => api_key(SECRET) })
    { "settings.json" => [:settings, { "defaultModel" => "theirs" }, %w[defaultModel theme]],
      "auth.json" => [:keys, { "openai" => api_key("sk-other") }, %w[anthropic openai]] }
      .each do |name, (part, written, wanted)|
        while_another_writes(File.join(target, name), written) { importer.import([part]) }

        assert_equal wanted, json(".tlruby/agent/#{name}").keys.sort, name
      end
  end

  def test_an_import_leaves_a_file_alone_whose_lock_is_kept
    in_pi("settings.json", { "theme" => "dark" })

    report = while_the_lock_is_kept(File.join(target, "settings.json")) { importer.import(%i[settings]) }

    assert_equal "another process holds its lock", reasons(report)["settings.json"]
    refute kept?("settings.json")
  end
end
