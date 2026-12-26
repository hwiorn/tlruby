# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"
require "support/clocked_app"
require "support/fake_llm"
require "support/screen_folder"
require "support/system_motion"
require "support/tui_session"
require "tlruby/tui/motion"

# --no-banner: the full screen for a program that starts tlruby.
class NoBannerTest < Minitest::Test
  # The keys with no program name before them, as they follow a banner, one
  # cell in from the left as all that is said.
  KEYS = /\A enter send/

  def greeted(**options)
    clocked = ClockedApp.new(**options)
    clocked.app.greet
    clocked.draw
    clocked
  end

  def test_the_keys_stand_on_the_first_row_with_nothing_of_the_banner
    lines = greeted(banner: false).lines

    assert_match KEYS, lines.first
    refute_includes lines.join("\n"), "▀" * 12
    refute_includes lines.join("\n"), "tlruby"
    refute_includes lines.join("\n"), TLRuby::VERSION
  end

  def test_an_idle_new_screen_is_drawn_once_and_wakes_for_nothing
    clocked = greeted(banner: false)

    assert_nil clocked.app.due
    clocked.advance(120.0)

    assert_equal 1, clocked.draws
  end

  def test_an_app_that_was_not_told_otherwise_shows_the_banner_and_its_light
    clocked = greeted

    clocked.advance(10.0)

    assert_includes clocked.lines.join("\n"), "▀" * 12
    assert_operator clocked.draws, :>, 1
  end

  def test_the_code_of_the_logo_is_loaded_only_for_a_screen_with_a_banner
    assert_equal ["0"], loaded_logo_files("false")
    assert_equal ["1"], loaded_logo_files("true")
  end

  private

  # How many files of the logo a fresh process has read after the first frame of
  # a new conversation, with or without a banner.
  def loaded_logo_files(banner)
    script = <<~RUBY
      require "test_helper"
      require "support/clocked_app"
      clocked = ClockedApp.new(banner: #{banner})
      clocked.app.greet
      clocked.draw
      puts $LOADED_FEATURES.grep(%r{/tui/logo\\.rb\\z}).size
      $stdout.flush
      exit!(true)
    RUBY
    paths = $LOAD_PATH.flat_map { |path| ["-I", path.to_s] }
    out, status = Open3.capture2(RbConfig.ruby, *paths, "-e", script)
    assert status.success?, out
    out.split
  end
end

class NoBannerScreenTest < Minitest::Test
  include SystemMotion
  include TUISession

  parallelize_me!

  WITH_MODS = File.expand_path("../support/tlruby_with_mods", __dir__)

  def test_a_new_conversation_opens_on_the_keys_and_writes_nothing_while_idle
    on_screen do |screen, _server|
      assert_match NoBannerTest::KEYS, screen.lines.first
      refute banner?(screen), "--no-banner shows the banner"
      assert_still_from_now(screen)
      leave(screen)
    end
  end

  def test_the_conversation_after_new_has_no_banner_either
    on_screen(says("an answer")) do |screen, _server|
      ask(screen, "go")
      answered(screen, "an answer")
      ask(screen, "/new")
      screen.wait_for("New session started")

      refute banner?(screen), "--no-banner shows the banner after /new"
      assert_still_from_now(screen)
      leave(screen)
    end
  end

  def test_a_banner_of_a_plugin_follows_the_option
    on_screen(command: WITH_MODS, env: { "TLRUBY_TEST_MODS" => "shine" }) do |screen, _server|
      refute_includes screen.text, "a banner of a plugin"
      assert_match NoBannerTest::KEYS, screen.lines.first
      leave(screen)
    end
  end

  def test_a_continued_conversation_is_as_without_the_option
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      FakeLLM.run(text: "earlier answer") do |url, _server|
        FakeLLM.tlruby(url, "-p", "earlier question", home: home, chdir: project)
      end
      on_screen(args: ["--no-banner", "-c"], home: home, project: project) do |screen, _server|
        answered(screen, "earlier answer")

        assert_includes screen.text, "tlruby #{TLRuby::VERSION} · enter send"
        leave(screen)
      end
    end
  end

  def test_the_option_goes_with_other_options
    on_screen(args: ["--no-banner", "--model", "claude-sonnet-5-5"]) do |screen, _server|
      assert_match NoBannerTest::KEYS, screen.lines.first
      refute banner?(screen), "--no-banner shows the banner"
      assert_includes screen.text, "Sonnet 5.5", "the other option was not taken"
      leave(screen)
    end
  end

  def test_another_spelling_of_the_option_is_refused_by_the_program
    FakeLLM.run(text: "unused") do |url, server|
      out, err, status = FakeLLM.tlruby(url, "--no-banners", "-p", "ping")

      assert_equal ["", 1], [out, status.exitstatus]
      assert_includes err, "Unknown option: --no-banners"
      assert_empty server.requests
    end
  end

  def test_print_mode_answers_as_without_the_option
    FakeLLM.run(text: "pong") do |url, _server|
      out, err, status = FakeLLM.tlruby(url, "--no-banner", "-p", "ping")

      assert_equal ["pong\n", "", 0], [out, err, status.exitstatus]
    end
  end

  private

  def banner?(screen) = screen.lines.any? { |line| line.include?("▀" * 12) }

  # A screen on a terminal where the light of the banner would move.
  def on_screen(*replies, args: ["--no-banner"], env: {}, **options)
    with_moving_terminal({ "COLORFGBG" => nil }.merge(env)) do |given|
      with_screen(*replies, args: args, env: given, **options) do |screen, server|
        ready(screen)
        yield screen, server
      end
    end
  end

  def leave(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # No byte is written for longer than from one glint of the banner to the next.
  def assert_still_from_now(screen)
    sleep patient(0.6)
    before = screen.bytes
    sleep 2.0

    assert_equal before, screen.bytes, "an idle new screen draws"
  end
end
