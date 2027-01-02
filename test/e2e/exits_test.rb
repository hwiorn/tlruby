# frozen_string_literal: true

require "test_helper"
require "support/held_screen"

# Every way out of a run, with each thing that can wait in it: what waited is
# sent, or is back in the input box, and nothing is lost or sent twice. The run
# waits in a tool call that a hook holds.
class ExitsEndToEndTest < Minitest::Test
  include HeldScreen

  PASTED = (1..12).map { "pasted line #{_1}" }.join("\n").freeze
  MARKER = "[paste #1 +12 lines]"
  # What is put in the run to wait, and what stands for it on the screen.
  FEATURES = { steering: "queued steer", follow_up: "queued follow", shell: "from-shell", paste: MARKER }.freeze
  EXITS = %i[new resume fork rewind esc error end].freeze

  FEATURES.each_key do |feature|
    EXITS.each do |way|
      define_method("test_#{feature}_and_#{way}") { run_out(feature, way) }
    end
  end

  def run_out(feature, way)
    call = calls(["c1", "bash", { command: "true" }])
    replies = [*(way == :resume ? [says("earlier-done")] : []), call, *answers("after-one", "after-two", "after-three")]
    with_held(*replies) do |screen, server, folder, home|
      earlier(screen) if way == :resume
      start_run(screen, folder)
      put(screen, feature)
      leave(screen, way, folder, home)
      send("after_#{way}", screen, server, feature, home)
      quit(screen)
    end
  end

  # A session to go to, and a new one for the run.
  def earlier(screen)
    send_line(screen, "earlier ask")
    answered(screen, "earlier-done")
    run_over(screen)
    send_line(screen, "/new")
    screen.wait_for("New session started")
  end

  def start_run(screen, folder)
    hold(folder, "tool")
    send_line(screen, "long ask")
    held(screen, folder, "tool")
  end

  def put(screen, feature)
    case feature
    when :steering then queue(screen, FEATURES[feature])
    when :follow_up then queue(screen, FEATURES[feature], ALT_ENTER)
    when :shell
      send_line(screen, "!echo from-shell")
      screen.wait_until("the command never ran") { screen.lines.count { _1.include?("from-shell") } >= 2 }
      commands_done(screen)
    when :paste
      screen.type("\e[200~#{PASTED}\e[201~")
      input_shows(screen, MARKER)
      screen.key(:enter)
      waiting(screen, MARKER)
    end
  end

  def leave(screen, way, folder, home)
    case way
    when :new then send_line(screen, "/new")
    when :resume then choose(screen, "/resume", "Resume session", "\e[B")
    when :fork then choose(screen, "/fork", "Branch from turn")
    when :rewind then choose(screen, "/rewind", "Files on disk remain untouched.")
    when :esc then screen.key(:esc)
    when :error then forbid_writing(home) && free(folder, "tool")
    when :end then free(folder, "tool")
    end
  end

  def choose(screen, command, window, keys = "")
    send_line(screen, command)
    screen.wait_for(window)
    screen.type(keys) unless keys.empty?
    screen.key(:enter)
  end

  def forbid_writing(home) = saved(home).each_key { File.chmod(0o400, _1) }

  def allow_writing(home) = saved(home).each_key { File.chmod(0o600, _1) }

  # The box holds what waited, a shell line that ran holds nothing.
  def assert_back(screen, feature)
    return input_shows(screen, FEATURES[feature]) unless feature == :shell

    screen.wait_until("the box is not empty") { screen.input_lines.join.strip.empty? }
  end

  # What was run is in the session it ran in, once. The screen can say how a run
  # ended before that is written down, so the record is waited for.
  def assert_recorded(home, feature, mark = "long ask")
    return unless feature == :shell

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Patience.patient(PTYScreen::WITHIN)
    loop do
      records = saved(home).values.select { |lines| JSON.generate(lines).include?(mark) }
      runs = records.first.to_a.count { _1.dig("message", "role") == "bashExecution" }
      return assert_equal(1, runs, "the command is not in its session once") if
        runs.positive? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  def assert_switched(screen, server, feature, home, said_so)
    screen.wait_for(said_so)
    assert_back(screen, feature)
    assert_recorded(home, feature)
    assert_equal 0, server.requests.count { |one| said(one).join.include?("queued") }, "a queued message went out"
  end

  def after_new(screen, server, feature, home)
    assert_switched(screen, server, feature, home, "New session started")
    return if feature == :shell

    # What is back is sent as it was typed, a paste with all its lines.
    screen.key(:enter)
    answered(screen, "after-one")
    assert_equal [feature == :paste ? PASTED : FEATURES[feature]], said(server.requests.last)
  end

  def after_resume(screen, server, feature, home)
    assert_switched(screen, server, feature, home, "Resumed session")
  end

  # The box holds the message gone back to; what waited is in the history.
  def assert_in_history(screen, feature, said_so)
    screen.wait_for(said_so)
    input_shows(screen, "long ask")
    return if feature == :shell

    screen.wait_for("Draft kept in input history")
    screen.key(:ctrl_c)
    screen.type("\x12")
    screen.wait_for("Search history")
    screen.wait_for(FEATURES[feature])
    screen.key(:esc)
    # An Esc with a key right behind it would be read as that key with Alt.
    screen.wait_gone("Search history")
  end

  def after_fork(screen, _server, feature, home)
    assert_in_history(screen, feature, "Forked to new session")
    assert_recorded(home, feature)
  end

  def after_rewind(screen, _server, feature, home)
    assert_in_history(screen, feature, "Navigated to selected point")
    assert_recorded(home, feature)
  end

  def after_esc(screen, server, feature, home)
    if feature == :shell
      screen.wait_for("Operation aborted")
      # With nothing that waits, what was asked comes back to be changed.
      input_shows(screen, "long ask")
      screen.key(:ctrl_c)
      assert_equal 1, server.requests.size
    else
      # Esc ends the turn for what waits: that goes out at once.
      screen.wait_for("sending queued message")
      answered(screen, "after-one")
      assert_equal feature == :paste ? PASTED : FEATURES[feature], said(server.requests.last).last
    end
    assert_recorded(home, feature)
  end

  def after_error(screen, server, feature, home)
    screen.wait_for("cannot save the session", "the error was not shown")
    assert_back(screen, feature)
    assert_equal 1, server.requests.size, "a request went out though nothing can be saved"
    allow_writing(home)
    screen.key(:ctrl_c)
    send_line(screen, "go on")
    answered(screen, "after-one")

    assert_equal "go on", said(server.requests.last).last
    assert_recorded(home, feature)
    ids = saved(home).values.flatten.filter_map { _1["id"] }
    assert_equal ids.uniq, ids, "a record was written twice"
  end

  def after_end(screen, server, feature, home)
    answered(screen, "after-one")
    run_over(screen)
    if feature == :shell
      send_line(screen, "go on")
      answered(screen, "after-two")
    end
    told = said(server.requests.last).join("\n")
    # A command is told with its output, so it is counted by the line naming it.
    wanted = { paste: "pasted line 12", shell: "Ran `echo from-shell`" }.fetch(feature) { FEATURES[feature] }

    assert_equal 1, told.scan(wanted).size, told
    assert_recorded(home, feature)
  end
end
