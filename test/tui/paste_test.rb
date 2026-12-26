# frozen_string_literal: true

require "test_helper"
require "async"
require "tlruby/clipboard"
require "tlruby/models"
require "tlruby/tui/editor"
require "support/images"
require "support/timing"

# Expected values of the text markers follow Pi's editor tests
# (packages/tui/test/editor.test.ts at 9d2e941).
class PasteTest < Minitest::Test
  include TLRuby::TUI

  Clipboard = TLRuby::Clipboard

  include Timing

  LONG = (1..11).map { |number| "line #{number}" }.join("\n")

  def setup
    @history = TLRuby::TUI::History.new
    @editor = Editor.new(history: @history)
  end

  def press(*actions) = actions.each { |action| @editor.perform("tui.editor.#{action}") }

  def type(text) = text.each_char { |character| @editor.type(character) }

  def texts(marked = @editor.text) = Paste.message(@editor, marked).grep(TLRuby::LLM::Text).map(&:text)

  def images(marked = @editor.text) = Paste.message(@editor, marked).grep(TLRuby::LLM::Image)

  def rows(width = 80)
    @editor.resize(width)
    @editor.window(20)
  end

  def take(data, type = "image/png")
    Paste.put(@editor, Paste.take(Clipboard::Picture.new(data, type)))
  end

  # ledger: REQ-TUI-8 "긴 글을 접어서 붙여넣는다"
  def test_a_long_paste_is_shown_as_a_marker_and_sent_in_full
    type("see ")
    @editor.insert_paste(LONG)

    assert_equal "see [paste #1 +11 lines]", @editor.shown
    assert_equal ["see [paste #1 +11 lines]"], rows.first
    assert_equal "see #{LONG}", @editor.expanded
    sent = @editor.submit

    assert_equal ["see #{LONG}"], texts(sent)
    assert_predicate @editor, :empty?
  end

  # ledger: REQ-TUI-8 "10줄"
  def test_ten_lines_stay_as_they_are
    ten = (["a"] * 10).join("\n")
    @editor.insert_paste(ten)

    assert_equal ten, @editor.text
    assert_equal ten, @editor.shown
  end

  # ledger: REQ-TUI-8 "11줄"
  def test_eleven_lines_are_folded
    @editor.insert_paste((["a"] * 11).join("\n"))

    assert_equal "[paste #1 +11 lines]", @editor.shown
    assert_equal 1, @editor.text.length
  end

  # ledger: REQ-TUI-8 "1,000자"
  def test_a_thousand_characters_stay_as_they_are
    @editor.insert_paste("가" * 1000)

    assert_equal "가" * 1000, @editor.text
  end

  # ledger: REQ-TUI-8 "1,001자"
  def test_a_thousand_and_one_characters_are_folded
    @editor.insert_paste("가" * 1001)

    assert_equal "[paste #1 1001 chars]", @editor.shown
    assert_equal "가" * 1001, @editor.expanded
  end

  # ledger: REQ-TUI-8 "표식을 지운 뒤 되돌리기"
  def test_a_deleted_marker_comes_back_with_its_content
    @editor.insert_paste(LONG)
    press("deleteCharBackward")

    assert_predicate @editor, :empty?
    assert_equal [""], texts
    press("undo")

    assert_equal "[paste #1 +11 lines]", @editor.shown
    assert_equal [LONG], texts
  end

  # ledger: REQ-TUI-8 "붙여넣기 두 번"
  def test_two_pastes_are_numbered_and_renumbered_as_in_pi
    second = "b" * 1001
    @editor.insert_paste(LONG)
    type(" ")
    @editor.insert_paste(second)

    assert_equal "[paste #1 +11 lines] [paste #2 1001 chars]", @editor.shown
    assert_equal "#{LONG} #{second}", @editor.expanded
    press("cursorLineStart", "deleteCharForward")

    assert_equal " [paste #1 1001 chars]", @editor.shown
    assert_equal " #{second}", @editor.expanded
    press("undo")

    assert_equal "[paste #1 +11 lines] [paste #2 1001 chars]", @editor.shown
  end

  # ledger: REQ-TUI-8 "클립보드 명령이 없음"
  def test_without_a_clipboard_program_the_terminal_paste_still_works
    clipboard = Clipboard.new(env: { "DISPLAY" => ":0" }, platform: "x86_64-linux", which: ->(_) {})
    taken = Paste.take(clipboard.read)

    assert_empty taken.pieces
    assert_equal [["Cannot read the clipboard: install xclip or xsel.", :error]], taken.notices
    Paste.put(@editor, taken)
    @editor.insert_paste(LONG)

    assert_equal [LONG], texts
  end

  # ledger: REQ-TUI-8 "제어 문자가 든 글"
  def test_control_characters_are_removed_and_the_end_marker_is_only_text
    @editor.insert_paste("a\e[201~b\a\u0000c\r\nd\te\u009bf")

    assert_equal "abc\nd    ef", @editor.text
  end

  def test_control_characters_are_removed_from_a_folded_paste_too
    @editor.insert_paste("\e]0;title\adone\r\n" * 11)

    assert_equal "done\n" * 11, @editor.expanded
  end

  def test_ctrl_keys_inside_a_paste_become_their_characters_as_in_pi
    @editor.insert_paste("x\e[106;5uy")

    assert_equal "x\ny", @editor.text
  end

  def test_a_character_of_the_markers_from_outside_is_removed
    @editor.insert_paste(LONG)
    mark = @editor.text
    @editor.insert_paste("a#{mark}b")
    @editor.type(mark)

    assert_equal "#{mark}ab", @editor.text
  end

  # ledger: REQ-TUI-8 "표식과 똑같이 생긴 글을 직접 입력"
  def test_a_marker_typed_by_hand_is_only_text
    @editor.insert_paste("줄\n" * 11)
    lookalike = "[paste #1 +12 lines]"
    type(" #{lookalike}")

    assert_equal ["#{lookalike} #{lookalike}"], rows.first, "typed text was replaced by the paste"
    assert_equal "#{"줄\n" * 11} #{lookalike}", @editor.expanded, "typed text was replaced by the paste"
    press("deleteCharBackward")

    assert_equal "#{lookalike} #{lookalike.chop}", @editor.shown
  end

  def test_one_undo_takes_back_a_whole_paste
    type("ab")
    @editor.insert_paste(LONG)
    press("undo")

    assert_equal "ab", @editor.text
    Paste.put(@editor, Paste::Taken.new(["one", "two"]))
    press("undo")

    assert_equal "ab", @editor.text
  end

  def test_the_cursor_takes_a_marker_as_one_character
    type("A")
    @editor.insert_paste(LONG)
    type("B")
    press("cursorLineStart", "cursorRight", "cursorRight")

    assert_equal [0, 2], @editor.cursor
    assert_equal [["A[paste #1 +11 lines]B"], [21, 0]], rows
    press("cursorLeft")

    assert_equal [0, 1], @editor.cursor
  end

  def test_word_keys_stop_at_each_marker
    type("see.")
    @editor.insert_paste(LONG)
    @editor.insert_paste(LONG)
    press("deleteWordBackward")

    assert_equal "see.[paste #1 +11 lines]", @editor.shown
    press("cursorWordLeft")

    assert_equal [0, 4], @editor.cursor
    press("cursorWordRight")

    assert_equal [0, 5], @editor.cursor
  end

  def test_a_killed_marker_is_yanked_back_with_its_content
    @editor.insert_paste(LONG)
    press("deleteToLineStart")
    type("x")
    press("yank")

    assert_equal "x#{LONG}", @editor.expanded
  end

  def test_history_brings_back_the_marker_and_its_content
    @editor.insert_paste(LONG)
    sent = @editor.submit
    @history.add(sent)
    press("cursorUp")

    assert_equal "[paste #1 +11 lines]", @editor.shown
    assert_equal [LONG], texts
  end

  def test_a_marker_wraps_as_one_unit_and_is_cut_in_a_narrow_box
    type("ab ")
    @editor.insert_paste(LONG)

    assert_equal ["ab ", "[paste #1 +11 lines]"], rows(22).first
    assert_equal ["[paste #]"], rows(10).first.drop(1)
  end

  def test_an_external_editor_gets_pasted_texts_in_full_and_images_by_name
    type("[image #1] ")
    take(TestImages.png(4, 4))
    type(" ")
    @editor.insert_paste(LONG)
    exported = @editor.exported

    assert_equal "[image #1] [image #1] #{LONG}", exported
    @editor.import("#{exported}\nmore")

    assert_equal "[image #1] [image #1] #{LONG}\nmore", @editor.shown
    assert_equal 1, images.size
    assert_equal 1, @editor.text.scan(Editor::MARKS).size
  end

  def test_an_external_editor_keeps_each_image_where_its_own_name_was
    first = TestImages.png(4, 4)
    take(first)
    press("cursorLineStart")
    take(TestImages.png(6, 6))
    press("cursorLineEnd")
    type(" [image #1]")

    assert_equal "[image #2][image #1] [image #1]", @editor.exported
    @editor.import(@editor.exported)

    assert_equal 2, @editor.text.scan(Editor::MARKS).size
    assert_equal [1, 1], @editor.text.split.first.chars.map { |mark| mark.match?(Editor::MARKS) ? 1 : 0 }
    assert_equal "[image #2][image #1] [image #1]", @editor.shown
  end

  # ledger: REQ-TUI-8 "1MB 붙여넣기가 화면을 100ms 넘게 멈추지 않음"
  def test_a_megabyte_paste_does_not_stop_the_screen
    send_off = []
    best = best_p95("1MB paste and frame") do
      measured = paste_times(1_048_576)
      send_off << measured.fetch("send_off")
      measured.fetch("times")
    end
    best_of_send = send_off.each_with_index.map { |times, round| timing("1MB send, round #{round + 1}", times).p95 }.min

    assert_operator best, :<, 100
    assert_operator best_of_send, :<, 100
  end

  def test_ten_megabytes_are_pasted_and_sent_whole
    measured = paste_times(10 * 1_048_576)
    timing("10MB paste and frame", measured.fetch("times"))
    timing("10MB send", measured.fetch("send_off"))
    text = "x" * 10_000_000
    @editor.insert_paste(text)

    assert_equal "[paste #1 10000000 chars]", @editor.shown
    assert_equal [text], texts(@editor.submit)
  end

  # ledger: REQ-TUI-9 "이미지를 붙여넣어 첨부한다"
  def test_a_pasted_image_is_shown_by_its_number_and_really_attached
    png = TestImages.png(4, 4)
    type("what is ")
    take(png)

    assert_equal "what is [image #1]", @editor.shown
    sent = @editor.submit

    assert_equal ["what is [image #1]"], texts(sent)
    assert_equal [{ type: "image", data: [png].pack("m0"), mimeType: "image/png" }], images(sent).map(&:to_h)
  end

  # ledger: REQ-TUI-9 "PNG"
  def test_a_png_is_attached_as_it_is
    take(TestImages.png(4, 4))

    assert_equal ["image/png"], images.map(&:mime_type)
  end

  # ledger: REQ-TUI-9 "JPEG"
  def test_a_jpeg_is_attached_as_it_is_whatever_the_clipboard_calls_it
    jpeg = TestImages.jpeg(8, 8)
    take(jpeg, "image/png")

    assert_equal ["image/jpeg"], images.map(&:mime_type)
    assert_equal [[jpeg].pack("m0")], images.map(&:data)
    assert_equal ["[image #1]"], texts
  end

  # ledger: REQ-TUI-9 "지원하지 않는 형식"
  def test_an_image_that_cannot_be_sent_is_not_attached_and_says_so
    type("x")
    taken = Paste.take(Clipboard::Picture.new("II*\u0000\u0008\u0000\u0000\u0000".b, "image/tiff"))
    Paste.put(@editor, taken)

    assert_equal "x", @editor.text
    assert_equal 1, taken.notices.size
    assert_match(/\ACould not attach the clipboard image: .*supported/, taken.notices.dig(0, 0))
    assert_equal :error, taken.notices.dig(0, 1)
  end

  # ledger: REQ-TUI-9 "이미지 두 장"
  def test_two_images_are_numbered_and_sent_in_the_order_they_were_pasted
    first = TestImages.png(4, 4)
    second = TestImages.png(6, 6)
    take(first)
    press("cursorLineStart")
    take(second)

    assert_equal "[image #2][image #1]", @editor.shown
    assert_equal ["[image #2][image #1]"], texts
    assert_equal [first, second].map { |png| [png].pack("m0") }, images.map(&:data)
  end

  def test_an_image_marker_yanked_twice_attaches_one_image
    take(TestImages.png(4, 4))
    press("deleteToLineStart", "yank", "yank")

    assert_equal "[image #1][image #1]", @editor.shown
    assert_equal 1, images.size
  end

  def test_the_note_of_a_resized_image_follows_its_marker_in_the_text
    take(TestImages.png(2400, 10))

    assert_equal "[image #1]", @editor.shown
    assert_match(/\A\[image #1\] \[Image: original 2400x10, displayed at 2000x\d+\. /, texts.first)
  end

  # ledger: REQ-TUI-9 "표식을 지우면 첨부도 빠짐"
  def test_deleting_the_marker_removes_the_attachment_and_undo_brings_it_back
    take(TestImages.png(4, 4))
    press("deleteCharBackward")

    assert_empty images
    press("undo")

    assert_equal 1, images.size
  end

  def test_a_message_that_was_not_sent_comes_back_as_it_was
    type("look ")
    take(TestImages.png(4, 4))
    type("\\")
    press("deleteCharBackward")
    sent = @editor.submit
    before = Paste.message(@editor, sent).map(&:to_h)
    @editor.replace(sent)

    assert_equal "look [image #1]", @editor.shown
    assert_equal before, Paste.message(@editor, @editor.submit).map(&:to_h)
  end

  # ledger: REQ-TUI-9 "wl-paste가 응답하지 않음"
  def test_a_program_that_does_not_answer_is_ended_with_a_reason
    with_programs("wl-paste" => "exec /bin/sleep 30") do |which|
      clipboard = Clipboard.new(env: { "WAYLAND_DISPLAY" => "wayland-0" }, platform: "x86_64-linux", which: which,
                                list_seconds: 0.3)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      taken = Paste.take(clipboard.read)

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, patient(3)
      assert_equal [["wl-paste gave no answer in 0.3 seconds", :error]], taken.notices
      assert_empty taken.pieces
    end
  end

  # ledger: REQ-TUI-9 "클립보드가 비어 있음"
  def test_an_empty_clipboard_says_so
    with_programs("wl-paste" => "echo 'Nothing is copied' >&2; exit 1") do |which|
      clipboard = Clipboard.new(env: { "WAYLAND_DISPLAY" => "wayland-0" }, platform: "x86_64-linux", which: which)

      assert_equal [["The clipboard is empty", :error]], Paste.take(clipboard.read).notices
    end
  end

  # ledger: REQ-TUI-9 "확장자와 내용이 다른 파일"
  def test_the_content_of_a_file_decides_not_its_name
    Dir.mktmpdir do |folder|
      liar = File.join(folder, "liar.png")
      hidden = File.join(folder, "hidden.txt")
      File.write(liar, "not an image")
      File.binwrite(hidden, TestImages.png(4, 4))

      assert_nil Paste.image_paths(liar)
      @editor.insert_paste(liar)

      assert_equal liar, @editor.text
      assert_equal [[hidden, "image/png"]], Paste.image_paths(hidden)
    end
  end

  def test_the_path_of_an_image_is_read_quoted_escaped_or_as_a_file_url
    Dir.mktmpdir do |folder|
      path = File.join(folder, "a shot.png")
      other = File.join(folder, "b.png")
      [path, other].each { |name| File.binwrite(name, TestImages.png(4, 4)) }
      found = [[path, "image/png"]]
      spellings = [path, "'#{path}'", "\"#{path}\"", path.gsub(" ", "\\ "), "file://#{path.gsub(" ", "%20")}",
                   "#{path}\n", " '#{path}' "]

      spellings.each { |spelling| assert_equal found, Paste.image_paths(spelling), spelling.inspect }
      assert_equal [[path, "image/png"], [other, "image/png"]], Paste.image_paths("'#{path}' '#{other}'")
    end
  end

  def test_other_paths_and_words_stay_text
    Dir.mktmpdir do |folder|
      File.binwrite(File.join(folder, "logo.png"), TestImages.png(4, 4))
      Dir.chdir(folder) do
        ["logo.png", "see ./logo.png", folder, "#{folder}/none.png", "'#{folder}", "file://#{folder}/%00.png",
         "./logo.png\nsecond line", "#{"./logo.png " * 2000}"].each do |text|
          assert_nil Paste.image_paths(text), text[0, 80].inspect
        end
      end
    end
  end

  def test_a_dropped_image_file_is_attached_with_its_name
    Dir.mktmpdir do |folder|
      path = File.join(folder, "shot.png")
      File.binwrite(path, TestImages.png(4, 4))
      taken = Paste.load(Paste.image_paths(path))
      Paste.put(@editor, taken)

      assert_equal "[image #1]", @editor.shown
      assert_equal ["<file name=\"#{path}\"></file>"], texts
      assert_equal 1, images.size
    end
  end

  def test_copied_files_attach_the_images_and_name_the_others
    Dir.mktmpdir do |folder|
      image = File.join(folder, "shot.png")
      notes = File.join(folder, "my notes.txt")
      File.binwrite(image, TestImages.png(4, 4))
      File.write(notes, "text")
      type("see")
      Paste.put(@editor, Paste.take(Clipboard::Files.new([image, notes])))

      assert_equal "see[image #1] #{notes}", @editor.shown
    end
  end

  def test_a_copied_file_path_with_control_characters_is_refused
    taken = Paste.take(Clipboard::Files.new(["/tmp/a\nrm -rf /"]))

    assert_empty taken.pieces
    assert_equal [["Clipboard file path contains control characters", :error]], taken.notices
  end

  def test_a_path_pasted_after_a_word_gets_a_space_as_in_pi
    type("see")
    @editor.insert_paste("/etc/hosts")

    assert_equal "see /etc/hosts", @editor.text
  end

  def test_copied_text_is_pasted_like_terminal_text
    Paste.put(@editor, Paste.take(Clipboard::Copied.new(LONG)))

    assert_equal "[paste #1 +11 lines]", @editor.shown
  end

  def test_a_cancelled_read_changes_nothing
    taken = Paste.take(nil)

    assert_empty taken.pieces
    assert_empty taken.notices
  end

  # ledger: REQ-TUI-9 "읽는 동안 화면이 멈추지 않음"
  def test_the_event_loop_goes_on_while_the_clipboard_is_read
    with_programs("wl-paste" => "if [ \"$1\" = --list-types ]; then /bin/sleep #{patient(0.5)}; echo text/plain; " \
                                "else printf hi; fi") do |which|
      clipboard = Clipboard.new(env: { "WAYLAND_DISPLAY" => "wayland-0" }, platform: "x86_64-linux", which: which,
                                list_seconds: patient(1.0))
      ticks = 0
      read = nil
      Sync do |task|
        ticker = task.async do
          loop do
            sleep 0.02
            ticks += 1
          end
        end
        read = clipboard.read
      ensure
        # A read that fails must end the test, not leave the ticks going.
        ticker&.stop
      end

      assert_equal "hi", read.text
      assert_operator ticks, :>=, 10
    end
  end

  # A model of the user's own as the catalog holds it, which reads text only
  # unless +input+ says more.
  def listed(input = nil)
    definition = { "id" => "blind", "input" => input }.compact
    lab = { "baseUrl" => "http://localhost:11434/v1", "apiKey" => "lab", "api" => "openai-completions",
            "models" => [definition] }
    TLRuby::Models::Catalog.new({ "lab" => lab }).model("lab", "blind")
  end

  # ledger: REQ-TUI-9 "이미지를 못 읽는 모델이면 보내기 전에 알림"
  def test_a_model_that_cannot_read_images_is_named_before_sending
    take(TestImages.png(4, 4))
    said = "The model blind cannot read images. Delete [image #1] or change the model before sending."

    assert_equal said, Paste.warning(@editor, @editor.text, listed)
    assert_nil Paste.warning(@editor, @editor.text, listed(%w[text image]))
    assert_nil Paste.warning(@editor, @editor.text, TLRuby::Models::Catalog.new.model("openai", "gpt-6.2-sol"))
    assert_nil Paste.warning(@editor, @editor.text, nil)
    assert_nil Paste.warning(@editor, "no image", listed)
  end

  def test_the_first_message_holds_the_command_line_images_as_markers
    Dir.mktmpdir do |folder|
      path = File.join(folder, "shot.png")
      File.binwrite(path, TestImages.png(4, 4))
      file = "<file name=\"/w/a.rb\">\n\tdef a\u001b\nend\n</file>\n"
      marked, notices = Paste.opening(@editor, [file, [path, "image/png"], "what is this"])

      assert_empty notices
      assert_equal "[paste #1 #{file.length} chars][image #1]what is this", @editor.shown(marked)
      sent = Paste.message(@editor, marked)

      assert_equal "#{file}<file name=\"#{path}\"></file>\nwhat is this", sent.first.text
      assert_equal 2, sent.size
      @editor.replace(marked)

      assert_equal sent.map(&:to_h), Paste.message(@editor, @editor.submit).map(&:to_h)
    end
  end

  def test_an_image_of_the_command_line_that_cannot_be_read_keeps_its_note
    Dir.mktmpdir do |folder|
      path = File.join(folder, "broken.png")
      File.binwrite(path, "#{TestImages::PNG_SIGNATURE}broken")
      marked, notices = Paste.opening(@editor, [[path, "image/png"], "hi"])

      assert_match(/\A<file name="#{Regexp.escape(path)}">\[Image omitted: .+\]<\/file>\nhi\z/,
                   @editor.expanded(marked))
      assert_empty notices
    end
  end

  def test_cancelling_the_start_keeps_the_text_and_names_the_files_not_read
    cancel = TLRuby::Agent::Cancel.new
    cancel.abort!
    marked, = Paste.opening(@editor, [["/w/big.png", "image/png"], "what is this"], signal: cancel)

    assert_equal "/w/big.png what is this", @editor.shown(marked)
    assert_empty images(marked)
  end

  def test_cancelling_a_dropped_file_leaves_its_path
    cancel = TLRuby::Agent::Cancel.new
    cancel.abort!
    taken = Paste.load([["/w/big.png", "image/png"]], signal: cancel)

    assert_equal ["/w/big.png"], taken.pieces
    assert_empty taken.notices
  end

  private

  def paste_times(bytes)
    root = File.expand_path("../..", __dir__)
    script = File.join(root, "test/support/paste_times.rb")
    out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", script, bytes.to_s, chdir: root)
    assert_predicate status, :success?, err
    JSON.parse(out)
  end

  def with_programs(programs)
    Dir.mktmpdir do |folder|
      programs.each do |name, body|
        File.write(File.join(folder, name), "#!/bin/sh\n#{body}\n", perm: 0o755)
      end
      yield ->(name) { File.join(folder, name) if programs.key?(name) }
    end
  end
end
