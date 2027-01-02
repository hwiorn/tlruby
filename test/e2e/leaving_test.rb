# frozen_string_literal: true

require "test_helper"
require "shellwords"
require "support/held_screen"

# A session of another folder, a session that cannot be written, and the shell
# lines of a run: what is left, what goes on and what is said.
class LeavingEndToEndTest < Minitest::Test
  include HeldScreen

  # ---- A session of another folder ----

  # A home with a session held in the folder "there", and a second folder.
  def with_two_folders(profile: nil)
    ScreenFolder.make do |base|
      home, there, here = %w[home there here].map { File.join(File.realpath(base), _1) }
      FileUtils.mkdir_p([home, there, here])
      FileUtils.mkdir_p(File.join(home, ".tlruby/profiles", profile), mode: 0o700) if profile
      args = profile ? ["--profile", profile] : []
      with_screen(says("there-done"), args: args, home: home, project: there) do |screen, _server|
        ready(screen)
        send_line(screen, "work of there")
        answered(screen, "there-done")
        run_over(screen)
        quit(screen)
      end
      path = Dir[File.join(home, ".tlruby/**/sessions/**/*.jsonl")].fetch(0)
      yield home, there, here, path, args
    end
  end

  def test_a_session_of_another_folder_is_not_gone_on_with_and_its_command_is_shown
    with_two_folders do |home, there, here, path, args|
      with_screen(says("here-done"), args: args, home: home, project: here, cols: 600) do |screen, server|
        ready(screen)
        send_line(screen, "/resume #{path}")
        screen.wait_for("was held in another folder")
        command = "cd #{Shellwords.escape(there)} && tlruby --session #{Shellwords.escape(path)}"
        screen.wait_until("the command to open it was not shown with its button") do
          screen.lines.any? { _1.include?(command) && _1.rstrip.end_with?("copy") }
        end

        refute_includes screen.text, "work of there"
        send_line(screen, "work of here")
        answered(screen, "here-done")
        assert_equal ["work of here"], said(server.requests.last)
        refute_includes File.read(path), "work of here"
        quit(screen)
      end
    end
  end

  def test_the_command_of_a_named_profile_names_it
    with_two_folders(profile: "work") do |home, there, here, path, args|
      with_screen(args: args, home: home, project: here, cols: 600) do |screen, _server|
        ready(screen)
        send_line(screen, "/resume #{path}")
        screen.wait_for("cd #{Shellwords.escape(there)} && tlruby --profile work --session ")
        quit(screen)
      end
    end
  end

  def test_the_list_over_all_folders_shows_the_folder_and_choosing_it_stays_here
    with_two_folders do |home, there, here, _path, args|
      with_screen(args: args, home: home, project: here, cols: 200) do |screen, server|
        ready(screen)
        send_line(screen, "/resume")
        screen.wait_for("Resume session")
        # The right arrow goes from this folder to all folders.
        screen.type("\e[C")
        screen.wait_until("the folder of the session is not in its entry") do
          screen.lines.any? { _1.include?("work of there") && _1.include?(there) }
        end
        screen.key(:enter)
        screen.wait_for("was held in another folder")

        assert_empty server.requests
        quit(screen)
      end
    end
  end

  # tlruby -r has no session to stay in, so the choice stays open.
  def test_choosing_it_for_dash_r_shows_the_command_and_leaves_the_choice_open
    with_two_folders do |home, there, here, _path, args|
      with_screen(args: [*args, "-r"], home: home, project: here, cols: 600) do |screen, server|
        screen.wait_for("Resume session")
        screen.type("\e[C")
        screen.wait_for("work of there")
        screen.key(:enter)
        screen.wait_for("cd #{Shellwords.escape(there)} && tlruby --session ", "the command was not shown")
        screen.wait_for("Resume session", "the choice was not left open")

        assert_empty server.requests
        screen.key(:esc)
        assert_equal 0, left(screen)
      end
    end
  end

  # ---- What a conversation leaves behind ----

  def ran_in(records) = records.count { |record| record.dig("message", "role") == "bashExecution" }

  def test_a_shell_line_that_cannot_be_written_does_not_go_into_the_next_session
    with_held(*answers("first-done", "second-done")) do |screen, server, _folder, home|
      begun(screen)
      forbid_writing(home)
      send_line(screen, "!echo from-old")
      screen.wait_for("cannot save the session")
      send_line(screen, "/new")
      screen.wait_for("Not saved in the conversation you left")
      assert_includes screen.text, "!echo from-old"
      send_line(screen, "hello new")
      answered(screen, "second-done")
      run_over(screen)

      assert_equal ["hello new"], said(server.requests.last)
      assert_equal 1, screen.text.scan("Not saved").size
      assert_equal 0, ran_in(saved(home).values.flatten)
      allow_writing(home)
      quit(screen)
    end
  end

  # The session stays the same, but not the conversation.
  def test_going_back_drops_a_shell_line_that_cannot_be_written_and_says_so
    with_held(*answers("first-done", "second-done", "third-done")) do |screen, server, _folder, home|
      begun(screen)
      send_line(screen, "second ask")
      answered(screen, "second-done")
      run_over(screen)
      forbid_writing(home)
      send_line(screen, "!echo from-old")
      screen.wait_for("cannot save the session")
      send_line(screen, "/rewind")
      screen.wait_for("Rewind")
      screen.key(:enter)
      screen.wait_for("Not saved in the conversation you left")
      assert_includes screen.text, "!echo from-old"
      allow_writing(home)
      screen.key(:enter)
      answered(screen, "third-done")

      refute_includes said(server.requests.last).join("\n"), "from-old"
      assert_equal 0, ran_in(saved(home).values.flatten)
      quit(screen)
    end
  end

  SUMMARIES = { "compaction" => { "keepRecentTokens" => 5 } }.freeze

  # A message that could not be saved leaves the session to be mended, which
  # /compact does first.
  def refused_summary(screen, path)
    File.chmod(0o400, path)
    send_line(screen, "!echo dirty")
    screen.wait_for("cannot save the session")
    send_line(screen, "/compact")
    screen.wait_for("The summary that was asked for was not made")
  end

  def test_a_summary_that_was_refused_is_not_made_later
    with_held(*answers("first-done", "gamma-done", "unwanted"), settings: SUMMARIES) do |screen, server, _folder, home|
      send_line(screen, "first ask #{"word " * 20}")
      answered(screen, "first-done")
      run_over(screen)
      refused_summary(screen, saved(home).keys.fetch(0))

      allow_writing(home)
      send_line(screen, "gamma")
      answered(screen, "gamma-done")
      run_over(screen)

      assert_equal 2, server.requests.size, "a summary was asked for that the user did not ask for again"
      refute(saved(home).values.flatten.any? { |record| record["type"] == "compaction" })
      quit(screen)
    end
  end

  def test_a_summary_that_was_refused_is_not_made_of_another_session
    replies = answers("first-done", "alpha-done", "gamma-done", "unwanted")
    with_held(*replies, settings: SUMMARIES) do |screen, server, _folder, home|
      begun(screen)
      send_line(screen, "/new")
      screen.wait_for("New session started")
      send_line(screen, "alpha question #{"word " * 20}")
      answered(screen, "alpha-done")
      run_over(screen)
      paths = saved(home).keys.partition { |path| File.read(path).include?("first ask") }
      first, other = paths.map { |found| found.fetch(0) }
      send_line(screen, "/resume #{first}")
      screen.wait_for("Resumed session")
      refused_summary(screen, first)

      send_line(screen, "/resume #{other}")
      screen.wait_until("the other session is not shown") { screen.text.include?("alpha question") }
      send_line(screen, "gamma")
      answered(screen, "gamma-done")
      run_over(screen)

      assert_equal 3, server.requests.size
      refute(saved(home).fetch(other).any? { |record| record["type"] == "compaction" })
      File.chmod(0o600, first)
      quit(screen)
    end
  end

  BROKEN_SCREEN = File.expand_path("../support/tlruby_with_broken_screen", __dir__)

  # An error that is no error of the session closes the screen. What was typed
  # during the run is said once the terminal is back.
  def test_an_unexpected_error_says_what_was_not_sent
    # Long enough to type during it, and over well within the wait below where a
    # pause takes five times as long, as on the macOS runners.
    with_screen(long_answer(120, pause: 0.02), command: BROKEN_SCREEN, cols: 100) do |screen, _server|
      ready(screen)
      send_line(screen, "break")
      # A message typed before the request is out goes with it; the first words
      # of the answer come after that.
      answered(screen, "word1")
      queue(screen, "steer this")
      queue(screen, "and follow", ALT_ENTER)

      assert_equal 1, left(screen)
      said = screen.output.split("\e[?1049l").last
      assert_includes said, "Not sent: steer this"
      assert_includes said, "Not sent: and follow"
    end
  end

  # The other side of it: what a request took along was sent, and is not said.
  def test_a_message_that_went_with_the_request_is_in_the_session_and_not_said_as_unsent
    ScreenFolder.make do |home|
      sleeps = FakeLLM.reply(FakeLLM.tool_events(["a", "bash", { command: "sleep 1" }]))
      with_screen(sleeps, says("one"), command: BROKEN_SCREEN, cols: 100, home: home,
                                     env: { "TLRUBY_BYPASS_PERMISSIONS" => "1" }) do |screen, server|
        ready(screen)
        send_line(screen, "break")
        screen.wait_for("sleep 1")
        # It waits for the command to end and goes with the next request.
        send_line(screen, "take this along")

        assert_equal 1, left(screen)
        refute_includes screen.output.split("\e[?1049l").last, "Not sent:"
        assert_equal ["break", "take this along"], server.requests.fetch(1).user_texts.values_at(0, -1)
        assert_includes JSON.generate(saved(home).values), "take this along"
      end
    end
  end

  # ---- A session that cannot be written ----

  def forbid_writing(home) = saved(home).each_key { File.chmod(0o400, _1) }

  def allow_writing(home) = saved(home).each_key { File.chmod(0o600, _1) }

  # A first run, so that there is a file to forbid.
  def begun(screen)
    send_line(screen, "first ask")
    answered(screen, "first-done")
    run_over(screen)
  end

  def assert_written_once(home)
    records = saved(home).values.flatten
    ids = records.filter_map { _1["id"] }
    assert_equal ids.uniq, ids, "a record was written twice"
    records
  end

  def test_while_it_cannot_be_written_nothing_is_sent_and_it_is_said_each_time
    with_held(*answers("first-done", "second-done")) do |screen, server, _folder, home|
      begun(screen)
      forbid_writing(home)
      2.times do |time|
        send_line(screen, time.zero? ? "second ask" : "")
        screen.wait_until("it was not said again") { screen.text.scan("cannot save the session").size == time + 1 }
        input_shows(screen, "second ask")
      end
      assert_equal 1, server.requests.size

      allow_writing(home)
      screen.key(:enter)
      answered(screen, "second-done")

      assert_equal ["first ask", "second ask"], said(server.requests.last)
      users = assert_written_once(home).select { _1.dig("message", "role") == "user" }
      assert_equal 2, users.size
      quit(screen)
    end
  end

  def test_a_reply_that_cannot_be_written_stays_counted_and_is_written_later
    usage = { input_tokens: 4_000, output_tokens: 1 }
    reply = FakeLLM.reply([FakeLLM.message_start(usage), *FakeLLM.text_block(0, "paid ", "answer"),
                           *FakeLLM.message_end], pause: 1.0)
    with_held(says("first-done"), reply, says("third-done")) do |screen, server, _folder, home|
      begun(screen)
      send_line(screen, "second ask")
      screen.wait_for("paid")
      forbid_writing(home)
      screen.wait_for("cannot save the session")
      send_line(screen, "/usage")
      screen.wait_for(/4[.,]?0?k/, "the paid reply is not counted")
      close_window(screen)

      allow_writing(home)
      send_line(screen, "third ask")
      answered(screen, "third-done")

      assert_includes JSON.generate(server.requests.last.json.fetch("messages")), "paid answer"
      replies = assert_written_once(home).select { _1.dig("message", "role") == "assistant" }
      assert_equal 3, replies.size
      quit(screen)
    end
  end

  def test_a_to_do_item_that_cannot_be_written_is_not_added_and_the_screen_stays
    with_held(*answers("first-done", "second-done")) do |screen, _server, _folder, home|
      begun(screen)
      forbid_writing(home)
      send_line(screen, "/todo water the plants")
      screen.wait_for("cannot save the session")
      send_line(screen, "/todo")
      screen.wait_for("The to-do list is empty.")

      allow_writing(home)
      send_line(screen, "second ask")
      answered(screen, "second-done")
      refute_includes assert_written_once(home).to_s, "water the plants"
      quit(screen)
    end
  end

  def test_a_shell_line_that_cannot_be_written_is_written_with_the_next_message
    with_held(*answers("first-done", "second-done")) do |screen, server, _folder, home|
      begun(screen)
      forbid_writing(home)
      send_line(screen, "!echo from-idle")
      screen.wait_for("cannot save the session")
      assert_equal 1, server.requests.size

      allow_writing(home)
      send_line(screen, "second ask")
      answered(screen, "second-done")

      assert_includes said(server.requests.last).join("\n"), "Ran `echo from-idle`"
      runs = assert_written_once(home).select { _1.dig("message", "role") == "bashExecution" }
      assert_equal 1, runs.size
      quit(screen)
    end
  end

  def test_a_summary_that_cannot_be_written_leaves_the_screen_open
    settings = { "compaction" => { "keepRecentTokens" => 5 } }
    replies = answers("alpha-answer", "beta-answer", "summed-up", "gamma-answer")
    with_held(*replies, settings: settings) do |screen, _server, _folder, home|
      send_line(screen, "alpha question #{"word " * 20}")
      answered(screen, "alpha-answer")
      run_over(screen)
      send_line(screen, "beta question")
      answered(screen, "beta-answer")
      run_over(screen)
      forbid_writing(home)
      send_line(screen, "/compact")
      screen.wait_for("cannot save the session")

      allow_writing(home)
      send_line(screen, "gamma question")
      answered(screen, "gamma-answer")
      assert_written_once(home)
      quit(screen)
    end
  end

  def test_a_message_of_the_command_line_is_in_the_box_when_giving_up_a_pause_cannot_be_written
    ScreenFolder.make do |base|
      home, project = %w[home project].map { File.join(base, _1).tap { |path| Dir.mkdir(path) } }
      with_screen(limited(3600), home: home, project: project) do |screen, _server|
        ready(screen)
        send_line(screen, "hello")
        screen.wait_for("esc to stop waiting")
        quit(screen)
      end
      with_screen(home: home, project: project, args: ["--continue", "carry me"]) do |screen, server|
        screen.wait_for("Go on from where it stopped?")
        forbid_writing(home)
        screen.type("n")
        screen.wait_for("cannot save the session")
        input_shows(screen, "carry me")

        assert_empty server.requests
        allow_writing(home)
        quit(screen)
      end
    end
  end

  # ---- Shell lines in a run ----

  def commands_saved(home)
    saved(home).values.flatten.filter_map { _1.dig("message", "command") }
  end

  def test_a_shell_line_in_a_limit_wait_goes_with_the_message_typed_in_it
    with_held(limited(600), says("after-wait")) do |screen, server, _folder, home|
      send_line(screen, "hello")
      screen.wait_for("Usage limit reached")
      send_line(screen, "!echo from-$((1+1))-wait")
      screen.wait_for("from-2-wait", "the command did not run during the wait")
      # Its output shows while it runs; only a command that has ended is told.
      commands_done(screen)

      send_line(screen, "and now")
      answered(screen, "after-wait")

      told = said(server.requests.last)
      assert_equal 1, told.join("\n").scan("from-2-wait").size, told.inspect
      assert_operator told.index { _1.include?("from-2-wait") }, :<, told.index("and now")
      assert_equal 1, commands_saved(home).size
      quit(screen)
    end
  end

  # What a command gave goes to the model with the conversation. One that still
  # runs when the next message is sent has given nothing yet: the model is told
  # of it once it has ended, without another message.
  def test_a_shell_line_still_running_when_the_message_goes_is_told_when_it_ends
    with_held(limited(600), says("after-wait"), says("third-answer")) do |screen, server, _folder, home|
      send_line(screen, "hello")
      screen.wait_for("Usage limit reached")
      send_line(screen, "!echo from-$((1+1))-wait; while [ ! -e ~/go ]; do sleep 0.1; done")
      screen.wait_for("from-2-wait", "the command did not run during the wait")

      send_line(screen, "and now")
      answered(screen, "after-wait")

      refute_includes said(server.requests.last).join("\n"), "from-2-wait"
      File.write(File.join(home, "go"), "")
      commands_done(screen)
      answered(screen, "third-answer")

      told = said(server.requests.last)
      output = told.index { _1.include?("from-2-wait") }
      assert_equal 1, told.join("\n").scan("from-2-wait").size, told.inspect
      assert_operator told.index { _1.include?("and now") }, :<, output, told.inspect
      assert_equal 1, commands_saved(home).size
      quit(screen)
    end
  end

  # A record the model never sees is in the file at once, even between a tool
  # call and its result.
  def test_a_private_shell_line_is_written_while_a_tool_runs
    with_held(calls(["c1", "bash", { command: "true" }]), says("after-tool")) do |screen, server, folder, home|
      hold(folder, "tool")
      send_line(screen, "long ask")
      held(screen, folder, "tool")
      send_line(screen, "!!echo only-mine")
      screen.wait_until("the command was not written at once") { commands_saved(home) == ["echo only-mine"] }
      free(folder, "tool")
      answered(screen, "after-tool")

      refute_includes JSON.generate(server.requests.last.json), "only-mine"
      assert_equal ["echo only-mine"], commands_saved(home)
      quit(screen)
    end
  end

  def test_a_shell_line_sent_with_alt_enter_runs_at_once_and_is_never_a_message
    with_held(calls(["c1", "bash", { command: "true" }]), says("after-tool"), says("next-done")) do
      |screen, server, folder, home|
      hold(folder, "tool")
      send_line(screen, "long ask")
      held(screen, folder, "tool")
      send_line(screen, "!!echo SECRET-$((6*7))", ALT_ENTER)
      screen.wait_for(/ran .*echo SECRET/, "the command did not run at once")
      send_line(screen, "!echo SHARED-$((6*7))", ALT_ENTER)
      screen.wait_for(/ran .*echo SHARED/, "the second command did not run at once")
      free(folder, "tool")
      answered(screen, "after-tool")
      run_over(screen)
      send_line(screen, "next ask")
      answered(screen, "next-done")

      everything = server.requests.map { JSON.generate(_1.json) }.join
      refute_includes everything, "SECRET"
      refute_includes everything, "!echo"
      assert_includes said(server.requests.last).join("\n"), "SHARED-42"
      assert_equal 2, commands_saved(home).size
      quit(screen)
    end
  end
end
