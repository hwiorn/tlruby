# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# Whoever runs the tests has files, keys and a desktop of their own, and their
# environment says where. None of it is for a test. This takes it out of the
# environment of a test process before anything reads it, so that no program a
# test starts gets it either; a test sets what it needs itself. It is loaded by
# test/test_helper.rb, support/fake_llm.rb and support/pty_screen.rb, and so by
# script/proof.
module CleanEnvironment
  # What names a file, a server, a terminal or a desktop of the user's: all
  # that lib/ reads of the environment, and what the programs it runs read.
  NAMES = %w[
    CLAUDE_CONFIG_DIR PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR OPENAI_API
    GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM RIPGREP_CONFIG_PATH BASH_ENV ENV SSH_AUTH_SOCK SSH_AGENT_PID
    DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR WAYLAND_DISPLAY DISPLAY VISUAL EDITOR
    SSH_CONNECTION SSH_CLIENT SSH_TTY MOSH_CONNECTION WSL_DISTRO_NAME WSL_INTEROP WSLENV
    TERM TERM_PROGRAM TERM_PROGRAM_VERSION COLORTERM COLORFGBG NO_COLOR TMUX STY ZELLIJ KITTY_WINDOW_ID
    HERDR_ENV HERDR_PANE_ID WT_SESSION ConEmuANSI LC_TERMINAL LC_TERMINAL_VERSION VTE_VERSION LANGUAGE LC_ALL LC_CTYPE
  ].freeze
  # Keys, tokens and addresses of any service, the folders of XDG, and what
  # tlruby itself is told, but for what the tests tell each other.
  PATTERN = /(?:_API_KEY|_AUTH_TOKEN|_TOKEN|_SECRET|_PASSWORD|_BASE_URL)\z|\AXDG_\w+_HOME\z|
             \ATLRUBY_(?!TEST_|RATATUI_PATH\z)/x
  # The process that made the home folder and its path, for the processes it
  # starts: they are clean already and keep it.
  MARK = "TLRUBY_TEST_HOME"
  # Where mise installs programs, for the one test that runs the original Pi.
  # Only the program is looked up there.
  PROGRAMS = "TLRUBY_TEST_PROGRAMS"

  def self.theirs?(name) = NAMES.include?(name) || PATTERN.match?(name)

  # Takes what is the user's out of +environment+ and gives it +home+.
  def self.clean(environment, home)
    environment.delete_if { |name, _| theirs?(name) }
    environment["HOME"] = home
    # Not the user's language, and still UTF-8.
    environment["LANG"] = "C.UTF-8"
  end

  # A home of this run's own, which the process that made it takes away.
  def self.apply
    # The folder for temporary files is reached through a link on macOS, and
    # tlruby neither loads a plugin through one nor names a file by it.
    ENV["TMPDIR"] = File.realpath(Dir.tmpdir)
    owner, home = ENV[MARK].to_s.split(":", 2)
    unless home && home == ENV["HOME"]
      ENV[PROGRAMS] ||= File.join(ENV.fetch("MISE_DATA_DIR") { File.join(Dir.home, ".local/share/mise") }, "installs")
      owner = Process.pid.to_s
      home = Dir.mktmpdir("tlruby-test-home")
      ENV[MARK] = "#{owner}:#{home}"
    end
    clean(ENV, home)
    # What Bundler kept of the environment before this ran; the runs of a copy
    # of the project start from it.
    if defined?(Bundler::ORIGINAL_ENV)
      clean(Bundler::ORIGINAL_ENV, home)
      Bundler::ORIGINAL_ENV[PROGRAMS] = ENV.fetch(PROGRAMS)
    end
    remove_at_the_end(home) if owner == Process.pid.to_s
  end

  def self.remove_at_the_end(home)
    maker = Process.pid
    # Not by a fork of this process, which ends before it does.
    remove = -> { FileUtils.rm_rf(home) if Process.pid == maker }
    defined?(Minitest.after_run) ? Minitest.after_run(&remove) : at_exit(&remove)
  end
  private_class_method :remove_at_the_end

  apply
end
