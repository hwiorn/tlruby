# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "support/fake_llm"
require "support/images"
require "support/pty_screen"
require "support/timing"

# The real tlruby in a terminal, talking to the fake model server.
module TUISession
  include TestImages
  include Timing

  MODEL = "claude-opus-5-5"

  # Yields the screen of tlruby in a new project folder named "project", the
  # server it talks to and the folder.
  def with_screen(*replies, args: [], env: {}, command: FakeLLM::EXE, home: nil, project: nil, first_run: false,
                  **terminal)
    Dir.mktmpdir("tlruby-tui") do |base|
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

  # Waits for the first frame.
  def ready(screen, message = "the screen never opened")
    screen.wait_until(message) { screen.alternate? && screen.output.include?("───") }
    screen
  end

  def ask(screen, text)
    screen.type(text)
    screen.key(:enter)
  end

  def answered(screen, text, within: PTYScreen::WITHIN)
    screen.wait_for(text, "answer never appeared on screen", within: within)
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
  rescue Errno::ESRCH
    false
  end

  # The process id a command of the model wrote to +path+.
  def command_started(path)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PTYScreen::WITHIN
    until File.exist?(path) && File.read(path).end_with?("\n")
      flunk "the command never started: #{path}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.005
    end
    Integer(File.read(path))
  end
end
