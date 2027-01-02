# frozen_string_literal: true

require "test_helper"
require "support/tui_session"

class ImagePreviewTest < Minitest::Test
  include TUISession

  SSH = NO_CLIPBOARD.merge("SSH_CONNECTION" => "test", "TERM" => "xterm-kitty", "TERM_PROGRAM" => nil,
                           "KITTY_WINDOW_ID" => nil, "TMUX" => nil, "STY" => nil).freeze
  QUERY = "\e[?5522$p"
  END_SEQUENCE = "\e\\"
  MARKER = "[image #1]"
  PLACE = /\e_G[^;\e]*a=T\b/
  REMOVE = /\e_G[^;\e]*a=d\b/

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
    assert_predicate screen, :restored?
  end

  def request(screen)
    start = screen.output.bytesize
    screen.type("\x16")
    screen.wait_until("Ctrl+V did not check support", within: 2) { screen.output.byteslice(start..).include?(QUERY) }
    screen.type("\e[?5522;2$y")
    screen.wait_until("no correlated read") { screen.output.byteslice(start..).include?("\e]5522;") }
    read = screen.output.byteslice(start..)[/\e\]5522;([^;]+);([^\e]+)\e\\/, 0]
    assert_includes read, "type=read"
    assert_includes read.split(";").last.delete_suffix(END_SEQUENCE).unpack1("m0").split, "image/png"
    id = read[/id=([a-zA-Z0-9_+.-]+)/, 1]
    refute_nil id
    id
  end

  def packet(id, status, tail = "")
    "\e]5522;type=read:id=#{id}:status=#{status}#{tail}#{END_SEQUENCE}"
  end

  def data(id, bytes, type = "image/png")
    packet(id, "DATA", ":mime=#{[type].pack("m0")};#{[bytes].pack("m0")}")
  end

  def reply(id, picture)
    chunks = picture.bytes.each_slice(4096).map { |part| data(id, part.pack("C*")) }
    packet(id, "OK") + chunks.join + packet(id, "DONE")
  end

  def test_ssh_paste_previews_and_sends_the_prepared_image_once
    picture = png(60, 48, noise: true)
    ScreenFolder.make do |home|
      with_screen(env: SSH, home: home) do |screen, server|
        ready(screen)
        refute_includes screen.output, QUERY
        screen.type("look ")
        id = request(screen)
        reply(id, picture).scan(/.{1,113}/m).each { |part| screen.type(part) }
        input_shows(screen, "look #{MARKER}")
        screen.wait_until("no preview") { screen.output.match?(PLACE) }
        assert_equal 1, screen.output.scan(PLACE).size
        refute_includes screen.text, "5522;"
        screen.key(:enter)
        answered(screen, "ok")
        assert_match REMOVE, screen.output
        sent = server.requests.last.json.fetch("messages").last.fetch("content")
        encoded = [picture].pack("m0")
        assert_equal [encoded], sent.filter_map { _1.dig("source", "data") }
        saved = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].map { File.read(_1) }.join
        assert_equal 1, saved.scan(encoded).size
        refute_includes saved, "5522;"
        quit(screen)
      end
    end
  end

  def test_preview_support_does_not_change_clipboard_priority_or_attachment
    with_screen(env: SSH.merge("TERM" => "xterm-256color")) do |screen|
      ready(screen)
      screen.type(reply(request(screen), png(2, 4)))
      input_shows(screen, MARKER)
      refute_match PLACE, screen.output
      quit(screen)
    end
    ScreenFolder.make do |dir|
      file = File.join(dir, "test.png")
      File.binwrite(file, png(10, 10))
      script = "case $1 in\n--list-types) printf 'text/plain\\ntext/uri-list\\nimage/png\\n';;\n" \
               "*) cat '#{file}';;\nesac"
      env = clipboard_of(dir, "wl-paste" => script).merge("TERM" => "xterm-kitty")
      [nil, "forwarded"].each do |ssh|
        with_screen(env: env.merge("SSH_CONNECTION" => ssh)) do |screen|
          ready(screen)
          screen.type("\x16")
          input_shows(screen, MARKER)
          screen.wait_until("no local preview") { screen.output.match?(PLACE) }
          refute_includes screen.output, QUERY
          quit(screen)
        end
      end
    end
  end

  def test_preview_tracks_the_editor_marker_and_clears_on_leave
    with_screen(env: SSH) do |screen|
      ready(screen)
      screen.type(MARKER)
      input_shows(screen, MARKER)
      refute_match PLACE, screen.output
      screen.type(reply(request(screen), png(20, 12)))
      screen.wait_until("no preview") { screen.output.match?(PLACE) }
      screen.type("a")
      input_shows(screen, "#{MARKER}#{MARKER}a")
      assert_equal 1, screen.output.scan(PLACE).size
      assert_equal 1, screen.output.scan(QUERY).size
      screen.key(:backspace)
      screen.key(:backspace)
      screen.wait_until("preview left behind") { screen.output.match?(REMOVE) }
      screen.type("\x1f")
      screen.wait_until("undo did not restore preview") { screen.output.scan(PLACE).size == 2 }
      screen.resize(71, 27)
      screen.wait_until("resize did not relocate preview") { screen.output.scan(PLACE).size == 3 }
      quit(screen)
      assert_equal 3, screen.output.scan(REMOVE).size
    end
  end

  def test_cancelled_or_failed_reads_never_consume_the_next_key_or_attach_late_data
    with_screen(env: SSH) do |screen|
      ready(screen)
      screen.type("draft")
      first = request(screen)
      screen.type(packet(first, "EPERM"))
      screen.wait_for("Clipboard permission denied")
      second = request(screen)
      refute_equal first, second
      screen.type(packet(second, "OK") + "\e" + data(second, png(4, 4)) + packet(second, "DONE") + "z")
      input_shows(screen, "draftz")
      screen.type("\x16")
      screen.wait_for("Clipboard request timed out")
      screen.type("x")
      input_shows(screen, "draftzx")
      refute_match PLACE, screen.output
      quit(screen)
    end
  end

  def test_untrusted_clipboard_reports_cannot_change_the_draft_or_send_data
    with_screen(env: SSH) do |screen, server|
      ready(screen)
      screen.type("abc" + reply("stale", png(3, 3)) + "d")
      input_shows(screen, "abcd")
      id = request(screen)
      screen.type(reply("wrong", png(2, 2)) + packet(id, "OK") + data(id, "/tmp/a.png", "text/plain") +
                  packet(id, "DONE") + "e")
      input_shows(screen, "abcde")
      screen.wait_for("Invalid clipboard response")
      id = request(screen)
      screen.type(packet(id, "OK") + packet(id, "DATA", ":mime=aW1hZ2UvcG5n;#{'A' * 9000}") +
                  packet(id, "DONE") + "f")
      input_shows(screen, "abcdef")
      refute_match PLACE, screen.output
      assert_empty server.requests
      quit(screen)
    end
  end

  def test_suspend_ends_the_transfer_and_does_not_replay_a_late_reply
    with_screen(env: SSH, shell: PTYScreen::JOB_SHELL) do |screen|
      ready(screen)
      screen.type("draft")
      id = request(screen)
      screen.type(packet(id, "OK") + data(id, png(8, 8)))
      screen.key(:ctrl_z)
      screen.wait_for("STOPPED")
      screen.wait_until("settings not restored") { screen.settings.size == 2 }
      assert_equal screen.settings.first, screen.settings.last
      assert_equal 0, screen.keyboard_pushes
      screen.type("\r")
      screen.wait_until("no new terminal") { screen.alternate? && screen.keyboard_pushes == 1 }
      screen.type(packet(id, "DONE") + "z")
      input_shows(screen, "draftz")
      refute_match PLACE, screen.output
      quit(screen)
    end
  end

  def test_ssh_theme_replies_remain_separate_from_keys_and_clipboard_data
    terminal = PTYScreen::ANSWERS[:kitty].merge("11?" => "\e]11;rgb:00/00/00\a", "996n" => "\e[?997;1n")
    with_screen(env: SSH, terminal: terminal) do |screen|
      ready(screen)
      screen.wait_until("missing theme subscription", within: 2) { screen.output.include?("\e[?2031h") }
      screen.type("\e[?997;2nabc\e[200~hello\e[201~")
      screen.wait_until("theme consumed a key") { screen.input_lines == ["abchello"] }
      screen.type("\e[200~" + reply("stale", png(2, 2)) + "\e[201~z")
      input_shows(screen, "abchelloz")
      refute_includes screen.output, QUERY
      quit(screen)
      assert_includes screen.output, "\e[?2031l"
    end
  end

  def test_ssh_pastes_ignore_unsupported_silent_and_malformed_terminals
    with_screen(env: SSH) do |screen|
      ready(screen)
      screen.type("safe\x16")
      screen.wait_until("no capability query") { screen.output.include?(QUERY) }
      screen.type("\e[?5522;0$y")
      screen.wait_for("does not support clipboard images")
      refute_includes screen.output, "\e]5522;"
      id = request(screen)
      screen.type(packet(id, "OK") + "\e]5522;type=read:id=#{id}:status=DATA;aaaa")
      screen.wait_for("Invalid clipboard response")
      screen.type("z")
      input_shows(screen, "safez")
      refute_match PLACE, screen.output
      quit(screen)
    end
  end

  # A picture is among the cells of a frame, the marker in one that comes later.
  def above_marker(screen)
    screen.wait_until("no marker") { screen.row_of(MARKER) }
    screen.row_of(MARKER) - 4
  end

  def test_inline_image_protocols_preserve_cursor_and_clear_their_rectangle
    [[{ "TERM_PROGRAM" => "iTerm.app" }, :iterm], [{}, :sixel]].each do |extra, mode|
      env = SSH.merge("TERM" => "xterm-256color").merge(extra)
      terminal = PTYScreen::ANSWERS[:kitty].merge("c" => "\e[?62;4;22c")
      with_screen(env: env, terminal: terminal) do |screen|
        ready(screen)
        screen.type(reply(request(screen), png(16, 16)))
        input_shows(screen, MARKER)
        screen.wait_until("no #{mode} placement", within: 2) { screen.placements.size == 1 }
        assert_equal [[mode, 1, above_marker(screen)]], screen.placements
        input_row = screen.lines.rindex { |line| line.include?(MARKER) }
        screen.wait_until("the cursor left the input box") { screen.cursor == [MARKER.length, input_row] }
        screen.key(:backspace)
        screen.wait_until("stale picture") { screen.placements.empty? }
        quit(screen)
      end
    end
  end

  def test_a_question_or_menu_covers_the_preview_and_then_restores_it
    with_screen(env: SSH) do |screen|
      ready(screen)
      screen.type(reply(request(screen), png(64, 64, noise: true)))
      screen.wait_until("missing placement") { screen.placements.size == 1 }
      assert_equal [[:kitty, 1, above_marker(screen)]], screen.placements
      screen.type("\x0c")
      screen.wait_until("stale picker overlay", within: 2) { screen.placements.empty? }
      screen.key(:esc)
      screen.wait_until("preview not restored") { screen.placements.size == 1 }
      quit(screen)
      assert_empty screen.placements
    end
  end

  def test_regular_sixel_shows_the_picture_on_the_full_viewer
    terminal = PTYScreen::ANSWERS[:kitty].merge("c" => "\e[?62;4;22c")
    with_screen(env: SSH.merge("TERM" => "xterm-256color"), terminal: terminal,
                args: %w[--tui-mode regular --no-banner]) do |screen|
      screen.wait_until("no regular editor") { !screen.alternate? && screen.paste? && screen.text.include?("───") }
      screen.type(reply(request(screen), png(4, 4)))
      input_shows(screen, MARKER)
      screen.type("\e[5~")
      screen.wait_until("no history preview") { screen.alternate? && screen.placements.size == 1 }
      assert_equal [[:sixel, 1, above_marker(screen)]], screen.placements
      screen.key(:esc)
      screen.wait_until("history left graphics behind") { !screen.alternate? && screen.placements.empty? }
      quit(screen)
    end
  end

  def test_regular_ssh_uses_the_same_input_and_only_places_on_the_full_viewer
    with_screen(env: SSH, args: %w[--tui-mode regular --no-banner]) do |screen|
      screen.wait_until("no regular editor") { !screen.alternate? && screen.paste? && screen.text.include?("───") }
      screen.type(reply(request(screen), png(4, 4)))
      input_shows(screen, MARKER)
      assert_empty screen.placements
      assert_equal 0, screen.keyboard_pushes
      screen.type("\e[5~")
      screen.wait_until("no history preview") { screen.alternate? && screen.placements.size == 1 }
      screen.key(:esc)
      screen.wait_until("history left graphics behind") { !screen.alternate? && screen.placements.empty? }
      input_shows(screen, MARKER)
      assert_operator screen.output.index(REMOVE), :<, screen.output.index("\e[?1049l")
      quit(screen)
    end
  end

  def test_forwarded_clipboard_falls_back_to_files_then_text_not_remote_reports
    ScreenFolder.make do |dir|
      file = File.join(dir, "test.png")
      File.binwrite(file, png(3, 4))
      script = <<~SH
        case "$1:$2" in
          --list-types:) printf 'text/plain\\ntext/uri-list\\nimage/png\\n' ;;
          --type:image/png) exit 0 ;;
          --type:text/uri-list) if test -f '#{file}'; then echo 'file://#{file}'; fi ;;
          --type:text/plain) printf 'clipboard text' ;;
          *) exit 1 ;;
        esac
      SH
      env = clipboard_of(dir, "wl-paste" => script).merge("TERM" => "xterm-kitty", "SSH_CONNECTION" => "forwarded")
      with_screen(env: env) do |screen|
        ready(screen)
        screen.type("\x16")
        input_shows(screen, MARKER)
        File.delete(file)
        screen.type("\x16")
        input_shows(screen, "#{MARKER}clipboard text")
        refute_includes screen.output, QUERY
        quit(screen)
      end
    end
  end

  def test_a_silent_terminal_can_resume_after_an_unterminated_reply
    with_screen(env: SSH, terminal: :silent) do |screen|
      ready(screen)
      screen.type("safe")
      id = request(screen)
      screen.type(packet(id, "OK") + "\e]5522;type=read:id=#{id}:status=DATA;aaaa")
      screen.wait_for("Invalid clipboard response")
      screen.wait_for("Ctrl+G to resume typing", within: 1)
      screen.type("YQ==")
      screen.key(:ctrl_g)
      screen.wait_gone("Ctrl+G to resume typing")
      screen.type("z")
      input_shows(screen, "safez")
      assert_empty screen.placements
      quit(screen)
    end
  end
end
