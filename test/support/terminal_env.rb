# frozen_string_literal: true

# The terminal a test says tlruby runs in, whatever terminal the tests
# themselves run in, and what was written to it of the title and the progress.
module TerminalEnv
  # A terminal that takes a title and is not known to take progress.
  PLAIN = %w[TERM_PROGRAM TERM_PROGRAM_VERSION WT_SESSION ConEmuANSI LC_TERMINAL LC_TERMINAL_VERSION VTE_VERSION
             TMUX STY ZELLIJ KITTY_WINDOW_ID].to_h { |name| [name, nil] }.freeze
  # Windows Terminal, which takes progress.
  WINDOWS = PLAIN.merge("WT_SESSION" => "4a1f").freeze

  WORKING = "\e]9;4;3\a"
  FAILED = "\e]9;4;2;100\a"
  CLEAR = "\e]9;4;0\a"
  SAVED = "\e[22;0t"
  TAKEN_BACK = "\e]0;\a\e[23;0t"

  def title(text) = "\e]0;#{text}\a"

  def progress(screen) = screen.output.scan(/\e\]9;4;[0-9;]*\a/)

  def titles(screen) = screen.output.scan(/\e\]0;([^\a]*)\a/).flatten

  def wait_for_progress(screen, last)
    screen.wait_until("the progress never became #{last.inspect}") { progress(screen).last == last }
  end

  def wait_for_title(screen, text)
    screen.wait_until("the title never became #{text.inspect}") { text === titles(screen).last }
  end
end
