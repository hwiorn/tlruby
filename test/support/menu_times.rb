# frozen_string_literal: true

# Prints, as JSON, CPU milliseconds measured in a process of its own, without
# the runtime type check, whose cost is not the program's.
#
# keys: every key of typing and erasing command names in a list of 500 commands,
#   each with the rows that are then drawn.
# sessions FOLDER: listing every session of the folder into the resume list, and
#   the first 50 of them.

require "json"
require "tlruby/session/list"
require "tlruby/tui/commands"
require "tlruby/tui/completion"
require "tlruby/tui/editor"
require "tlruby/tui/pickers"

def cpu_milliseconds
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  yield
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end

def key_times
  commands = TLRuby::TUI::Commands.new { |text, _| raise text }
  words = %w[commit review deploy test config session model 요약 정리 검토]
  500.times do |number|
    commands.add("skill:#{words[number % 10]}-#{words[(number / 10) % 10]}-#{number}", source: :skill,
                                                                                     description: "설명 text " * 20) do
      nil
    end
  end
  completion = TLRuby::TUI::Completion.new(commands)
  editor = TLRuby::TUI::Editor.new
  key = lambda do
    completion.update(editor)
    completion.picker&.rows
  end
  ["/commit", "/요약", "/sk rev", "/4", "/e", "/zzz"].flat_map do |query|
    typed = query.each_char.map do |char|
      cpu_milliseconds do
        editor.type(char)
        key.call
      end
    end
    moved = Array.new(3) { cpu_milliseconds { completion.perform("tui.select.down", editor) && completion.picker.rows } }
    erased = query.each_char.map do
      cpu_milliseconds do
        editor.perform("tui.editor.deleteCharBackward")
        key.call
      end
    end
    typed + moved + erased
  end
end

def session_times(folder)
  now = Time.now
  fill = lambda do |count|
    list = TLRuby::Session::List.new(folder, cwd: "/work")
    picker = TLRuby::TUI::Pickers.sessions
    TLRuby::TUI::Pickers.load(picker, list, count || list.total, now: now)
    picker.rows
    picker.items.size
  end
  first = cpu_milliseconds { fill.call(50) }
  listed = 0
  all = cpu_milliseconds { listed = fill.call(nil) }
  { "first" => first, "all" => all, "listed" => listed }
end

mode, folder = ARGV
puts JSON.generate(mode == "keys" ? { "times" => key_times } : session_times(folder))
