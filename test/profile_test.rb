# frozen_string_literal: true

require "test_helper"
require "stringio"
require "support/homes"
require "support/fake_host"
require "tlruby"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/status_line"
require "tlruby/config"
require "tlruby/session/list"
require "tlruby/cli/args"
require "tlruby/cli/choice"
require "tlruby/cli/first_run"
require "tlruby/profile"
require "tlruby/folder_import"

class ProfileTest < Minitest::Test
  include Homes

  def select(option = nil, env = {}) = TLRuby::Profile.select(home: @home, env: env, option: option, cwd: @cwd)

  def folder(name) = File.join(@home, ".tlruby", "profiles", name)

  def default_folder = File.join(@home, ".tlruby", "agent")

  def refused(option, env = {})
    error = assert_raises(TLRuby::Profile::Refused) { select(option, env) }
    refute_match(/[\p{Cc}\p{Cf}]/, error.message)
    error.message
  end

  def test_the_option_picks_the_profile
    profile = select("work")

    assert_equal folder("work"), profile.folder, "the profile was not used"
    assert_equal "work", profile.label
    refute_predicate profile, :default?
  end

  def test_the_environment_variable_picks_the_profile
    assert_equal folder("work"), select(nil, { "TLRUBY_PROFILE" => "work" }).folder, "the profile was not used"
  end

  def test_the_option_wins_over_the_environment_variable
    assert_equal folder("play"), select("play", { "TLRUBY_PROFILE" => "work" }).folder
    assert_equal default_folder, select("default", { "TLRUBY_PROFILE" => "work" }).folder
  end

  def test_nothing_given_is_the_folder_used_until_now
    [{}, { "TLRUBY_PROFILE" => "" }].each do |env|
      profile = select(nil, env)

      assert_equal default_folder, profile.folder
      assert_nil profile.label
      assert_nil profile.reopen_arguments
    end
  end

  def test_default_is_the_name_of_the_default_profile
    assert_equal default_folder, select("default").folder
    assert_includes refused("Default"), "write default"
  end

  def test_a_korean_name_is_a_name_however_it_is_typed
    composed = "업무"
    typed = composed.unicode_normalize(:nfd)

    assert_equal folder(composed), select(composed).folder
    assert_equal folder(composed), select(typed).folder
    assert_equal folder(composed), select(composed.b).folder
  end

  def test_the_agent_folder_variable_moves_the_default_profile_only
    env = { "TLRUBY_CODING_AGENT_DIR" => "~/moved" }

    assert_equal File.join(@home, "moved"), select(nil, env).folder
    assert_equal File.join(@cwd, "beside"), select("default", { "TLRUBY_CODING_AGENT_DIR" => "beside" }).folder
    named = select("work", env)

    assert_equal folder("work"), named.folder
    assert_equal ["TLRUBY_CODING_AGENT_DIR is not used: profile work has its own folder."], named.notices
    assert_empty select(nil, env).notices
  end

  def test_without_a_home_only_a_moved_default_profile_has_a_folder
    assert_nil TLRuby::Profile.select(home: "", env: {}).folder
    assert_nil TLRuby::Profile.select(home: "", env: {}).session_folder("/a")
    moved = TLRuby::Profile.select(home: "", env: { "TLRUBY_CODING_AGENT_DIR" => "/x/y" })

    assert_equal "/x/y", moved.folder
    assert_raises(TLRuby::Profile::Refused) { TLRuby::Profile.select(home: "", env: {}, option: "work") }
  end

  def test_each_profile_keeps_its_own_sessions_folder
    session("default", "aaaa1111")
    session("work", "bbbb2222")

    { nil => "aaaa1111", "work" => "bbbb2222" }.each do |name, id|
      found = TLRuby::Session::Store.recent(select(name).session_folder(@cwd), cwd: @cwd)

      assert_includes found.to_s, id
    end
    assert_equal ["bbbb2222"], TLRuby::Session::List.new(select("work").session_folder(@cwd)).all.map(&:id)
  end

  def test_the_session_of_another_profile_is_not_found_in_this_one
    session("default", "aaaa1111")
    FileUtils.mkdir_p(folder("work"))

    assert_nil TLRuby::Session::Store.local(select("work").session_folder(@cwd), "aaaa1111", cwd: @cwd)
    refute_nil TLRuby::Session::Store.local(select.session_folder(@cwd), "aaaa1111", cwd: @cwd)
  end

  def test_the_session_folder_is_named_as_the_project_names_it
    assert_equal TLRuby::Session::Store.folder(@home, @cwd), select.session_folder(@cwd)
  end

  def test_a_profile_folder_that_cannot_be_written_is_refused
    FileUtils.mkdir_p(folder("work"))
    File.chmod(0o500, folder("work"))

    assert_includes refused("work"), "cannot be written"
  end

  def test_a_profiles_folder_that_cannot_be_written_refuses_creating
    FileUtils.mkdir_p(File.dirname(folder("work")))
    File.chmod(0o500, File.dirname(folder("work")))

    error = assert_raises(TLRuby::Profile::Refused) { select("work").create }
    assert_includes error.message, "was not created: Permission denied"
  end

  def test_names_that_climb_or_nest_are_refused
    ["..", ".", "../work", "a/b", "a\\b", "a..b", ".hidden", "-x", "", " ", "w" * 101].each do |name|
      assert_includes refused(name), "is not a profile name"
    end
    refused(nil, { "TLRUBY_PROFILE" => "../agent" })
    refute_path_exists File.join(@home, ".tlruby")
  end

  def test_names_with_control_characters_are_refused
    ["a\nb", "a\e[31m", "a\u0000b", "a\u202Eb", "a\xffb".b].each do |name|
      assert_includes refused(name), "is not a profile name"
    end
  end

  def test_a_profile_folder_that_is_a_link_or_a_file_is_refused
    FileUtils.mkdir_p(File.dirname(folder("work")))
    FileUtils.mkdir_p(default_folder)
    File.symlink(default_folder, folder("work"))
    File.symlink(File.join(@home, "gone"), folder("dangling"))
    File.write(folder("plain"), "")

    assert_equal "~/.tlruby/profiles/work: profile work is a link; a profile folder has to be a folder of its own.",
                 refused("work")
    assert_includes refused("dangling"), "is a link"
    assert_includes refused("plain"), "is not a folder"
    assert_equal ["default"], TLRuby::Profile.names(@home)
  end

  def test_project_settings_do_not_change_the_profile
    FileUtils.mkdir_p(File.join(@cwd, ".tlruby"))
    File.write(File.join(@cwd, ".tlruby", "settings.json"), JSON.generate("profile" => "other"))

    assert_equal default_folder, select.folder
  end

  def test_a_named_profile_is_part_of_the_reopen_arguments
    assert_equal "--profile work", select("work").reopen_arguments
    assert_equal "--profile 업무", select("업무").reopen_arguments
  end

  def test_a_path_is_shown_for_a_message_as_its_profile_shows_it
    assert_equal "~/.tlruby/agent/auth.json",
                 TLRuby::Profile.shown(File.join(@home, ".tlruby", "agent", "auth.json"), @home)
    assert_equal "/srv/moved?/auth.json", TLRuby::Profile.shown("/srv/moved\e/auth.json", @home)
    assert_equal "#{@home}x/auth.json", TLRuby::Profile.shown("#{@home}x/auth.json", @home)
    assert_equal "/auth.json", TLRuby::Profile.shown("/auth.json", "")
  end

  def test_files_are_shown_below_home_with_a_tilde
    assert_equal "~/.tlruby/agent/auth.json", select.shown("auth.json")
    assert_equal "~/.tlruby/profiles/work/models.json", select("work").shown("models.json")
  end

  def test_an_empty_profile_is_made_on_request
    profile = select("work")
    refute_predicate profile, :exist?

    profile.create

    assert_predicate profile, :exist?
    assert_empty Dir.children(folder("work"))
    assert_equal 0o700, File.stat(folder("work")).mode & 0o777
    assert_equal %w[default work], TLRuby::Profile.names(@home)
  end

  def copy_from(source, kind, parts, profile = select("work"))
    profile.create do |staging|
      found = TLRuby::FolderImport.new(source: source, target: staging, kind: kind, cwd: @cwd)
      report = found.import(parts)
      raise TLRuby::Profile::Refused, report.lines.join("\n") unless report.complete?
    end
  end

  def test_a_new_profile_takes_from_the_default_profile
    put(".tlruby/agent/settings.json", { "defaultModel" => "m1", "sessionDir" => "~/elsewhere" })
    put(".tlruby/agent/skills/a/SKILL.md", "skill a")
    before = snapshot(".tlruby/agent")

    copy_from(default_folder, :profile, %i[settings skills])

    assert_equal({ "defaultModel" => "m1" }, json(".tlruby/profiles/work/settings.json"))
    assert_equal "skill a", read(".tlruby/profiles/work/skills/a/SKILL.md")
    assert_equal before, snapshot(".tlruby/agent")
  end

  def test_a_written_out_key_in_the_settings_stays_behind_and_is_named
    put(".tlruby/agent/settings.json", { "mine" => { "apiKey" => "sk-in-settings", "on" => true } })

    found = TLRuby::FolderImport.new(source: default_folder, target: folder("work"), kind: :profile, cwd: @cwd)
    report = found.import(%i[settings])

    assert_equal({ "mine" => { "on" => true } }, json(".tlruby/profiles/work/settings.json"))
    assert_includes report.lines, "Skipped: settings.json mine: keys written out in it are not copied"
    refute_includes report.lines.join, "sk-in-settings"
  end

  def test_a_new_profile_takes_from_pi
    put(".pi/agent/settings.json", { "defaultModel" => "m1" })

    copy_from(File.join(@home, ".pi", "agent"), :pi, %i[settings])

    assert_equal({ "defaultModel" => "m1" }, json(".tlruby/profiles/work/settings.json"))
    refute_path_exists default_folder
  end

  def test_asking_about_a_profile_makes_nothing
    profile = select("work")

    refute_predicate profile, :exist?
    assert_includes profile.missing, 'There is no profile "work".'
    refute_path_exists File.join(@home, ".tlruby")
  end

  def test_similar_names_are_suggested
    %w[work wiki 업무용].each { |name| select(name).create }

    assert_equal ["work"], select("wrok").similar
    assert_equal ["work"], select("Work").similar
    assert_equal ["업무용"], select("업무").similar
    assert_empty select("zzz").similar
    assert_includes select("wrok").missing, "Did you mean work?"
  end

  def test_a_later_change_of_the_source_does_not_reach_the_copy
    put(".tlruby/agent/settings.json", { "defaultModel" => "m1" })
    copy_from(default_folder, :profile, %i[settings])

    put(".tlruby/agent/settings.json", { "defaultModel" => "m2" })

    assert_equal({ "defaultModel" => "m1" }, json(".tlruby/profiles/work/settings.json"))
    refute File.symlink?(File.join(folder("work"), "settings.json"))
  end

  def child(script, limit: nil)
    head = +child_head
    head << "Process.setrlimit(:FSIZE, #{limit})\n" if limit
    IO.popen([{ "HOME" => @home }, RbConfig.ruby, "-e", head + script], err: %i[child out], &:read)
    Process.last_status
  end

  def create_in_a_child(limit:, ignore:)
    put(".tlruby/agent/skills/a/SKILL.md", "x" * 100_000)
    script = <<~RUBY
      #{'Signal.trap("XFSZ", "IGNORE")' if ignore}
      profile = TLRuby::Profile.select(home: #{@home.dump}, env: {}, option: "work")
      begin
        profile.create do |staging|
          report = TLRuby::FolderImport.new(source: #{default_folder.dump}, target: staging, kind: :profile,
                                            cwd: #{@cwd.dump}).import(%i[skills])
          raise TLRuby::Profile::Refused, "not all of it was copied" unless report.complete?
        end
      rescue TLRuby::Profile::Refused
        exit 3
      end
    RUBY
    child(script, limit: limit)
  end

  def test_an_end_while_a_profile_is_made_leaves_no_profile
    status = create_in_a_child(limit: 4096, ignore: false)

    assert_predicate status, :signaled?, "the child was not ended while it wrote"
    refute_path_exists folder("work")
    assert_equal ["default"], TLRuby::Profile.names(@home)

    select("work").create

    assert_equal ["work"], Dir.children(File.dirname(folder("work")))
  end

  def test_a_full_disk_leaves_no_profile
    status = create_in_a_child(limit: 4096, ignore: true)

    assert_equal 3, status.exitstatus
    refute_path_exists folder("work")
    assert_empty Dir.children(File.dirname(folder("work")))
  end

  def test_api_keys_come_to_a_new_profile_only_when_chosen
    put(".tlruby/agent/auth.json", { "anthropic" => { "type" => "api_key", "key" => "sk-one" } }, mode: 0o600)

    copy_from(default_folder, :profile, %i[settings skills instructions])
    refute_path_exists File.join(folder("work"), "auth.json")

    copy_from(default_folder, :profile, %i[keys], select("other"))
    assert_equal "sk-one", json(".tlruby/profiles/other/auth.json").dig("anthropic", "key")
  end

  def test_without_a_screen_the_reason_and_the_names_are_told
    select("work").create

    message = select("play").missing(screen: false)

    assert_includes message, 'There is no profile "play".'
    assert_includes message, "Profiles: default, work."
    assert_includes message, "only when it can ask"
    refute_path_exists folder("play")
  end

  def test_an_existing_profile_is_not_created_again
    select("work").create
    put(".tlruby/profiles/work/settings.json", { "a" => 1 })

    assert_raises(TLRuby::Profile::Refused) { select("work").create }
    assert_raises(TLRuby::Profile::Refused) { select.create }
    assert_equal({ "a" => 1 }, json(".tlruby/profiles/work/settings.json"))
  end

  private

  def session(profile, id)
    header = JSON.generate("type" => "session", "version" => 3, "id" => id,
                           "timestamp" => "2026-12-01T10:00:00.000Z", "cwd" => @cwd)
    base = profile == "default" ? ".tlruby/agent" : ".tlruby/profiles/#{profile}"
    message = JSON.generate("type" => "message", "id" => "01", "parentId" => nil,
                            "timestamp" => "2026-12-01T10:00:01.000Z",
                            "message" => { "role" => "user", "content" => "hi", "timestamp" => 1 })
    name = TLRuby::Profile.session_folder_name(@cwd)
    put("#{base}/sessions/#{name}/2026-12-01T10-00-00-000Z_#{id}.jsonl", "#{header}\n#{message}\n")
  end
end

# REQ-PROFILE-1 through the readers of the folder: settings, keys, models, sessions.
class ProfileReadersTest < Minitest::Test
  include Homes

  Store = TLRuby::Session::Store
  List = TLRuby::Session::List

  AT = "2026-12-25T00:00:00.000Z"
  MINE_ID = "01890000-0000-7000-8000-00000000000a"
  WORK_ID = "01890000-0000-7000-8000-00000000000b"

  def profile(name = nil) = TLRuby::Profile.select(home: @home, env: {}, option: name, cwd: @cwd)

  def config(folder: :unset, env: {})
    given = folder == :unset ? {} : { folder: folder }
    TLRuby::Config.load(home: @home, cwd: @cwd, env: env, **given)
  end

  def keyed(config) = config.connection("anthropic").then { [it.key, it.key_source] }

  def settings(folder, model, key)
    put "#{folder}/settings.json", { "defaultModel" => model }
    put "#{folder}/auth.json", { "anthropic" => { "type" => "api_key", "key" => key } }, mode: 0o600
  end

  def session(folder, id)
    name = TLRuby::Profile.session_folder_name(@cwd)
    records = [{ type: "session", version: 3, id: id, timestamp: AT, cwd: @cwd },
               { type: "message", id: "a1", parentId: nil, timestamp: AT,
                 message: { role: "user", content: "hello", timestamp: 1 } }]
    put "#{folder}/sessions/#{name}/2026-12-25T00-00-00-000Z_#{id}.jsonl",
        records.map { "#{JSON.generate(it)}\n" }.join
  end

  def both
    settings ".tlruby/agent", "default-model", "sk-default"
    settings ".tlruby/profiles/work", "work-model", "sk-work"
    session ".tlruby/agent", MINE_ID
    session ".tlruby/profiles/work", WORK_ID
  end

  def test_settings_and_keys_come_from_the_given_folder_alone
    both
    work = config(folder: profile("work").folder)

    assert_equal "work-model", work.default_model
    assert_equal ["sk-work", "~/.tlruby/profiles/work/auth.json"], keyed(work)
    assert_equal "default-model", config.default_model
    assert_equal ["sk-default", "~/.tlruby/agent/auth.json"], keyed(config)
  end

  def test_without_a_folder_the_environment_chooses_it
    both

    assert_equal "work-model", config(env: { "TLRUBY_PROFILE" => "work" }).default_model
    assert_equal "~/.tlruby/profiles/work/models.json", config(folder: profile("work").folder).shown("models.json")
  end

  def test_a_project_setting_cannot_change_the_folder
    both
    put "work/.tlruby/settings.json", { "profile" => "work", "defaultThinkingLevel" => "low" }

    assert_equal "default-model", config.default_model
    assert_equal profile.folder, config.folder
  end

  def test_the_note_on_an_unlisted_model_names_the_profiles_models_file
    both
    note = config(folder: profile("work").folder).catalog.model("anthropic", "claude-next").note

    assert_includes note, "~/.tlruby/profiles/work/models.json can describe it."
  end

  def test_continue_and_resume_find_only_that_profiles_sessions
    both
    work = profile("work")

    listed = List.new(Store.folder(@home, @cwd, agent: work.folder)).all.map(&:id)

    assert_equal [WORK_ID], listed
    assert_equal [MINE_ID], List.new(Store.folder(@home, @cwd)).all.map(&:id)
    found = List.find(WORK_ID, home: @home, cwd: @cwd, agent: work.folder)

    assert_includes found, "/.tlruby/profiles/work/sessions/"
  end

  def test_a_session_id_of_another_profile_is_not_found
    both

    error = assert_raises(TLRuby::Session::Error) do
      List.find(MINE_ID, home: @home, cwd: @cwd, agent: profile("work").folder)
    end
    assert_includes error.message, "No session found matching '#{MINE_ID}'"
    assert_raises(TLRuby::Session::Error) { Store.find(WORK_ID, home: @home, cwd: @cwd) }
  end

  def test_two_profiles_run_at_the_same_time
    both
    ready, told = IO.pipe
    held, release = IO.pipe
    children = { nil => "default-model", "work" => "work-model" }.map do |name, model|
      fork do
        release.close
        chosen = profile(name)
        loaded = config(folder: chosen.folder)
        path = Dir.glob("#{Store.folder(@home, @cwd, agent: chosen.folder)}/*.jsonl").fetch(0)
        session = Store.open(path, cwd: @cwd, warnings: StringIO.new)
        session.rename("written by #{loaded.default_model}")
        told.write(".")
        held.read
        session.close
        exit!(loaded.default_model == model ? 0 : 1)
      end
    end
    told.close

    assert_equal "..", ready.read(2), "both hold their session open at once"
    release.close

    assert(children.all? { Process.wait2(it).last.success? })
    { nil => ["default-model", "work-model"], "work" => ["work-model", "default-model"] }.each do |name, (own, other)|
      written = Dir.glob("#{profile(name).folder}/sessions/*/*.jsonl").map { File.read(it) }.join

      assert_includes written, "written by #{own}"
      refute_includes written, "written by #{other}"
    end
  ensure
    [ready, held, release, told].each { it&.close unless it&.closed? }
  end

  def test_the_command_to_reopen_names_the_profile
    both
    work = profile("work")
    folder = Store.folder(@home, @cwd, agent: work.folder)
    path = List.find(WORK_ID, home: @home, cwd: @cwd, agent: work.folder)
    opened = Store.open(path, cwd: @cwd, warnings: StringIO.new)

    command = List.command_to_reopen(opened, folder: folder, profile: work.reopen_arguments)

    assert_match(/\Atlruby --profile work --resume \S+\z/, command)
    assert_match(/\Atlruby --resume \S+\z/, List.command_to_reopen(opened, folder: folder))
  ensure
    opened&.close
  end

  def test_the_tools_notice_is_recorded_in_the_profile
    work = File.join(@home, ".tlruby", "profiles", "work")
    first = TLRuby::CLI::FirstRun.new(work)

    assert_predicate first, :due?
    assert_nil first.record
    refute_predicate first, :due?
    assert_path_exists File.join(work, "tools-notice-shown")
    refute_path_exists File.join(@home, ".tlruby", "agent")
    assert_includes TLRuby::CLI::FirstRun.new(nil).record, "HOME is not set"
  end

  def test_the_message_for_a_missing_key_names_the_profiles_files
    work = config(folder: profile("work").folder)
    args = TLRuby::CLI::Args.parse(%w[--profile work])
    choice = TLRuby::CLI::Choice.new(args, config: work, cwd: @cwd, tools: [], warnings: StringIO.new)

    assert_includes choice.missing_key("anthropic"), "add it to ~/.tlruby/profiles/work/auth.json"
    assert_includes choice.missing_key("mine"),
                    "~/.tlruby/profiles/work/models.json or to auth.json"
  end

  def status_line(width, profile)
    line = TLRuby::TUI::StatusLine.new(cwd: "/a/project", model: "claude-opus-5-5", thinking: "high", profile: profile)
    line.line(width).spans.map(&:content).join
  end

  def test_the_status_line_and_status_show_the_profile
    assert_includes status_line(80, "work"), "profile work"
    assert_includes status_line(20, "work"), "profile work", "a narrow line drops the profile"
    refute_includes status_line(80, nil), "profile"

    host = FakeHost.new
    host.about = TLRuby::TUI::BuiltinCommands::About.new(provider: "anthropic", model: "m", thinking: "high",
                                                         key_source: "k", context_window: 1, folder: "/work",
                                                         instructions: nil, skills: nil)
    host.profile = "work"
    commands = TLRuby::TUI::Commands.new { |text, kind| host.notice(text, kind) }
    TLRuby::TUI::BuiltinCommands.register(commands, host)
    commands.dispatch("/status", running: false)

    assert_includes host.popups.last.fetch(1).lines(chomp: true), "Profile: work"
  end

  def test_the_command_line_takes_the_profile_and_the_import
    args = TLRuby::CLI::Args.parse(%w[--profile work --import-pi])

    assert_equal "work", args.profile
    assert_predicate args, :import_pi?
    assert_empty args.errors
    refute_predicate TLRuby::CLI::Args.parse([]), :import_pi?
    assert_includes TLRuby::CLI::Args.parse(%w[--profile]).errors, "--profile requires a value"
    assert_includes TLRuby::CLI::Args::HELP, "--profile <name>"
    assert_includes TLRuby::CLI::Args::HELP, "--import-pi"
  end
end
