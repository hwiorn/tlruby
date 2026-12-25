# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# Commands that stand in for the ones that say whether the system asks for less
# motion, put before every other command on PATH.
module SystemMotion
  # What each command prints when the system asks for less motion, and when not.
  ANSWERS = { "gsettings" => %w[false true], "defaults" => %w[1 0] }.freeze

  # Yields a PATH on which both commands run +script+, a shell line that gets
  # the answer of "less" and of "as usual" as $LESS and $USUAL.
  def with_system_command(script)
    Dir.mktmpdir("tlruby-system") do |folder|
      ANSWERS.each do |name, (less, usual)|
        path = File.join(folder, name)
        File.write(path, "#!/bin/sh\nLESS=#{less}\nUSUAL=#{usual}\n#{script}\n")
        FileUtils.chmod(0o755, path)
      end
      yield "#{folder}:#{ENV.fetch("PATH")}"
    end
  end

  # Yields what a command is run with on a system that animates as usual and a
  # terminal with 24 bit colour.
  def with_moving_terminal(extra = {})
    with_system_command('echo "$USUAL"') do |path|
      yield({ "PATH" => path, "COLORTERM" => "truecolor", "SSH_CONNECTION" => nil, "SSH_CLIENT" => nil,
              "SSH_TTY" => nil, "NO_COLOR" => nil }.merge(extra))
    end
  end

  # The same where the system asks for less motion.
  def with_stilled_terminal
    with_system_command('echo "$LESS"') do |path|
      yield({ "PATH" => path, "COLORTERM" => "truecolor" })
    end
  end
end
