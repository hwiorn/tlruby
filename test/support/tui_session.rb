# frozen_string_literal: true

require "fileutils"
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
    screen.wait_until("the command never ended") { screen.text.scan("♦ done").size >= count }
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
