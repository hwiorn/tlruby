# frozen_string_literal: true

require "test_helper"
require "json"
require "rbconfig"
require "support/images"
require "tlruby"

# Ported from Pi's read tool, read streaming and path tests.
class ReadTest < Minitest::Test
  PNG = TestImages.png(1, 1)

  def setup
    @dir = Dir.mktmpdir("tlruby-read")
  end

  def teardown = FileUtils.rm_rf(@dir)

  def tool
    require "tlruby/tools/read"
    TLRuby::Tools::Read.new(cwd: @dir)
  end

  def write(name, content)
    path = File.join(@dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
    path
  end

  def read(path, **options)
    tool.execute({ "path" => path }.merge(options.transform_keys(&:to_s)), signal: nil)
  end

  def text(path, **options) = read(path, **options).content.first.text

  def lines(count) = (1..count).map { |number| "Line #{number}" }.join("\n")

  # What lies past the part that is shown is only counted, a chunk at a time:
  # the counts have to be those of the file as if each line had been read.
  def test_what_is_counted_past_the_part_shown_is_that_of_the_whole_file
    body = Array.new(30_000) { |number| (number % 997).zero? ? "" : "line #{number} 한글 words and more words" }
    body[20_000] = "bad \xff bytes \xfe\xfd".b.force_encoding(Encoding::UTF_8)
    body[25_000] = "long " * 30_000
    ["", "\n", "\n\n", "\n\n\n"].each do |ending|
      written = "#{body.join("\n")}#{ending}"
      File.binwrite(File.join(@dir, "big.txt"), written)
      count = written.b.split("\n", -1).size
      count -= 1 if written.end_with?("\n")
      shown = read("big.txt")
      some = read("big.txt", offset: 100, limit: 29_000)

      assert_equal [count, written.scrub("\uFFFD").bytesize], shown.details.fetch(:truncation).values_at(:totalLines, :totalBytes),
                   ending.inspect
      assert_match(/\[Showing lines 1-\d+ of #{written.b.count("\n") + 1}\b/, shown.content.first.text, ending.inspect)
      assert_equal 29_000, some.details.fetch(:truncation).fetch(:totalLines), ending.inspect
      kept = written.b.split("\n", -1)[99, 29_000].map { |line| line.force_encoding(Encoding::UTF_8).scrub("\uFFFD") }
      assert_equal kept.join("\n").bytesize, some.details.fetch(:truncation).fetch(:totalBytes), ending.inspect
    end
  end

  def failure(path, **options) = assert_raises(StandardError) { read(path, **options) }.message

  def test_a_file_within_the_limits_is_read_whole
    write("small.txt", "Hello, world!\nLine 2\nLine 3")
    result = read("small.txt")

    assert_equal "Hello, world!\nLine 2\nLine 3", result.content.first.text
    assert_equal 1, result.content.size
    assert_equal({}, result.details)
  end

  def test_an_empty_file_reads_as_empty_text
    write("empty.txt", "")

    assert_equal "", text("empty.txt")
    assert_equal "", text("empty.txt", offset: 1, limit: 5)
  end

  def test_a_file_of_2001_lines_stops_at_2000_and_says_where_to_continue
    write("long.txt", lines(2001))

    assert_equal "#{lines(2000)}\n\n[Showing lines 1-2000 of 2001. Use offset=2001 to continue.]", text("long.txt")
    assert_equal "Line 2001", text("long.txt", offset: 2001)

    write("exact.txt", "#{lines(2000)}\n")
    assert_equal "#{lines(2000)}\n", text("exact.txt")

    write("blank_end.txt", "#{lines(2000)}\n\nlast")
    assert_includes text("blank_end.txt"), "[Showing lines 1-2000 of 2002. Use offset=2001 to continue.]"
  end

  def test_offset_and_limit_choose_the_lines
    write("hundred.txt", lines(100))

    assert_equal lines(100).lines[50..].join, text("hundred.txt", offset: 51)

    first = text("hundred.txt", limit: 10)
    assert_equal "#{lines(10)}\n\n[90 more lines in file. Use offset=11 to continue.]", first

    middle = text("hundred.txt", offset: 41, limit: 20)
    assert_equal "#{lines(100).lines[40, 20].join.chomp}\n\n[40 more lines in file. Use offset=61 to continue.]", middle

    assert_equal "Line 100", text("hundred.txt", offset: 100, limit: 50)
    assert_equal "Line 1\n\n[99 more lines in file. Use offset=2 to continue.]", text("hundred.txt", offset: 0, limit: 1)
  end

  def test_an_offset_past_the_end_is_an_error
    write("short.txt", "Line 1\nLine 2\nLine 3")

    assert_equal "Offset 100 is beyond end of file (3 lines total)", failure("short.txt", offset: 100)
    assert_equal "Offset 4 is beyond end of file (3 lines total)", failure("short.txt", offset: 4)
    write("newline.txt", "a\n")
    assert_equal "", text("newline.txt", offset: 2)
  end

  def test_a_truncated_read_says_so
    write("wide.txt", (1..500).map { |number| "Line #{number}: #{"x" * 200}" }.join("\n"))
    result = read("wide.txt")
    shown = result.details.fetch(:truncation).fetch(:outputLines)

    note = "\n\n[Showing lines 1-#{shown} of 500 (50.0KB limit). Use offset=#{shown + 1} to continue.]"
    assert result.content.first.text.end_with?(note), result.content.first.text[-200..]
    assert_operator shown, :<, 500
    assert_equal ["bytes", 500, 51_200], result.details[:truncation].values_at(:truncatedBy, :totalLines, :maxBytes)

    write("one_line.txt", "#{"y" * 100_000}\nsecond")
    assert_equal "[Line 1 is 97.7KB, exceeds 50.0KB limit. Use bash: sed -n '1p' one_line.txt | head -c 51200]",
                 text("one_line.txt")
    assert_equal "second", text("one_line.txt", offset: 2)
  end

  def test_a_png_image_is_returned_as_an_image
    write("image.txt", PNG)
    note, image = read("image.txt").content

    assert_equal "Read image file image.txt [image/png]", note.text
    assert_equal "image/png", image.mime_type
    assert_equal PNG.b, image.data.unpack1("m0")
  end

  def test_images_are_known_by_their_first_bytes
    write("a.jpg", TestImages.jpeg(4, 4))
    write("b.gif", TestImages::GIF)
    write("c.webp", TestImages::WEBP)
    write("d.png", "not really a png")

    types = %w[a.jpg b.gif c.webp].map { |name| read(name).content.last.mime_type }
    assert_equal %w[image/jpeg image/gif image/webp], types
    assert_equal "not really a png", text("d.png")
  end

  def test_an_image_that_cannot_be_sent_as_it_is_is_changed_or_left_out_with_the_reason
    write("a.bmp", TestImages.bmp(1, 1))
    write("padded.png", PNG + ("\0" * 3_600_000))
    write("broken.gif", "GIF89a#{"\0" * 20}")

    assert_equal "Read image file a.bmp [image/png]\n[Image converted from image/bmp to image/png.]", text("a.bmp")
    assert_equal "Read image file padded.png [image/png]\n" \
                 "[Image: original 1x1, displayed at 1x1. Multiply coordinates by 1.00 to map to original image.]",
                 text("padded.png")
    assert_operator read("padded.png").content.last.data.bytesize, :<, 1000
    assert_match(/\ARead image file broken\.gif \[image\/gif\]\n\[Image omitted: .+\]\z/m, text("broken.gif"))
    assert_equal 1, read("broken.gif").content.size
  end

  def test_a_missing_file_is_an_error
    assert_equal "ENOENT: No such file or directory, access '#{@dir}/nope.txt'", failure("nope.txt")
  end

  def test_a_file_without_read_permission_is_an_error
    path = write("secret.txt", "hidden")
    File.chmod(0o000, path)

    assert_equal "EACCES: Permission denied, access '#{path}'", failure("secret.txt")
  end

  def test_a_directory_is_an_error
    assert_match(/\AEISDIR: /, failure("."))
  end

  def test_bytes_that_are_not_utf8_come_out_as_valid_utf8
    write("latin.txt", "caf\xE9\nok \xE2\x82 end\nbom\xEF\xBB\xBF".b)
    content = text("latin.txt")

    assert_equal Encoding::UTF_8, content.encoding
    assert content.valid_encoding?
    assert_equal "caf\u{FFFD}\nok \u{FFFD} end\nbom\u{FEFF}", content
    assert_equal content, JSON.parse(JSON.generate([content])).first
  end

  def test_multibyte_characters_split_between_chunks_stay_whole
    content = "#{"가" * 16_000}\n#{"나" * 100}\n#{"a" * 65_530}\n다라마"
    write("korean.txt", content)

    assert_equal "#{"가" * 16_000}\n#{"나" * 100}", text("korean.txt", limit: 2).split("\n\n").first
    assert_equal "다라마", text("korean.txt", offset: 4)
  end

  # Runs one read in a fresh process and returns its text and how much the peak memory grew, in kB.
  def read_in_a_new_process(name, **options)
    script = [
      'require "json"',
      'require "tlruby/tools/read"',
      'def peak = File.read("/proc/self/status")[/VmHWM:\s+(\d+)/, 1].to_i',
      "before = peak",
      "result = TLRuby::Tools::Read.new(cwd: ARGV[0]).execute(JSON.parse(ARGV[1]), signal: nil)",
      "puts JSON.generate([result.content.first.text, peak - before])"
    ].join("\n")
    arguments = JSON.generate({ path: name }.merge(options))
    out, status = Open3.capture2(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script, @dir,
                                 arguments)
    assert status.success?
    JSON.parse(out)
  end

  def test_a_1gb_file_is_not_loaded_whole
    skip "peak memory is read from /proc" unless File.exist?("/proc/self/status")

    File.open(File.join(@dir, "big.txt"), "wb") do |file|
      file.write("first\n")
      file.truncate(1 << 30)
    end

    whole, grown = read_in_a_new_process("big.txt")
    assert_equal "first\n\n[Showing lines 1-1 of 2 (50.0KB limit). Use offset=2 to continue.]", whole
    assert_operator grown, :<, 200_000

    one, grown = read_in_a_new_process("big.txt", limit: 1)
    assert_equal "first\n\n[1 more lines in file. Use offset=2 to continue.]", one
    assert_operator grown, :<, 200_000
  end

  def test_reading_stops_when_the_run_is_aborted
    write("a.txt", "x")
    aborted = Struct.new(:aborted?).new(true)

    error = assert_raises(StandardError) { tool.execute({ "path" => "a.txt" }, signal: aborted) }
    assert_equal "Operation aborted", error.message
  end

  def test_paths_are_found_as_pi_finds_them
    write("plain.txt", "plain")
    assert_equal "plain", text(File.join(@dir, "plain.txt"))
    assert_equal "plain", text("file://#{@dir}/plain.txt")

    previous = Dir.home
    ENV["HOME"] = @dir
    assert_equal "plain", text("~/plain.txt")
    write("~literal", "literal")
    assert_equal "literal", text("~literal")
    write("@at.txt", "at")
    assert_equal "at", text("@at.txt")
  ensure
    ENV["HOME"] = previous if previous
  end

  def test_macos_spellings_of_a_path_are_tried
    write("Screenshot 10.00.00\u202FAM.txt", "narrow space")
    write("cafe\u0301.txt", "decomposed")
    write("d\u2019Azur.txt", "curly quote")
    write("e\u0301cran d\u2019ete\u0301.txt", "both")
    write("no\u00A0break.txt", "as written")
    write("odd space.txt", "plain space")

    assert_equal "narrow space", text("Screenshot 10.00.00 AM.txt")
    assert_equal "decomposed", text("caf\u00E9.txt")
    assert_equal "curly quote", text("d'Azur.txt")
    assert_equal "both", text("\u00E9cran d'et\u00E9.txt")
    assert_equal "as written", text("no\u00A0break.txt")
    assert_equal "plain space", text("odd\u00A0space.txt")
  end

  def test_a_spelling_that_cannot_be_looked_up_stops_the_search
    write("file", "not a folder")

    assert_match(/\AENOTDIR: /, failure("file/d'x.txt"))
  end
end
