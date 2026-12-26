# frozen_string_literal: true

# The --ruby=PATH of bin/test and bin/check.
module ChosenRuby
  # With --ruby= among +arguments+, starts +script+ again under that Ruby with
  # the other arguments and its folder first in PATH: what is started as `ruby`
  # or `bundle`, or through a shebang, is then that one too.
  def self.start(script, arguments)
    chosen, others = arguments.partition { |argument| argument.start_with?("--ruby=") }
    return if chosen.empty?

    ruby = File.expand_path(chosen.last.delete_prefix("--ruby="))
    abort "bin/#{File.basename(script)}: no such Ruby: #{ruby}" unless File.file?(ruby) && File.executable?(ruby)
    path = [File.dirname(ruby), ENV.fetch("PATH", nil)].compact.join(File::PATH_SEPARATOR)
    exec({ "PATH" => path }, ruby, script, *others)
  end
end
