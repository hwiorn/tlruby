# frozen_string_literal: true

# How long the screen is stopped by one large paste: the paste, the next frame
# of the input box and the send, on CPU time. Prints the times as JSON.
require "json"
require "support/timing"
require "tlruby/tui/editor"

include Timing # rubocop:disable Style/MixinUsage

size = Integer(ARGV.fetch(0, "1048576"))
text = "#{"a line of a long paste, 한글 too\r\n" * (size / 39)}end"
paste = []
send_off = []
20.times do
  editor = TLRuby::TUI::Editor.new
  paste << timed(Process::CLOCK_PROCESS_CPUTIME_ID) do
    editor.insert_paste(text)
    editor.window(8)
  end
  send_off << timed(Process::CLOCK_PROCESS_CPUTIME_ID) do
    TLRuby::TUI::Paste.message(editor, editor.submit)
  end
end
puts JSON.generate(times: paste, send_off: send_off, bytes: text.bytesize)
