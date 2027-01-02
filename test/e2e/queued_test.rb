# frozen_string_literal: true

require "test_helper"
require "json"
require "support/tui_session"

# A message typed while a run is ending: after its last look at what waits, in
# a hook of its end or of a message's text. It is sent at once after the run, in
# the order typed and once; after Esc or a stop it goes back to the input box.
class QueuedEndToEndTest < Minitest::Test
  include TUISession

  WITH_MODS = File.expand_path("../support/tlruby_with_mods", __dir__)
  ENTER = "\r"
  ALT_ENTER = "\e\r"

  # Yields the screen with the mod that holds hooks back, the fake server and
  # the folder through which they are held.
  def with_held(*replies, settings: nil)
    ScreenFolder.make do |base|
      home, folder = %w[home folder].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      write(home, settings) if settings
      env = { "TLRUBY_TEST_MODS" => "held", "TLRUBY_TEST_HELD" => folder }
      with_screen(*replies, command: WITH_MODS, env: env, home: home, cols: 100, rows: 40) do |screen, server, _|
        ready(screen)
        yield screen, server, folder
      end
    end
  end

  def write(home, settings)
    FileUtils.mkdir_p(File.join(home, ".tlruby/agent"), mode: 0o700)
    File.write(File.join(home, ".tlruby/agent/settings.json"), JSON.generate(settings))
  end

  def hold(folder, what) = File.write(File.join(folder, "#{what}.hold"), "")

  def held(screen, folder, what)
    screen.wait_until("#{what} was never held") { File.exist?(File.join(folder, "#{what}.held")) }
  end

  def free(folder, what) = File.delete(File.join(folder, "#{what}.hold"))

  # Types +text+ and +key+ while no run is under way.
  def send_line(screen, text, key = ENTER) = screen.type("#{text}#{key}")

  # The same during a run, and waits until the screen shows it as waiting, so
  # that the test goes on only once the program has it.
  def queue(screen, text, key = ENTER)
    screen.type("#{text}#{key}")
    waiting(screen, text)
  end

  def waiting(screen, text)
    screen.wait_for(/^ #{Regexp.escape(text)}(?: · esc to edit|\s*$)/, "#{text.inspect} is not shown as waiting")
  end

  # What the user said in +request+, a message each.
  def said(request) = request.user_texts

  def requests(screen, server, count)
    screen.wait_until("request #{count} never came") { server.requests.size >= count }
  end

  # One more message after all of it: what is left anywhere would come with it,
  # or would have come twice.
  def assert_nothing_is_left(screen, server, answer, before)
    screen.wait_until("the run never ended") { screen.lines[-2].match?(/Done|extracted/) }
    send_line(screen, "last ask")
    answered(screen, answer)

    assert_equal [*before, "last ask"], said(server.requests.last)
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def answers(*words) = words.map { says(_1) }

  def test_a_message_typed_while_the_run_ends_is_sent_at_once_after_it
    with_held(*answers("one-done", "two-done", "three-done")) do |screen, server, folder|
      hold(folder, "settled")
      send_line(screen, "first ask")
      held(screen, folder, "settled")
      queue(screen, "second ask")
      free(folder, "settled")
      requests(screen, server, 2)
      answered(screen, "two-done")

      assert_equal ["first ask", "second ask"], said(server.requests[1])
      assert_nothing_is_left(screen, server, "three-done", ["first ask", "second ask"])
      assert_equal 3, server.requests.size
      quit(screen)
    end
  end

  def test_two_messages_typed_while_the_run_ends_are_sent_in_the_order_typed
    with_held(*answers("one-done", "two-done", "three-done", "four-done")) do |screen, server, folder|
      hold(folder, "settled")
      send_line(screen, "first ask")
      held(screen, folder, "settled")
      queue(screen, "second ask")
      queue(screen, "third ask")
      free(folder, "settled")
      requests(screen, server, 3)
      answered(screen, "three-done")

      assert_equal ["first ask", "second ask", "third ask"], said(server.requests[2])
      assert_nothing_is_left(screen, server, "four-done", ["first ask", "second ask", "third ask"])
      quit(screen)
    end
  end

  def test_a_follow_up_and_then_a_message_typed_while_the_run_ends_keep_their_order
    with_held(*answers("one-done", "two-done", "three-done", "four-done")) do |screen, server, folder|
      hold(folder, "settled")
      send_line(screen, "first ask")
      held(screen, folder, "settled")
      queue(screen, "followed up", ALT_ENTER)
      queue(screen, "then said")
      free(folder, "settled")
      requests(screen, server, 3)
      answered(screen, "three-done")

      assert_equal ["first ask", "followed up"], said(server.requests[1])
      assert_equal ["first ask", "followed up", "then said"], said(server.requests[2])
      assert_nothing_is_left(screen, server, "four-done", ["first ask", "followed up", "then said"])
      quit(screen)
    end
  end

  # The hook that reads a follow-up takes it for itself, so no run follows.
  def test_a_message_typed_while_a_follow_up_is_read_is_sent_when_nothing_else_is
    with_held(says("one-", "done", pause: 0.5), *answers("two-done", "three-done")) do |screen, server, folder|
      hold(folder, "input")
      send_line(screen, "first ask")
      requests(screen, server, 1)
      queue(screen, "slow drop", ALT_ENTER)
      held(screen, folder, "input")
      queue(screen, "after it")
      free(folder, "input")
      requests(screen, server, 2)
      answered(screen, "two-done")

      assert_equal ["first ask", "after it"], said(server.requests[1])
      assert_nothing_is_left(screen, server, "three-done", ["first ask", "after it"])
      quit(screen)
    end
  end

  # Enter during a run, and the run ends while a hook still has the message.
  def test_a_message_a_hook_holds_until_the_run_has_passed_is_sent
    with_held(says("one-", "done", pause: 0.3), *answers("two-done", "three-done")) do |screen, server, folder|
      hold(folder, "settled")
      hold(folder, "input")
      send_line(screen, "first ask")
      requests(screen, server, 1)
      screen.type("slow steer#{ENTER}")
      held(screen, folder, "input")
      held(screen, folder, "settled")
      free(folder, "input")
      waiting(screen, "slow steer")
      free(folder, "settled")
      requests(screen, server, 2)
      answered(screen, "two-done")

      assert_equal ["first ask", "slow steer"], said(server.requests[1])
      assert_nothing_is_left(screen, server, "three-done", ["first ask", "slow steer"])
      quit(screen)
    end
  end

  def test_esc_while_the_run_ends_gives_what_was_typed_back_to_the_box
    with_held(*answers("one-done", "two-done")) do |screen, server, folder|
      hold(folder, "settled")
      send_line(screen, "first ask")
      held(screen, folder, "settled")
      queue(screen, "second ask")
      screen.key(:esc)
      free(folder, "settled")
      input_shows(screen, "second ask")
      screen.wait_until("the run never ended") { screen.lines[-2].match?(/Done|extracted/) }

      assert_equal 1, server.requests.size
      screen.key(:enter)
      answered(screen, "two-done")
      assert_equal ["first ask", "second ask"], said(server.requests.last)
      quit(screen)
    end
  end

  def test_what_is_typed_while_a_stopped_run_ends_goes_back_to_the_box
    with_held(says("one-", "done", pause: 1.0), says("two-done")) do |screen, server, folder|
      hold(folder, "settled")
      send_line(screen, "first ask")
      requests(screen, server, 1)
      screen.key(:esc)
      held(screen, folder, "settled")
      # Esc gave back what was asked.
      input_shows(screen, "first ask")
      screen.key(:ctrl_c)
      queue(screen, "typed later")
      free(folder, "settled")
      input_shows(screen, "typed later")

      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  def test_a_shell_line_and_a_message_typed_while_the_run_ends_are_told_in_order
    with_held(*answers("one-done", "two-done", "three-done")) do |screen, server, folder|
      hold(folder, "settled")
      send_line(screen, "first ask")
      held(screen, folder, "settled")
      send_line(screen, "!echo shelled")
      screen.wait_until("the command never ran") { screen.lines.count { _1.include?("shelled") } >= 2 }
      commands_done(screen)
      queue(screen, "second ask")
      free(folder, "settled")
      requests(screen, server, 2)
      answered(screen, "two-done")

      told = said(server.requests[1])
      assert_equal 3, told.size, told.inspect
      assert_equal ["first ask", "second ask"], told.values_at(0, 2)
      assert_includes told[1], "shelled"
      assert_nothing_is_left(screen, server, "three-done", told)
      quit(screen)
    end
  end

  # A summary the provider will not make stops what waits, as a run does.
  def test_what_is_typed_after_a_summary_that_stopped_goes_back_to_the_box
    body = { type: "error", error: { type: "insufficient_quota", message: "no credit is left" } }
    refused = FakeLLM.raw(JSON.generate(body), status: 429)
    with_held(*answers("alpha-answer", "beta-answer"), refused,
              settings: { "compaction" => { "keepRecentTokens" => 5 } }) do |screen, server, folder|
      send_line(screen, "alpha question #{"word " * 20}")
      answered(screen, "alpha-answer")
      screen.wait_until("the first run never ended") { screen.lines[-2].match?(/Done|extracted/) }
      send_line(screen, "beta question")
      answered(screen, "beta-answer")
      screen.wait_until("the second run never ended") { screen.lines[-2].match?(/Done|extracted/) }
      hold(folder, "settled")
      send_line(screen, "/compact")
      held(screen, folder, "settled")
      queue(screen, "typed later")
      free(folder, "settled")
      input_shows(screen, "typed later")

      assert_equal 3, server.requests.size
      quit(screen)
    end
  end

  def test_compact_asked_while_the_run_ends_is_done_after_it
    with_held(*answers("alpha-answer", "beta-answer", "alpha in short", "gamma-answer"),
              settings: { "compaction" => { "keepRecentTokens" => 5 } }) do |screen, server, folder|
      send_line(screen, "alpha question #{"word " * 20}")
      answered(screen, "alpha-answer")
      screen.wait_until("the first run never ended") { screen.lines[-2].match?(/Done|extracted/) }
      hold(folder, "settled")
      send_line(screen, "beta question")
      held(screen, folder, "settled")
      send_line(screen, "/compact keep the names")
      screen.wait_for("will be summarized after this run", "/compact was not taken")
      free(folder, "settled")
      screen.wait_for("Summarized the conversation: about", "the summary was never made")

      assert_includes JSON.generate(server.requests[2].json.fetch("messages")), "Additional focus: keep the names"
      screen.wait_until("the run never ended") { screen.lines[-2].match?(/Done|extracted/) }
      send_line(screen, "gamma question")
      answered(screen, "gamma-answer")
      assert_includes JSON.generate(server.requests.last.json), "alpha in short"
      assert_equal 4, server.requests.size
      quit(screen)
    end
  end
end
