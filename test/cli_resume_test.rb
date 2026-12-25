# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/cli/args"
require "tlruby/session/store"
require "support/saved_sessions"
require "support/system_motion"
require "support/tui_session"

# Opening a session that is named: --resume, -r and /resume.
class CliResumeTest < Minitest::Test
  include SystemMotion
  include TUISession
  include SavedSessions

  FIRST = "0189aaaa-1111-7000-8000-000000000001"
  TWIN = "0189aaaa-2222-7000-8000-000000000002"
  ALONE = "0199cccc-3333-7000-8000-000000000003"
  LINE = "Resume this session with: tlruby --resume"

  # Yields a HOME and a project folder that hold the three sessions.
  def with_sessions
    Dir.mktmpdir("tlruby-resume") do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      saved_session(home, project, id: FIRST, asked: "first question", answer: "first answer", name: "parser work")
      saved_session(home, project, id: TWIN, asked: "twin question", answer: "twin answer")
      saved_session(home, project, id: ALONE, asked: "lone question", answer: "lone answer")
      yield home, project
    end
  end

  # Runs exe/tlruby with no terminal and yields what it wrote and the server.
  def run_tlruby(home, project, *args)
    FakeLLM.run(text: "again") do |url, server|
      out, err, status = FakeLLM.tlruby(url, *args, home: home, chdir: project)
      yield out, err, status.exitstatus, server
    end
  end

  def asked_of(server) = server.requests.fetch(0).json.fetch("messages").map { |message| JSON.generate(message) }.join

  def parsed(*argv) = TLRuby::CLI::Args.parse(argv)

  def assert_goes_on(home, project, argument, question)
    run_tlruby(home, project, "--resume", argument, "-p", "more") do |out, err, status, server|
      assert_equal [0, "again\n"], [status, out], err
      assert_includes asked_of(server), question
    end
  end

  def assert_refused(home, project, args, said)
    run_tlruby(home, project, *args) do |out, err, status, server|
      assert_equal 1, status, out
      assert_includes err, said
      assert_empty server.requests
    end
  end

  def held(home, project, id)
    path = session_files(home).find { |file| file.include?(id) }
    store = TLRuby::Session::Store.open(path, cwd: File.realpath(project), warnings: $stderr)
    begin
      yield
    ensure
      store.close
    end
  end

  def leave(screen)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # A link to nothing, which also stands for a file that vanishes while the
  # folder is read, a pipe, and a file nobody may read.
  def spoil(folder)
    File.symlink(File.join(folder, "gone"), File.join(folder, "2099-dangling.jsonl"))
    File.mkfifo(File.join(folder, "2099-pipe.jsonl"))
    shut = File.join(folder, "2099-shut.jsonl")
    File.write(shut, "x")
    File.chmod(0o000, shut)
  end

  def test_what_cannot_be_read_in_the_session_folder_is_passed_over
    with_sessions do |home, project|
      spoil(session_folder(home, project))

      [["-c"], ["--resume", ALONE], ["--session", ALONE]].each do |args|
        run_tlruby(home, project, *args, "-p", "more") do |out, err, status, _|
          assert_equal [0, "again\n"], [status, out], "#{args}: #{err}"
        end
      end
      require "tlruby/session/list"
      listed = TLRuby::Session::List.new(session_folder(home, project)).all.map(&:id)
      assert_equal [FIRST, TWIN, ALONE].sort, listed.sort
    end
  end

  def test_a_folder_of_other_sessions_that_cannot_be_read_is_passed_over
    require "tlruby/session/list"
    with_sessions do |home, project|
      shut = File.join(File.dirname(session_folder(home, project)), "--shut--")
      Dir.mkdir(shut, 0o000)
      begin
        assert_refused(home, project, ["--session", "ffff", "-p", "more"], "No session found matching 'ffff'")
        everywhere = TLRuby::Session::List.browse(session_folder(home, project), cwd: File.realpath(project),
                                                                                  chosen: false, everywhere: true)
        assert_equal [FIRST, TWIN, ALONE].sort, everywhere.all.map(&:id).sort
      ensure
        File.chmod(0o700, shut)
      end
    end
  end

  def test_a_full_id_opens_that_session
    with_sessions do |home, project|
      assert_goes_on(home, project, TWIN, "twin question")
    end
  end

  def test_the_start_of_an_id_opens_the_only_session_it_means
    with_sessions do |home, project|
      assert_goes_on(home, project, "0199", "lone question")
    end
  end

  def test_a_file_path_opens_that_session
    with_sessions do |home, project|
      path = session_files(home).find { |file| file.include?(FIRST) }

      assert_goes_on(home, project, path, "first question")
      assert_refused(home, project, ["--resume", "#{path}.gone.jsonl", "-p", "hi"], "No session file at")
    end
  end

  def test_the_exact_name_of_a_session_opens_it
    with_sessions do |home, project|
      assert_goes_on(home, project, "parser work", "first question")
      assert_refused(home, project, ["--resume", "parser", "-p", "hi"], "No session found matching 'parser'")
    end
  end

  def test_resume_without_a_value_is_only_for_a_screen
    [["-r"], ["--resume"], ["-r", "--verbose"], ["-r", "@notes.md"]].each do |argv|
      args = parsed(*argv)

      assert_predicate args, :resume?, argv.inspect
      assert_nil args.resume, argv.inspect
      assert_empty args.errors, argv.inspect
    end
    assert_includes parsed("-r", "-p").errors, "--resume without a session cannot be combined with --print"
    assert_includes parsed("-r", "--mode", "json").errors,
                    "--resume without a session cannot be combined with --mode json"
    with_sessions do |home, project|
      assert_refused(home, project, ["-r"], "--resume without a session needs a terminal")
      assert_refused(home, project, ["--acp", "-r"], "--resume cannot be used with --acp")
    end
  end

  def test_the_word_after_resume_is_the_session_and_never_a_message
    args = parsed("-r", "0199", "hello")

    assert_equal ["0199", ["hello"]], [args.resume, args.messages]
    assert_equal ["-x", []], [parsed("--resume=-x").resume, parsed("--resume=-x").messages]
  end

  def test_resume_with_an_equals_sign_takes_the_value_after_it
    with_sessions do |home, project|
      run_tlruby(home, project, "--resume=#{ALONE}", "-p", "more") do |out, err, status, server|
        assert_equal [0, "again\n"], [status, out], err
        assert_includes asked_of(server), "lone question"
      end
    end
    assert_includes parsed("--resume=").errors, "--resume= requires a session"
  end

  def test_json_mode_takes_a_session_as_session_does
    with_sessions do |home, project|
      run_tlruby(home, project, "--mode", "json", "-r", ALONE, "more") do |out, err, status, server|
        assert_equal 0, status, err
        assert_equal ALONE, JSON.parse(out.lines.first).fetch("id")
        assert_includes asked_of(server), "lone question"
        refute_includes out + err, LINE
      end
    end
  end

  def test_an_id_no_session_has_is_refused_and_nothing_is_started
    with_sessions do |home, project|
      before = session_files(home)

      assert_refused(home, project, ["--resume", "ffffffff", "-p", "hi"], "No session found matching 'ffffffff'")
      assert_equal before, session_files(home)
    end
  end

  def test_a_start_that_fits_several_sessions_is_refused_with_their_ids_and_names
    with_sessions do |home, project|
      run_tlruby(home, project, "--resume", "0189aaaa", "-p", "hi") do |_out, err, status, server|
        assert_equal 1, status
        assert_includes err, "Several sessions match '0189aaaa'"
        assert_includes err, "#{FIRST}  parser work"
        assert_includes err, "#{TWIN}  twin question"
        refute_includes err, ALONE
        assert_empty server.requests
      end
    end
  end

  def test_control_characters_in_an_id_never_reach_the_terminal
    with_sessions do |home, project|
      odd = "odd\e]52;c;eA==\a\e[31m"
      saved_session(home, project, id: "#{odd}-1", asked: "one", answer: "1")
      saved_session(home, project, id: "#{odd}-2", asked: "two", answer: "2")
      ["odd", "none\e]52;c;eA==\a\e[31m\rhere"].each do |argument|
        run_tlruby(home, project, "--resume", argument, "-p", "hi") do |out, err, status, _server|
          assert_equal 1, status, out
          assert_match(/Several sessions match|No session found matching/, err)
          refute_match(/[\a\e\r]/, err)
        end
      end
    end
  end

  def test_resume_cannot_be_combined_with_another_choice_of_session
    { ["--session", "x"] => "--session", ["--session-id", "x"] => "--session-id", ["--fork", "x"] => "--fork",
      ["--continue"] => "--continue", ["--no-session"] => "--no-session" }.each do |other, name|
      assert_includes parsed("--resume", "y", *other).errors, "--resume cannot be combined with #{name}"
      assert_includes parsed("-r", *other).errors, "--resume cannot be combined with #{name}"
    end
  end

  def test_help_says_that_resume_takes_a_session
    assert_includes TLRuby::CLI::Args::HELP, "-r, --resume [<session>]"
    assert_includes TLRuby::CLI::Args::HELP, "The word after it is always the session"
  end

  def test_a_session_another_program_has_open_is_refused
    with_sessions do |home, project|
      held(home, project, ALONE) do
        assert_refused(home, project, ["--resume", ALONE, "-p", "hi"], "the session is in use by")
      end
    end
  end

  def test_resume_with_an_id_opens_the_session_on_the_screen_and_says_how_to_reopen_it
    with_sessions do |home, project|
      with_screen(args: ["--resume", ALONE], home: home, project: project) do |screen, _server|
        answered(screen, "lone answer")
        leave(screen)

        assert_includes screen.output, "#{LINE} 0199cccc"
        refute_includes screen.output, "#{LINE} #{ALONE}"
      end
    end
  end

  def test_the_resume_line_gives_the_whole_id_when_the_short_one_fits_two_sessions
    with_sessions do |home, project|
      with_screen(args: ["-r", FIRST], home: home, project: project) do |screen, _server|
        answered(screen, "first answer")
        leave(screen)

        assert_includes screen.output, "#{LINE} #{FIRST}"
      end
    end
  end

  def test_leaving_an_empty_session_prints_no_resume_line
    with_sessions do |home, project|
      with_screen(home: home, project: project) do |screen, _server|
        ready(screen)
        leave(screen)

        refute_includes screen.output, LINE
      end
    end
  end

  def test_resume_with_an_id_during_a_run_stops_the_run_and_opens_the_session
    with_sessions do |home, project|
      with_screen(long_answer(400, pause: 0.05), says("after"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "talk")
        screen.wait_for("word1", "the run never started")
        ask(screen, "/resume #{ALONE}")
        answered(screen, "lone answer")
        screen.wait_gone("word1")
        ask(screen, "go on")
        answered(screen, "after")

        sent = JSON.generate(server.requests.last.json.fetch("messages"))
        assert_includes sent, "lone question"
        refute_includes sent, "talk"
        leave(screen)
      end
    end
  end

  def test_resume_suggests_the_sessions_that_match_what_is_typed
    with_sessions do |home, project|
      with_screen(home: home, project: project) do |screen, _server|
        ready(screen)
        screen.type("/resume pars")
        screen.wait_for("parser work", "no session was suggested")
        screen.key(:enter)
        screen.wait_until("the id was not filled in") { screen.input_lines == ["/resume #{FIRST}"] }
        screen.key(:enter)
        answered(screen, "first answer")
        leave(screen)
      end
    end
  end

  def test_resume_of_a_session_that_is_held_or_unknown_keeps_the_current_one
    with_sessions do |home, project|
      held(home, project, ALONE) do
        with_screen(says("kept"), says("still"), home: home, project: project) do |screen, server|
          ready(screen)
          ask(screen, "stay here")
          answered(screen, "kept")
          ask(screen, "/resume #{ALONE}")
          screen.wait_for("the session is in use by")
          ask(screen, "/resume ffffffff")
          screen.wait_for("No session found matching 'ffffffff'")
          ask(screen, "and on")
          answered(screen, "still")

          assert_includes JSON.generate(server.requests.last.json.fetch("messages")), "stay here"
          leave(screen)
        end
      end
    end
  end
end
