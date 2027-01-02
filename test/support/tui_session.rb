# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "support/fake_llm"
require "support/images"
require_relative "patience"
require "support/pty_screen"
require "support/timing"

# The real tlruby in a terminal, talking to the fake model server.
module TUISession
  include TestImages
  include Timing

  MODEL = "claude-opus-5-5"
  # Longer than the quiet a permission question asks for before it takes a key.
  QUIET_PASSED = 0.7
  # Rows enough for the window to show any question whole.
  READING_ROWS = 400
  REASON = "Reason: this call can change something that the rules do not clear."
  SCOPE = "Scope: exactly this call; a longer grant covers no other arguments."
  CHOICES = ["Once", "This session", "Always", "No"].freeze

  # A terminal here, with no clipboard program in reach unless one is added.
  # macOS has its own in /usr/bin, so there the path is Ruby's folder and /bin.
  NO_CLIPBOARD = %w[SSH_CONNECTION SSH_CLIENT SSH_TTY MOSH_CONNECTION DISPLAY WAYLAND_DISPLAY WSL_DISTRO_NAME WSLENV]
                 .to_h { |name| [name, nil] }
                 .merge(RUBY_PLATFORM.include?("darwin") ? { "PATH" => "#{RbConfig::CONFIG.fetch("bindir")}:/bin" } : {})
                 .freeze

  # Yields the variables of a system whose clipboard program is a script of
  # +body+, in which TAKEN is a file for what it takes, and that file.
  def with_clipboard(body)
    Dir.mktmpdir("tlruby-clipboard") do |dir|
      taken = File.join(dir, "taken")
      script = body.gsub("TAKEN", taken)
      # macOS writes with pbcopy before it would ask wl-copy.
      yield clipboard_of(dir, "wl-copy" => script, "pbcopy" => script), taken
    end
  end

  # The variables of a Wayland system whose clipboard programs are the scripts
  # of +programs+, names and bodies, written into +dir+.
  def clipboard_of(dir, programs)
    # macOS reads with osascript first: one that fails sends it on to wl-paste.
    programs.merge("osascript" => "exit 1").each do |name, body|
      File.write(File.join(dir, name), "#!/bin/sh\n#{body}\n", perm: 0o755)
    end
    NO_CLIPBOARD.merge("WAYLAND_DISPLAY" => "test", "PATH" => "#{dir}:#{ENV.fetch("PATH")}")
  end

  # Yields the screen of tlruby in a new project folder named "project", the
  # server it talks to and the folder.
  def with_screen(*replies, args: [], env: {}, command: FakeLLM::EXE, home: nil, project: nil, first_run: false,
                  **terminal)
    ScreenFolder.make do |base|
      project ||= File.join(base, "project")
      own = home || File.join(base, "home")
      FileUtils.mkdir_p([project, own])
      FakeLLM.run(*(replies.empty? ? [says("ok")] : replies)) do |url, server|
        settings = { "TERM" => "xterm-256color", "VISUAL" => nil, "EDITOR" => nil }.merge(env)
        environment = FakeLLM.environment(url, own, settings, first_run: first_run)
        # A bash question names the folder its command runs in.
        @asked_folder = project
        PTYScreen.run([command, "--thinking", "high", *args], env: environment, chdir: project, **terminal) do |screen|
          yield screen, server, project
        end
      end
    end
  end

  def says(*pieces, pause: nil) = FakeLLM.reply(FakeLLM.text_events(*pieces), pause: pause)

  def calls(*calls, pause: nil) = FakeLLM.reply(FakeLLM.tool_events(*calls), pause: pause)

  # A long answer of numbered words, ten on a line, one chunk every +pause+.
  def long_answer(words, pause: nil, last: "the-end")
    pieces = (1..words).map { |number| "word#{number}#{(number % 10).zero? ? "\n" : " "}" }
    says(*pieces, "\n#{last}", pause: pause)
  end

  # Closes the window over the conversation or over a list, once the whole of
  # it is there: a list names Esc too, so the window is told by its corners.
  def close_window(screen)
    screen.wait_for("╰", "no window opened")
    screen.key(:esc)
    screen.wait_gone("╰")
  end

  # Presses Esc +times+ times, each once the one before it has shown: a program
  # that is behind reads keys sent together at once, and may lose one.
  def close_levels(screen, times)
    times.times do
      before = screen.text
      screen.key(:esc)
      screen.wait_until("Esc changed nothing") { screen.text != before }
    end
  end

  # Waits for the first frame.
  def ready(screen, message = "the screen never opened")
    screen.wait_until(message) { screen.alternate? && screen.output.include?("───") }
    screen
  end

  def ask(screen, text)
    screen.type(text)
    screen.key(:enter)
  end

  # Waits until +count+ commands on the screen have ended. Their output shows
  # while they run, and only one that has ended is told the model and lets the
  # next start.
  def commands_done(screen, count = 1)
    screen.wait_until("the command never ended") { screen.text.scan("◆ ran").size >= count }
  end

  # Waits for +text+ as words of their own, so that a short answer is not found
  # inside another word on the screen, such as "ok" in the name of the folder.
  def answered(screen, text, within: PTYScreen::WITHIN)
    wanted = text
    unless text.is_a?(Regexp)
      from = "(?<![[:alnum:]])" if text.match?(/\A[[:alnum:]]/)
      to = "(?![[:alnum:]])" if text.match?(/[[:alnum:]]\z/)
      wanted = Regexp.new("#{from}#{Regexp.escape(text)}#{to}")
    end
    screen.wait_for(wanted, "answer #{text.inspect} never appeared on screen", within: within)
  end

  def input_shows(screen, text, within: PTYScreen::WITHIN)
    screen.wait_until("#{text.inspect} never appeared in the input box", within: within) do
      screen.input_lines.join("\n").include?(text)
    end
  end

  # Types each character and returns how long each took to show in the input
  # box, in milliseconds.
  def keystrokes(screen, text, every: 0.05)
    typed = +""
    text.each_char.map do |character|
      typed << character
      screen.type(character)
      took = input_shows(screen, typed)
      sleep every
      took * 1000
    end
  end

  # Waits for the command to end and returns its status, then checks that the
  # shell got the terminal back.
  def left(screen)
    screen.wait_for("DONE", "tlruby never ended")
    assert screen.restored?, "the terminal was not restored: #{screen.state}\n#{screen.output[-600..].inspect}"
    screen.output[/EXIT (\d+)/, 1].to_i
  end

  # Whether any process of the group is left.
  def group_alive?(pid)
    Process.kill(0, -pid)
    true
  # macOS answers EPERM for a group of which only zombies are left.
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  # Allows once the call +operation+, as a user would: the command of a bash
  # call, or a call as +calls+ takes it, [id, tool, arguments]. The question has
  # to show exactly that call, for the ordinary reason, its program and the
  # folder of the session, and the keys go in only once the quiet period of the
  # window is over. A question longer than its window is read whole on a taller
  # screen, which gets its own size back before any key. It answers that one
  # question; any other stays unanswered.
  def allow_once(screen, operation)
    screen.wait_until("no permission question for #{operation.inspect}") { marked_choice(screen) == "No" }
    standing_still(screen)
    reading_whole(screen) { assert_asks_for(screen, operation, folder: @asked_folder || flunk("no folder to expect")) }
    asked = asked_rows(screen)
    sleep Patience.patient(QUIET_PASSED)
    3.times do
      before = marked_choice(screen)
      break if before == "Once"

      screen.type("\e[A")
      screen.wait_until("the choice never moved") { marked_choice(screen) && marked_choice(screen) != before }
    end
    assert_equal "Once", marked_choice(screen), "the choice is not on Once:\n#{screen.text}"
    assert_equal asked, asked_rows(screen), "the window changed before it was answered:\n#{screen.text}"
    screen.key(:enter)
    screen.wait_gone("Approve this call?")
  end

  # Waits until the window of the question is drawn: a frame arrives in pieces,
  # and between two of them the window may show a part of itself.
  def standing_still(screen)
    seen = since = nil
    screen.wait_until("the question never stood still") do
      rows = window_rows(screen)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      seen, since = rows, now if rows.nil? || rows != seen
      seen && now - since >= 0.15
    end
  end

  # Yields while the whole question is on the screen. Where the window shows
  # only a part, the terminal gets more rows and the same columns, so that no
  # line wraps differently, and then its size again with the same window.
  def reading_whole(screen)
    return yield unless clipped?(screen)

    cols, rows = terminal_size(screen)
    before = window_rows(screen)
    begin
      screen.resize(cols, READING_ROWS)
      screen.wait_until("the question never showed whole") { window_rows(screen) && !clipped?(screen) }
      yield
    ensure
      screen.resize(cols, rows)
      begin
        screen.wait_until("the question did not come back as it was") { window_rows(screen) == before }
      rescue Minitest::Assertion => error
        raise Minitest::Assertion, "#{error.message}\nbefore: #{before.inspect}\nafter: #{window_rows(screen).inspect}"
      end
    end
  end

  # The rows of the whole window of the question, without what shows beside
  # it, or nil when no whole window is drawn, or more than one title of it: a
  # quoted window is not told apart from the real one.
  def window_rows(screen)
    rows = screen.lines
    tops = rows.each_index.select { |at| rows[at].start_with?("── Approve this call? ") }
    return unless tops.size == 1

    top = tops.first
    # The panel ends at the input box's top rule (a full-width "─" line) or the end of the screen.
    below = rows.drop(top + 1)
    rules = below.each_index.select { |at| below[at].match?(/\A─+(?: ↓ more )?─*\z/) }
    return if rules.empty?

    # Second rule after top is the input box's top rule (first is the divider above choices).
    bottom = rules.size >= 2 ? rules[1] : below.size
    rows[top, bottom + 2]
  end

  # The rows of the window above the rule that stands over its choices.
  def asked_rows(screen) = window_rows(screen)&.drop(1)&.take_while { |row| !row.match?(/\A─+(?: ↓ more )?─*\z/) }

  # The rows of the window under its one rule, where its choices and keys stand,
  # without the borders. None where there is no one window with one rule, so that
  # what the call or the transcript says is never read as a choice.
  def choice_rows(screen)
    rows = window_rows(screen) or return []
    divider = rows.each_index.find { |at| at.positive? && rows[at].match?(/\A─+(?: ↓ more )?─*\z/) }
    return [] unless divider

    rows.drop(divider + 1).map(&:strip)
  end

  # The choices the window offers.
  def offered_choices(screen) = choice_rows(screen).filter_map { |row| choice_named(row.delete_prefix("→").lstrip) }

  # The choice its one marked row names, or nil when none or several are marked.
  def marked_choice(screen)
    marked = choice_rows(screen).grep(/\A→ /)
    choice_named(marked.first.delete_prefix("→ ")) if marked.size == 1
  end

  def choice_named(row) = CHOICES.find { |choice| row == choice || row.start_with?("#{choice}  ") }

  # Whether the window of the question holds rows it does not show.
  def clipped?(screen) = window_rows(screen)&.any? { |row| row.match?(/\A─.* [↑↓] more ─*\s*\z/) }

  # A PTY screen tells its size only through its grid.
  def terminal_size(screen)
    return screen.size if screen.respond_to?(:size)

    grid = screen.instance_variable_get(:@grid)
    [grid.cols, grid.rows]
  end

  # The question on the screen asks about +operation+, as +allow_once+ takes it,
  # and shows the whole of it, space for space. Only the inside of its window is
  # read: the screen behind it shows beside it. Where a row is wrapped, one space
  # may stand unseen; a call that would hide more there, or at the end of a line,
  # does not pass. With +folder+, what stands above the call has to be the reason,
  # the program of a bash call, that folder and the scope, and nothing else.
  def assert_asks_for(screen, operation, folder: nil)
    _, tool, arguments = operation.is_a?(String) ? [nil, "bash", { command: operation }] : operation
    given = arguments.map { |name, value| "#{name}: #{value.is_a?(String) ? value : JSON.generate(value)}" }
    given << exact_line(arguments) if tool == "bash"
    screen.wait_until("no one permission question") { window_rows(screen) }
    shown, wide = question_rows(screen)
    reason = wrapped(REASON, wide)
    from = shown.each_cons(reason.size).find_index(reason)
    assert from, "the question gives another reason:\n#{screen.text}"
    gap = shown.drop(from).index("")
    # The call stands between the line after the end of the scope and the line
    # above the choices, so a longer or another call does not pass for this one.
    assert gap && shown.take(from + gap).join(" ").end_with?("other arguments."), "no call shown:\n#{screen.text}"
    if folder
      above = lines_above_call(tool, arguments, folder).flat_map { |line| wrapped(line, wide) }
      assert_equal above, shown[from, gap], "the question names another program or folder:\n#{screen.text}"
    end
    expected = [tool, *given].join("\n").split("\n", -1).flat_map { |line| wrapped(line, wide) }
    assert_equal expected, shown.drop(from + gap + 1), "the question asks about another call:\n#{screen.text}"
  end

  # The line that writes the command of a bash call with no space left in it.
  def exact_line(arguments)
    command = arguments.transform_keys(&:to_s).fetch("command")
    "Exact command: #{JSON.generate(command).gsub(" ") { "\\u0020" }}"
  end

  # The lines a question for +tool+ starts with when the session is in +folder+.
  def lines_above_call(tool, arguments, folder)
    program = []
    if tool == "bash"
      command = arguments.transform_keys(&:to_s).fetch("command")
      program = ["Program: \"/bin/bash\"", "Argument: \"-c\"", "Argument: #{JSON.generate(command)}",
                 "Executable file: #{File.realpath("/bin/bash")}"]
    end
    [REASON, *program, "Working folder: #{File.realpath(folder)}", SCOPE]
  end

  # The rows of the question above its choices, without the margin and the
  # padding, and the columns their text is wrapped to. The window has to show
  # all of them and the four choices of an ordinary question.
  def question_rows(screen)
    rows = window_rows(screen)
    assert rows, "no one permission question:\n#{screen.text}"
    body = rows.drop(1).take_while { |row| !row.match?(/\A─+(?: ↓ more )?─*\z/) }
    rule = rows[1 + body.size]
    assert rule && rule.match?(/\A─+(?: ↓ more )?─*\z/) && !clipped?(screen), "the call is not all shown:\n#{screen.text}"
    assert_choices(rows.drop(body.size + 2), screen)
    wide = columns(rows.first).size - 4
    [body.map { |row| row.delete_prefix("  ").sub(/ +\z/, "") }, wide]
  end

  def assert_choices(below, screen)
    offered = below.take_while { |row| !row.match?(/\A─+\z/) }
                   .map { |row| row.sub("→", " ").strip }
    named = offered.filter_map { |row| choice_named(row) }
    assert_equal CHOICES, named, "the question offers other choices:\n#{screen.text}"
  end

  # +row+ as one entry a column: a wide character is followed by an empty one.
  def columns(row)
    row.grapheme_clusters.flat_map { |cluster| [cluster, *[""] * [Ratatui::Span.raw(cluster).width - 1, 0].max] }
  end

  # The rows that +line+ has to take in +wide+ columns: each as long as fits,
  # broken after a space where one is there. A space that does not fit its row
  # takes the first column of the next one, where it is not shown.
  def wrapped(line, wide)
    rest = line.grapheme_clusters
    rows = []
    loop do
      used = 0
      fits = rest.take_while { |cluster| (used += Ratatui::Span.raw(cluster).width) <= wide }.size
      break if fits == rest.size

      space = rest[fits] != " " && rest.take(fits).rindex(" ")
      row = rest.shift(space ? space + 1 : [fits, 1].max).join
      hidden = row[/ *\z/].size + rest.take_while { |cluster| cluster == " " }.size
      flunk "a wrapped row would hide spaces of #{line.inspect}" if hidden > 1

      rows << shown_row(row, rows)
    end
    flunk "the end of #{line.inspect} would hide a space" if rest.last == " "

    rows << shown_row(rest.join, rows)
  end

  # What shows of +row+ below the rows +above+ it.
  def shown_row(row, above) = (above.empty? ? row : row.sub(/\A +/, "")).sub(/ +\z/, "")

  # The process id a command of the model wrote to +path+.
  def command_started(path)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Patience.patient(PTYScreen::WITHIN)
    until File.exist?(path) && File.read(path).end_with?("\n")
      flunk "the command never started: #{path}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.005
    end
    Integer(File.read(path))
  end
end
