# frozen_string_literal: true

require "test_helper"
require "tlruby/clipboard"
require "tlruby/agent/cancel"

# The programs are small shell scripts in a folder of their own, so that nothing
# of this machine's clipboard is touched. Ported cases: Pi's clipboard.test.ts,
# clipboard-command.test.ts, clipboard-image.test.ts and
# clipboard-paste-file-paths.test.ts at 9d2e941.
class ClipboardTest < Minitest::Test
  Clipboard = TLRuby::Clipboard

  WAYLAND = { "WAYLAND_DISPLAY" => "wayland-0" }.freeze
  X11 = { "DISPLAY" => ":0" }.freeze
  BOTH = WAYLAND.merge(X11).freeze

  def setup
    @folder = Dir.mktmpdir
    @programs = []
  end

  def teardown
    FileUtils.remove_entry(@folder)
  end

  def program(name, body)
    @programs << name
    File.write(file(name), "#!/bin/sh\n#{body}\n", perm: 0o755)
  end

  def file(name) = File.join(@folder, name)

  def said(name) = File.binread(file(name))

  def clipboard(env, platform: "x86_64-linux", **limits)
    which = ->(name) { file(name) if @programs.include?(name) }
    Clipboard.new(env: env.merge("PATH" => "/usr/bin:/bin"), platform: platform, which: which, **limits)
  end

  # A wl-paste that offers +types+ and hands out the file of each.
  def wayland(types)
    types.each { |type, data| File.binwrite(file(type.tr("/;=", "___")), data) }
    program("wl-paste", <<~SH)
      echo "$@" >> #{file("asked")}
      if [ "$1" = --list-types ]; then printf '%s\\n' #{types.keys.map { |type| "'#{type}'" }.join(" ")}; exit 0; fi
      /bin/cat "#{@folder}/$(echo "$2" | /usr/bin/tr '/;=' '___')"
    SH
  end

  def test_wayland_reads_an_image_before_files_and_text
    wayland("text/plain" => "words", "text/uri-list" => "file:///a.png\n", "image/png" => "\x89PNG\x00\n".b)
    read = clipboard(WAYLAND).read

    assert_instance_of Clipboard::Picture, read
    assert_equal ["\x89PNG\x00\n".b, "image/png"], [read.data, read.mime_type]
    assert_equal "--list-types\n--type image/png --no-newline\n", said("asked")
  end

  def test_the_supported_type_is_asked_for_first_and_any_image_otherwise
    wayland("image/bmp" => "bmp", "image/webp" => "webp")

    assert_equal "image/webp", clipboard(WAYLAND).read.mime_type

    wayland("image/tiff" => "tiff")

    assert_equal "image/tiff", clipboard(WAYLAND).read.mime_type
  end

  def test_wayland_reads_files_before_text
    wayland("text/plain" => "a.txt",
            "text/uri-list" => "# comment\r\nfile:///w/a%20b.txt\r\nfile://localhost/w/c\r\n")
    read = clipboard(WAYLAND).read

    assert_instance_of Clipboard::Files, read
    assert_equal ["/w/a b.txt", "/w/c"], read.paths
  end

  def test_links_that_are_not_files_are_text
    wayland("text/uri-list" => "https://example.com\n", "text/plain;charset=utf-8" => "https://example.com")

    assert_equal "https://example.com", clipboard(WAYLAND).read.text
  end

  def test_text_is_read_as_utf8_and_invalid_bytes_are_replaced
    wayland("UTF8_STRING" => "한글\xFF".b)

    assert_equal "한글\uFFFD", clipboard(WAYLAND).read.text
  end

  def test_an_empty_wayland_clipboard_does_not_fall_back_to_x11
    program("wl-paste", "echo 'Nothing is copied' >&2; exit 1")
    program("xclip", "echo > #{file("xclip-ran")}")
    read = clipboard(BOTH).read

    assert_equal "The clipboard is empty", read.reason
    refute_path_exists file("xclip-ran")
  end

  def test_a_broken_wayland_falls_back_to_x11
    program("wl-paste", "echo 'Failed to connect to a Wayland server' >&2; exit 1")
    program("xclip", "if [ \"$4\" = TARGETS ]; then echo UTF8_STRING; else printf from-x11; fi")

    assert_equal "from-x11", clipboard(BOTH).read.text
  end

  def test_a_failing_program_gives_its_english_reason
    program("wl-paste", "echo 'Failed to connect to a Wayland server' >&2; exit 1")

    assert_equal "wl-paste failed (exit status 1): Failed to connect to a Wayland server",
                 clipboard(WAYLAND).read.reason
  end

  def test_a_reason_that_is_not_plain_english_is_left_out
    program("wl-paste", "printf '\\033[31m연결할 수 없음\\n' >&2; exit 2")

    assert_equal "wl-paste failed (exit status 2)", clipboard(WAYLAND).read.reason
  end

  def test_a_clipboard_that_changes_between_two_reads_says_so
    program("wl-paste", "if [ \"$1\" = --list-types ]; then echo image/png; " \
                        "else echo 'No suitable type of content copied' >&2; exit 1; fi")

    assert_equal "The clipboard changed while it was read. Paste again.", clipboard(WAYLAND).read.reason
  end

  def test_xclip_reads_the_offered_types_only
    program("xclip", "echo \"$@\" >> #{file("asked")}; " \
                     "if [ \"$4\" = TARGETS ]; then printf 'TARGETS\\nimage/jpeg\\n'; else printf jpeg; fi")
    read = clipboard(X11).read

    assert_equal ["jpeg", "image/jpeg"], [read.data, read.mime_type]
    assert_equal "-selection clipboard -t TARGETS -o\n-selection clipboard -t image/jpeg -o\n", said("asked")
  end

  def test_an_empty_x11_clipboard_says_so
    program("xclip", "echo 'Error: target TARGETS not available' >&2; exit 1")

    assert_equal "The clipboard is empty", clipboard(X11).read.reason
  end

  def test_xsel_reads_text_only_and_says_what_images_need
    program("xsel", "echo \"$@\" > #{file("asked")}; printf words")

    assert_equal "words", clipboard(X11).read.text
    assert_equal "--clipboard --output\n", said("asked")
    program("xsel", "exit 0")

    assert_equal "The clipboard holds no text. Install xclip to paste images.", clipboard(X11).read.reason
  end

  def test_the_reason_without_a_program_fits_the_system
    assert_equal "Cannot read the clipboard: install wl-clipboard (wl-paste).", clipboard(WAYLAND).read.reason
    assert_equal "Cannot read the clipboard: install xclip or xsel.", clipboard(X11).read.reason
    assert_equal "Cannot read the clipboard: no display was found. Paste with your terminal's paste key.",
                 clipboard({}).read.reason
    assert_equal "Cannot read the clipboard over SSH. Paste with your terminal's paste key.",
                 clipboard({ "SSH_CONNECTION" => "1 2 3 4" }).read.reason
  end

  def test_over_ssh_the_clipboard_of_the_far_system_is_not_read
    program("osascript", "echo > #{file("ran")}")
    program("pbpaste", "printf far")
    read = clipboard({ "SSH_TTY" => "/dev/pts/1" }, platform: "arm64-darwin25").read

    assert_match(/over SSH/, read.reason)
    refute_path_exists file("ran")
  end

  def test_a_program_is_run_without_a_terminal_and_without_a_shell
    program("xsel", "read -r stat < /proc/$$/stat; echo \"$$ $stat\" > #{file("stat")}; printf x")
    clipboard(X11).read
    pid, stat = said("stat").split(" ", 2)

    assert_equal pid, stat.split(") ").last.split.fetch(3), "the program is not the leader of its own session"
  end

  def test_output_over_the_size_limit_ends_the_program
    program("xsel", "echo $$ > #{file("pid")}; while :; do echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; done")
    read = clipboard(X11, bytes: 1_000_000).read

    assert_equal "xsel gave more than 1000000 bytes", read.reason
    assert_ended said("pid").to_i
  end

  def test_a_program_that_hangs_is_killed_with_what_it_started
    program("xsel", "/bin/sleep 30 & echo $! > #{file("child")}; echo $$ > #{file("pid")}; wait")
    read = clipboard(X11, seconds: 0.3).read

    assert_equal "xsel gave no answer in 0.3 seconds", read.reason
    assert_ended said("pid").to_i
    assert_ended said("child").to_i
  end

  def test_a_read_can_be_cancelled
    program("xsel", "echo $$ > #{file("pid")}; exec /bin/sleep 30")
    cancel = TLRuby::Agent::Cancel.new
    stopper = Thread.new do
      sleep 0.05 until File.size?(file("pid"))
      cancel.abort!
    end

    assert_nil clipboard(X11).read(signal: cancel)
    stopper.join
    assert_ended said("pid").to_i
  end

  def test_macos_reads_an_image_through_a_file
    program("osascript", "if [ \"$2\" = 'clipboard info' ]; then echo '«class PNGf», 9, «class utf8», 3'; " \
                         "else for last; do :; done; printf png-bytes > \"$last\"; fi")
    program("pbpaste", "printf words")
    read = clipboard({}, platform: "arm64-darwin25").read

    assert_equal ["png-bytes", "image/png"], [read.data, read.mime_type]
  end

  def test_macos_takes_a_copied_file_before_its_icon
    program("osascript", "if [ \"$2\" = 'clipboard info' ]; then echo '«class furl», 9, «class PNGf», 9'; " \
                         "else echo /Users/a/shot.png; fi")
    program("pbpaste", "printf words")

    assert_equal ["/Users/a/shot.png"], clipboard({}, platform: "arm64-darwin25").read.paths
  end

  def test_macos_reads_text_with_pbpaste_in_utf8
    program("osascript", "echo '«class utf8», 6'")
    program("pbpaste", "printf '%s' \"$LC_CTYPE\"")

    assert_equal "UTF-8", clipboard({}, platform: "arm64-darwin25").read.text
    program("pbpaste", "exit 0")

    assert_equal "The clipboard is empty", clipboard({}, platform: "arm64-darwin25").read.reason
  end

  def test_wsl_reads_the_windows_clipboard_in_one_run
    program("powershell.exe", "echo run >> #{file("runs")}; printf 'image\\r\\n#{["png"].pack("m0")}\\r\\n'")
    program("wl-paste", "echo > #{file("wl-ran")}")
    read = clipboard(WAYLAND.merge("WSL_DISTRO_NAME" => "Ubuntu")).read

    assert_equal ["png", "image/png"], [read.data, read.mime_type]
    assert_equal "run\n", said("runs")
    refute_path_exists file("wl-ran")
  end

  def test_wsl_turns_windows_paths_into_its_own
    program("powershell.exe", "printf 'files\\r\\nC:\\\\a.png\\r\\n'")
    program("wslpath", "printf '/mnt/c/a.png\\n'")

    assert_equal ["/mnt/c/a.png"], clipboard({ "WSL_DISTRO_NAME" => "Ubuntu" }).read.paths
  end

  def test_wsl_reads_text_and_an_empty_clipboard
    program("powershell.exe", "printf 'text\\r\\n#{["한글\r\nb"].pack("m0")}\\r\\n'")
    env = { "WSL_DISTRO_NAME" => "Ubuntu" }

    assert_equal "한글\r\nb", clipboard(env).read.text
    program("powershell.exe", "echo empty")

    assert_equal "The clipboard is empty", clipboard(env).read.reason
  end

  def test_wl_copy_that_stays_to_serve_the_clipboard_is_not_waited_for
    program("wl-copy", "echo \"$@\" > #{file("asked")}; /bin/cat > #{file("copied")}; " \
                       "/bin/sleep #{patient(3)} & echo $! > #{file("server")}")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    written = clipboard(WAYLAND).write("copy 한글")

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, patient(2)
    assert_equal [nil, nil, nil], [written.failure, written.sequence, written.note]
    assert_equal "copy 한글".b, said("copied")
    assert_equal "--type text/plain\n", said("asked")
    server = said("server").to_i

    assert_equal 1, Process.kill(0, server), "the program that serves the clipboard was ended"
    Process.kill(:KILL, server)
  end

  def test_a_large_text_is_written_whole
    program("wl-copy", "/bin/cat > #{file("copied")}")
    text = "a" * 10_000_000

    assert_nil clipboard(WAYLAND).write(text).failure
    assert_equal text.bytesize, File.size(file("copied"))
  end

  def test_a_failing_copy_program_tries_the_next
    program("wl-copy", "exit 1")
    program("xclip", "echo \"$@\" > #{file("asked")}; /bin/cat > /dev/null")

    assert_nil clipboard(BOTH).write("x").failure
    assert_equal "-selection clipboard\n", said("asked")
  end

  def test_xsel_and_pbcopy_write_the_clipboard
    program("xsel", "echo \"$@\" > #{file("asked")}; /bin/cat > /dev/null")

    assert_nil clipboard(X11).write("x").failure
    assert_equal "--clipboard --input\n", said("asked")
    program("pbcopy", "printf '%s ' \"$LC_CTYPE\" > #{file("mac")}; /bin/cat >> #{file("mac")}")

    assert_nil clipboard({}, platform: "arm64-darwin25").write("x").failure
    assert_equal "UTF-8 x", said("mac")
  end

  def test_wsl_copies_through_powershell_with_the_text_encoded
    program("powershell.exe", "/bin/cat > #{file("copied")}")

    assert_nil clipboard({ "WSL_DISTRO_NAME" => "Ubuntu" }).write("한글").failure
    assert_equal ["한글"].pack("m0"), said("copied")
  end

  def test_without_a_program_the_terminal_is_asked_and_the_user_is_told
    written = clipboard(X11).write("hi 한")

    assert_equal "\e]52;c;#{["hi 한"].pack("m0")}\a", written.sequence
    assert_equal "No clipboard program was found, so the text was sent through the terminal (OSC 52), " \
                 "which not every terminal accepts. Install wl-clipboard or xclip.", written.note
    assert_nil written.failure
  end

  def test_over_ssh_the_terminal_is_asked_and_so_is_a_forwarded_display
    env = { "SSH_CONNECTION" => "1 2 3 4" }

    assert_equal "\e]52;c;eA==\a", clipboard(env).write("x").sequence
    assert_nil clipboard(env).write("x").note
    program("xclip", "/bin/cat > #{file("copied")}")
    written = clipboard(env.merge(X11)).write("x")

    assert_equal "\e]52;c;eA==\a", written.sequence
    assert_equal "x", said("copied")
  end

  def test_a_text_too_large_for_the_terminal_fails_with_a_reason
    written = clipboard({}).write("a" * 75_001)

    assert_nil written.sequence
    assert_equal "Clipboard unavailable: the text is too large for the terminal (OSC 52)", written.failure
    assert_nil clipboard({}).write("a" * 75_000).failure
  end

  def test_a_copy_program_that_hangs_gives_its_reason
    program("xclip", "exec /bin/sleep 30")
    written = clipboard(X11, seconds: 0.3).write("x")

    assert_equal "Clipboard unavailable: xclip gave no answer in 0.3 seconds", written.failure
    assert_nil written.sequence
  end

  def test_a_program_that_does_not_read_its_input_does_not_block
    program("xclip", "exit 0")

    assert_nil clipboard(X11).write("a" * 5_000_000).failure
  end

  def test_a_write_can_be_cancelled
    program("xclip", "echo $$ > #{file("pid")}; exec /bin/sleep 30")
    cancel = TLRuby::Agent::Cancel.new
    stopper = Thread.new do
      sleep 0.05 until File.size?(file("pid"))
      cancel.abort!
    end

    assert_nil clipboard(X11).write("x", signal: cancel)
    stopper.join
    assert_ended said("pid").to_i
  end

  def test_programs_are_looked_for_in_absolute_folders_only
    program("xsel", "printf found")
    Dir.chdir(@folder) do
      relative = Clipboard.new(env: X11.merge("PATH" => ".:"), platform: "x86_64-linux")

      assert_equal "Cannot read the clipboard: install xclip or xsel.", relative.read.reason
    end
    absolute = Clipboard.new(env: X11.merge("PATH" => @folder), platform: "x86_64-linux")

    assert_equal "found", absolute.read.text
  end

  private

  def assert_ended(pid)
    refute_equal 0, pid
    100.times do
      Process.kill(0, pid)
      # A zombie still answers to a signal until its parent reaps it.
      break if File.read("/proc/#{pid}/stat").split(") ").last.start_with?("Z")

      sleep 0.01
    end
    state = File.read("/proc/#{pid}/stat").split(") ").last[0]

    assert_equal "Z", state, "process #{pid} is still running"
  rescue Errno::ESRCH, Errno::ENOENT
    pass
  end
end
