# frozen_string_literal: true

require "test_helper"
require "async"
require "tlruby"
require "json"
require "support/fake_llm"
require "support/images"
require "support/tool_pipeline"

# REQ-IMG-1: an image over the limits is made smaller before it goes to the
# model, one within them is sent as it is, and the model is told what changed.
class ImageTest < Minitest::Test
  include ToolPipeline
  include TestImages

  # The limits of the requirement: 2,000 pixels a side, 4.5 MB as sent.
  SIDE = 2000
  SENT_BYTES = 4_718_592
  # The most an image file may take: what the library decodes at most.
  INPUT_BYTES = 512 * 1024 * 1024
  TOO_LARGE = "[Image omitted: the file is #{INPUT_BYTES + 1} bytes, " \
              "more than the limit of #{INPUT_BYTES} bytes.]".freeze

  # A tool, as a plugin would add one, that answers with +content+.
  Shot = Struct.new(:content) do
    def name = "shot"
    def description = "takes a picture"
    def parameters = { "type" => "object", "properties" => {} }
    def changed_path(_arguments) = nil
    def execute(_arguments, signal:) = TLRuby::Tools::Result.new(content)
  end

  Hooks = Struct.new(:tools, :results) do
    def hooks(event) = event == "tool_result" ? results : []
  end

  def setup
    @dir = Dir.mktmpdir("tlruby-image")
    @pipeline = builtin_pipeline(@dir)
  end

  def teardown = FileUtils.remove_entry(@dir)

  def write(name, bytes) = File.binwrite(File.join(@dir, name), bytes)

  def read(name, signal: nil) = call_tool(@pipeline, "read", { "path" => name }, signal: signal)

  def shot(*content, hooks: [])
    pipeline = TLRuby::Tools::Pipeline.new(Hooks.new([Shot.new(content)], hooks))
    call_tool(pipeline, "shot", {})
  end

  def image(bytes, mime_type) = TLRuby::LLM::Image.new(data: [bytes].pack("m0"), mime_type: mime_type)

  def text(words) = TLRuby::LLM::Text.new(words)

  def prepare(bytes, mime_type, signal: nil)
    require "tlruby/image"
    TLRuby::Image.prepare(bytes, mime_type, signal: signal)
  end

  def sent(block) = block.data.unpack1("m0")

  def images_of(result) = result.content.grep(TLRuby::LLM::Image)

  def texts_of(result) = result.content.grep(TLRuby::LLM::Text).map(&:text)

  def note(original, shown, scale)
    "[Image: original #{original}, displayed at #{shown}. Multiply coordinates by #{scale} to map to original image.]"
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def seconds
    started = now
    yield
    now - started
  end

  # A picture whose resize takes long enough to be interrupted.
  def large = (@@large ||= png(4000, 3000, noise: true))

  # How many times the library resized while the block ran, and how many of
  # those calls ran at the same time at most.
  def watching_resizes
    lock = Thread::Mutex.new
    calls = running = most = 0
    trace = TracePoint.new(:c_call, :c_return) do |point|
      next unless point.method_id == :fit && point.self.to_s == "Ratatui::ImageData"

      lock.synchronize do
        if point.event == :c_call
          calls += 1
          running += 1
          most = [most, running].max
        else
          running -= 1
        end
      end
    end
    trace.enable
    begin
      yield
    ensure
      trace.disable
    end
    [calls, most]
  end

  def test_an_oversized_image_read_from_a_file_is_made_smaller_and_the_model_is_told
    write("wide.png", png(2500, 100))

    result = read("wide.png")
    picture = images_of(result).fetch(0)

    assert_equal [SIDE, 80], size_of(sent(picture)), "image was sent at its original size"
    assert_equal "image/png", picture.mime_type
    assert_equal ["Read image file wide.png [image/png]\n#{note("2500x100", "2000x80", "1.25")}"], texts_of(result)
  end

  def test_a_png_within_the_limits_is_sent_byte_for_byte_with_no_note
    [png(640, 480), png(SIDE, SIDE)].each do |bytes|
      write("shot.png", bytes)

      result = read("shot.png")

      assert_equal bytes, sent(images_of(result).fetch(0))
      assert_equal ["Read image file shot.png [image/png]"], texts_of(result)
    end
  end

  def test_a_jpeg_that_is_only_too_wide_is_resized_keeping_its_shape
    write("wide.jpg", jpeg(3000, 1000))

    result = read("wide.jpg")
    picture = images_of(result).fetch(0)

    assert_equal [SIDE, 667], size_of(sent(picture))
    assert_equal ["Read image file wide.jpg [#{picture.mime_type}]\n#{note("3000x1000", "2000x667", "1.50")}"],
                 texts_of(result)
  end

  def test_a_png_of_more_than_4_5_mb_as_sent_is_made_smaller
    bytes = png(1500, 1200, noise: true)
    assert_operator [bytes].pack("m0").bytesize, :>, SENT_BYTES
    write("noise.png", bytes)

    result = read("noise.png")
    picture = images_of(result).fetch(0)

    assert_operator picture.data.bytesize, :<, SENT_BYTES
    assert_equal "image/jpeg", picture.mime_type, "JPEG is the smaller of the two for noise"
    assert_equal [1500, 1200], size_of(sent(picture))
    assert_equal ["Read image file noise.png [image/jpeg]\n#{note("1500x1200", "1500x1200", "1.00")}"],
                 texts_of(result)
  end

  def test_the_byte_limit_is_the_length_of_the_text_that_is_sent
    under = png_of(3_538_941)
    at = png_of(3_538_944)
    assert_equal [SENT_BYTES - 4, SENT_BYTES], [under, at].map { |bytes| [bytes].pack("m0").bytesize }

    assert_equal under, sent(prepare(under, "image/png").image)
    assert_nil prepare(under, "image/png").note
    assert_operator prepare(at, "image/png").image.data.bytesize, :<, SENT_BYTES
    assert_equal note("4x4", "4x4", "1.00"), prepare(at, "image/png").note
  end

  def test_a_bmp_file_is_converted_to_a_type_the_providers_take
    write("small.bmp", bmp(8, 6))
    write("wide.bmp", bmp(2500, 10))
    converted = "[Image converted from image/bmp to image/png.]"

    small = read("small.bmp")
    wide = read("wide.bmp")

    assert_equal ["image/png", [8, 6]], [images_of(small)[0].mime_type, size_of(sent(images_of(small)[0]))]
    assert_equal ["Read image file small.bmp [image/png]\n#{converted}"], texts_of(small)
    assert_equal ["Read image file wide.bmp [image/png]\n#{converted}\n#{note("2500x10", "2000x8", "1.25")}"],
                 texts_of(wide)
  end

  def test_the_content_decides_the_type_whatever_the_extension_or_the_declared_type
    picture = jpeg(20, 10)
    write("claims.png", picture)
    write("words.png", "not a picture")
    write("picture.txt", GIF)
    write("picture", WEBP)

    result = read("claims.png")

    assert_equal ["image/jpeg", picture], [images_of(result)[0].mime_type, sent(images_of(result)[0])]
    assert_equal ["Read image file claims.png [image/jpeg]"], texts_of(result)
    assert_equal ["not a picture"], texts_of(read("words.png"))
    assert_equal ["image/gif", GIF], images_of(read("picture.txt")).map { |one| [one.mime_type, sent(one)] }.fetch(0)
    assert_equal ["image/webp", WEBP], images_of(read("picture")).map { |one| [one.mime_type, sent(one)] }.fetch(0)

    assert_nil prepare(picture, "IMAGE/JPG; name=a").note
    returned = images_of(shot(image(picture, "image/png"))).fetch(0)
    assert_equal ["image/jpeg", picture], [returned.mime_type, sent(returned)]
    assert_equal ["image/png", "[Image converted from image/bmp to image/png.]"],
                 prepare(bmp(4, 4), "image/bmp").then { |one| [one.image.mime_type, one.note] }
  end

  def test_an_image_that_lies_about_its_size_is_left_out_with_the_reason
    write("huge.png", png_claiming(100_000, 100_000))
    write("short.png", png_claiming(800, 600))

    huge = read("huge.png")
    short = read("short.png")

    assert_empty images_of(huge) + images_of(short)
    assert_equal ["Read image file huge.png [image/png]\n[Image omitted: " \
                  "the image of 100000x100000 is more than the limit of 150 megapixels.]"], texts_of(huge)
    assert_match(/\ARead image file short\.png \[image\/png\]\n\[Image omitted: cannot decode the image: .+\.\]\z/m,
                 texts_of(short).fetch(0))
    assert_equal [false, false], [huge.is_error, short.is_error]
  end

  def test_an_image_that_cannot_be_shrunk_is_left_out_and_the_rest_of_the_result_is_kept
    result = shot(text("before"), image("no picture at all", "image/png"), text("after"))

    assert_empty images_of(result)
    assert_equal ["before", "[Image omitted: could not be converted to a supported inline image format.]", "after"],
                 texts_of(result)
    assert_equal false, result.is_error

    cut = png(2500, 100).byteslice(0, 60)
    assert_match(/\A\[Image omitted: cannot decode the image: .+\]\z/m, prepare(cut, "image/png").note)
    assert_nil prepare(cut, "image/png").image
  end

  # A broken installation is told to the model too, and ends nothing.
  def test_a_library_that_cannot_be_loaded_leaves_the_image_out_with_the_reason
    File.write(File.join(@dir, "ratatui.rb"), "raise LoadError, \"no native ratatui here\"\n")
    script = 'require "tlruby/image"; one = TLRuby::Image.prepare("GIF89a", "image/gif"); p [one.image, one.note]'

    output, status = Open3.capture2e(RbConfig.ruby, "-I", @dir, "-I", File.join(ProjectCopy::ROOT, "lib"), "-e", script)

    assert status.success?, output
    assert_equal "[nil, \"[Image omitted: the image library could not be loaded: no native ratatui here.]\"]\n", output
  end

  def test_no_native_library_is_loaded_until_an_image_needs_work
    write("notes.txt", "words")
    script = <<~RUBY
      require "stringio"
      require "tlruby"
      require "tlruby/tools/read"
      require "tlruby/tools/pipeline"
      TLRuby::CLI.run(["--version"], out: StringIO.new, err: StringIO.new)
      TLRuby::Tools::Read.new(cwd: ARGV[0]).execute({ "path" => "notes.txt" }, signal: nil)
      library = %r{/ratatui(\\.rb|_rb\\.#{RbConfig::CONFIG["DLEXT"]})\\z}
      before = $LOADED_FEATURES.grep(library).size
      TLRuby::Image.prepare(File.binread(ARGV[1]), "image/gif")
      print before, " ", $LOADED_FEATURES.grep(library).size
    RUBY
    write("one.gif", GIF)

    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(ProjectCopy::ROOT, "lib"), "-e", script,
                                     @dir, File.join(@dir, "one.gif"))

    assert status.success?, output
    assert_equal "0 2", output
  end

  # The longest the event loop stood still while the block ran, and how long the
  # block took, in seconds.
  def longest_stall
    worst = 0.0
    elapsed = nil
    Sync do |task|
      last = now
      ticker = task.async do
        loop do
          sleep 0.005
          tick = now
          worst = [worst, tick - last].max
          last = tick
        end
      end
      elapsed = seconds { yield }
      worst = [worst, now - last].max
      ticker.stop
    end
    [worst, elapsed]
  end

  # A tool's image is prepared from the loop itself, a read one from the thread
  # that reads, so both ways are watched.
  def test_a_large_resize_does_not_stop_the_event_loop
    write("large.png", large)
    returned = image(large, "image/png")
    results = []

    { "read" => -> { read("large.png") }, "a tool's image" => -> { shot(returned) } }.each do |way, run|
      worst, elapsed = longest_stall { results << run.call }

      assert_operator elapsed, :>, 0.3, "the resize was too short to show anything"
      assert_operator worst, :<, [elapsed / 3, 0.25].min, "#{way}: the loop stood still for #{worst} s of #{elapsed} s"
    end
    assert_equal [1, 1], results.map { |result| images_of(result).size }
  end

  def test_a_cancelled_run_stops_waiting_for_the_resize
    write("large.png", large)
    whole = seconds { read("large.png") }
    signal = ToolPipeline::Flag.new(false)
    result = nil
    elapsed = nil

    Sync do |task|
      task.async do
        sleep 0.05
        signal.aborted = true
      end
      elapsed = seconds { result = read("large.png", signal: signal) }
    end

    assert_empty images_of(result)
    assert_includes texts_of(result).join, "Operation aborted"
    assert_operator elapsed, :<, whole * 0.8, "the cancelled resize ran to its end"
  end

  def test_a_cancelled_image_does_not_wait_behind_another_resize
    finished = []
    signal = ToolPipeline::Flag.new(false)

    Sync do |task|
      first = task.async do
        prepare(large, "image/png")
        finished << :large
      end
      second = task.async do
        finished << prepare(png(2500, 10), "image/png", signal: signal).note
      end
      sleep 0.05
      signal.aborted = true
      [first, second].each(&:wait)
    end

    assert_equal ["[Image omitted: Operation aborted.]", :large], finished
  end

  def test_a_stopped_task_leaves_the_next_image_free_to_be_resized
    note = nil

    Sync do |task|
      first = task.async { prepare(large, "image/png") }
      sleep 0.05
      first.stop
      note = task.with_timeout(20) { prepare(png(2500, 100), "image/png").note }
    end

    assert_equal note("2500x100", "2000x80", "1.25"), note
  end

  def test_images_returned_together_are_resized_one_at_a_time
    4.times { |index| write("#{index}.png", png(2400, 2400 - index, noise: true)) }
    results = nil

    calls, most = watching_resizes do
      Sync do |task|
        results = 4.times.map { |index| task.async { read("#{index}.png") } }.map(&:wait)
      end
    end

    assert_equal [4, 1], [calls, most]
    assert_equal [1, 1, 1, 1], results.map { |result| images_of(result).size }
  end

  def test_an_image_that_was_prepared_is_not_prepared_again
    write("wide.png", png(2500, 100))
    first = again = nil

    calls, = watching_resizes do
      first = read("wide.png")
      again = shot(*first.content)
    end

    assert_equal 1, calls
    assert_equal first.content, again.content
  end

  def test_an_image_returned_by_any_tool_or_hook_is_made_fit_to_send
    within = png(30, 20)
    result = shot(text("before"), image(png(2500, 100), "image/png"), image(within, "image/png"), text("after"))
    wide, small = images_of(result)

    assert_equal [[SIDE, 80], within], [size_of(sent(wide)), sent(small)]
    assert_equal ["before", note("2500x100", "2000x80", "1.25"), "after"], texts_of(result)
    assert_equal [TLRuby::LLM::Text, TLRuby::LLM::Image, TLRuby::LLM::Text, TLRuby::LLM::Image, TLRuby::LLM::Text],
                 result.content.map { |block| block.is_a?(TLRuby::LLM::Image) ? TLRuby::LLM::Image : block.class }

    replace = ->(_outcome) { TLRuby::Tools::Result.new([image(png(100, 2500), "image/png")]) }
    replaced = shot(text("plain"), hooks: [replace])

    assert_equal [80, SIDE], size_of(sent(images_of(replaced).fetch(0)))
    assert_equal [note("100x2500", "80x2000", "1.25")], texts_of(replaced)
  end

  # A PNG signature on a file of +size+ bytes that takes almost no disk.
  def sparse(name, size)
    write(name, png(8, 8))
    File.truncate(File.join(@dir, name), size)
  end

  # Runs +script+ in a process of its own, so its memory can be measured, and
  # returns the JSON it prints. +peak+ there is the most memory it has held.
  def measured(script, env: {})
    prelude = 'require "json"; def peak = File.read("/proc/self/status")[/VmHWM:\\s+(\\d+)/, 1].to_i * 1024'
    output, errors, status = Open3.capture3(env, RbConfig.ruby, "-I", File.join(ProjectCopy::ROOT, "lib"), "-e",
                                            "#{prelude}\n#{script}", stdin_data: "", chdir: @dir)
    assert status.success?, errors
    JSON.parse(output)
  end

  def test_a_huge_file_is_refused_by_read_before_it_is_read
    sparse("huge.png", INPUT_BYTES + 1)

    seen = measured(<<~RUBY)
      require "tlruby"
      require "tlruby/tools/read"
      tool = TLRuby::Tools::Read.new(cwd: Dir.pwd)
      before = peak
      result = tool.execute({ "path" => "huge.png" }, signal: nil)
      puts JSON.generate(texts: result.content.map(&:text), error: result.is_error, grown: peak - before)
    RUBY

    assert_equal ["Read image file huge.png [image/png]\n#{TOO_LARGE}"], seen["texts"]
    assert_equal false, seen["error"]
    assert_operator seen["grown"], :<, 64 * 1024 * 1024, "the file was taken into memory"
  end

  def test_a_huge_file_attached_with_an_at_sign_is_refused_before_it_is_read_and_the_run_goes_on
    sparse("huge.png", INPUT_BYTES + 1)

    FakeLLM.run(text: "ok") do |url, server|
      seen = measured(<<~RUBY, env: FakeLLM.environment(url, @dir))
        require "stringio"
        require "tlruby"
        out = StringIO.new
        err = StringIO.new
        before = peak
        status = TLRuby::CLI.run(["-p", "@huge.png", "look", "--no-session"], out: out, err: err)
        puts JSON.generate(status: status, out: out.string, err: err.string, grown: peak - before)
      RUBY

      assert_equal [0, "ok\n", ""], seen.values_at("status", "out", "err")
      assert_equal "<file name=\"#{File.realpath(@dir)}/huge.png\">#{TOO_LARGE}</file>\nlook",
                   server.requests.fetch(0).spoken.dig("messages", 0, "content", 0, "text")
      assert_operator seen["grown"], :<, 128 * 1024 * 1024, "the file was taken into memory"
    end
  end

  def test_a_file_of_the_largest_size_is_still_made_fit
    sparse("largest.png", INPUT_BYTES)

    seen = measured(<<~RUBY)
      require "tlruby/image"
      one = TLRuby::Image.prepare_file("largest.png", "image/png")
      puts JSON.generate(sent: one.image&.data&.bytesize, note: one.note)
    RUBY

    assert_equal note("8x8", "8x8", "1.00"), seen["note"]
    assert_operator seen["sent"], :<, 1000
  end

  # A FIFO states a size of nothing, like a device and like a file that grows
  # while it is read. The writer counts how much was taken from it.
  def test_a_file_that_states_no_size_is_read_no_further_than_the_limit
    seen = measured(<<~RUBY)
      require "tlruby/image"
      File.mkfifo("stream.png")
      written = 0
      writer = Thread.new do
        File.open("stream.png", "wb") do |pipe|
          pipe.sync = true
          written += pipe.write("\\x89PNG\\r\\n\\x1A\\n".b)
          zeros = "\\0".b * (1 << 20)
          528.times { written += pipe.write(zeros) }
        end
      rescue Errno::EPIPE
        # The reader had taken all it would and closed.
      end
      one = TLRuby::Image.prepare_file("stream.png", "image/png")
      writer.join
      puts JSON.generate(sent: one.image&.data&.bytesize, note: one.note, written: written)
    RUBY

    assert_equal [nil, "[Image omitted: the file is more than the limit of #{INPUT_BYTES} bytes.]"],
                 seen.values_at("sent", "note")
    assert_operator seen["written"], :<=, INPUT_BYTES + (2 * 1024 * 1024), "the stream was read past the limit"
  end

  def test_a_huge_image_already_in_memory_is_refused_before_it_is_copied
    seen = measured(<<~RUBY)
      require "tlruby/image"
      block = TLRuby::LLM::Image.new(data: "A" * ((#{INPUT_BYTES} + 2) / 3 * 4 + 4), mime_type: "image/png")
      before = peak
      content = TLRuby::Image.within_limits([block])
      grown = peak - before
      pasted = TLRuby::Image.prepare("\\0".b * (#{INPUT_BYTES} + 1), "image/png")
      puts JSON.generate(texts: content.map(&:text), grown: grown, pasted: pasted.note)
    RUBY

    assert_equal ["[Image omitted: the image is about 536870916 bytes, " \
                  "more than the limit of #{INPUT_BYTES} bytes.]"], seen["texts"]
    assert_operator seen["grown"], :<, 64 * 1024 * 1024, "the image was decoded into a second copy"
    assert_equal "[Image omitted: the image is #{INPUT_BYTES + 1} bytes, more than the limit of #{INPUT_BYTES} bytes.]",
                 seen["pasted"]
  end

  def test_an_exif_orientation_is_applied_before_the_limits
    write("turned.jpg", jpeg(2400, 100, orientation: 6))

    result = read("turned.jpg")

    assert_equal [83, SIDE], size_of(sent(images_of(result).fetch(0)))
    assert_includes texts_of(result).join, note("100x2400", "83x2000", "1.20")
  end
end
