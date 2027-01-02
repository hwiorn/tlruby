# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "fileutils"
require "support/homes"
require "support/system_motion"
require "support/tui_session"

# Effects of Ruby plugins drawn by the real program in a real terminal.
class PluginEffectsEndToEndTest < Minitest::Test
  include Homes
  include TUISession
  include SystemMotion

  LIB = File.expand_path("../../lib", __dir__)

  # A program that is tlruby with the plugin classes of the files it is given.
  def program(*sources)
    files = sources.map.with_index do |(name, body), at|
      put("mods/#{at}-#{name}.rb", <<~RUBY)
        class #{name.capitalize}
          def name = #{name.inspect}

          def apply(context)
            #{body}
          end
        end
      RUBY
    end
    put("run-tlruby", <<~RUBY, mode: 0o700)
      #!#{RbConfig.ruby}
      $LOAD_PATH.unshift #{LIB.inspect}
      require "tlruby"
      plugins = #{files.inspect}.map do |file|
        load file
        Object.const_get(File.basename(file, ".rb").split("-", 2).last.capitalize).new
      end
      exit TLRuby::CLI.run(ARGV, plugins: plugins)
    RUBY
  end

  def sleeping = calls(["c1", "bash", { command: "sleep 30" }])

  def running(screen)
    ready(screen)
    ask(screen, "wait")
    allow_once(screen, "sleep 30")
    screen.wait_for(/ run .*sleep 30/)
  end

  def quit(screen)
    screen.key(:esc)
    screen.wait_for("Operation aborted")
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def status_row(screen) = screen.lines[-2]

  # How the cells of +text+ in the status row are coloured.
  def pens(screen, text)
    row = screen.styled[-2]
    start = row.map(&:first).join.index(text)
    start ? row[start, text.size].map(&:last) : nil
  end

  def samples(screen, text)
    8.times.map do
      sleep 0.15
      pens(screen, text)
    end.uniq
  end

  def moving(extra = {}, **options, &block)
    with_moving_terminal(extra) { |env| with_screen(sleeping, env: env, home: @home, **options, &block) }
  end

  # allium:plugin-effect-and-still-fallback
  def test_a_ruby_effect_appears_only_at_its_attached_point_and_state
    mod = program(["shine", <<~RUBY])
      context.effect(:shine) { |scene| [["MARK-\#{scene.state}", :tool]] }
      context.animate(:status_words, effect: :shine, state: :working)
    RUBY
    moving(command: mod) do |screen, _server|
      ready(screen)
      refute_includes screen.text, "MARK-", "the effect showed before its state"
      ask(screen, "wait")
      allow_once(screen, "sleep 30")
      screen.wait_for("MARK-working", "the effect did not show in its state")
      assert_includes status_row(screen), "MARK-working"
      assert_equal 1, screen.text.scan("MARK-").size, "the effect showed at a neighbouring point:\n#{screen.text}"
      screen.key(:esc)
      screen.wait_for("Operation aborted")
      screen.wait_gone("MARK-")
      screen.key(:ctrl_c)
      screen.key(:ctrl_d)
      assert_equal 0, left(screen)
    end
  end

  # allium:plugin-effect-and-still-fallback
  def test_a_raising_effect_leaves_a_still_indicator_and_the_session_running
    mod = program(["broken", <<~RUBY], ["steady", <<~OTHER])
      context.screen.effect(:status_words) { |_scene| raise "effect-boom" }
    RUBY
      context.screen.effect(:tool_icon) { |_scene| [["Z", :tool]] }
    OTHER
    moving(command: mod, rows: 30, cols: 120) do |screen, _server|
      running(screen)
      screen.wait_for("effect-boom", "the failure was not said")
      assert_match(/broken.*status_words|status_words.*broken/, screen.text.tr("\n", " "),
                   "the failure does not name the plugin and point")
      screen.wait_until("the other effect stopped working") { screen.lines.grep(/Z run .*sleep 30/).any? }
      words = "Running bash"
      screen.wait_until("the still words never showed") { pens(screen, words) }
      assert_equal 1, samples(screen, words).size, "the failed indicator still moves"
      screen.type("typed-after-failure")
      input_shows(screen, "typed-after-failure")
      screen.key(:ctrl_c)
      quit(screen)
    end
  end

  # allium:plugin-effect-and-still-fallback
  def test_invalid_or_slow_drawings_fall_back_without_moving_the_rest_of_the_row
    cases = {
      "shape" => ["status_words", "42"],
      "control" => ["status_words", '[["\e]0;pwned\aCTRL", :tool]]'],
      "widechar" => ["tool_icon", '[["\u6F22\u6F22", :tool]]'],
      "toowide" => ["tool_icon", '[["AB", :tool]]'],
      "slow" => ["status_words", 'sleep(0.05) && [["SLOW", :tool]]']
    }
    cases.each do |label, (point, drawing)|
      mod = program(["bad", "context.screen.effect(:#{point}) { |_scene| #{drawing} }"],
                    ["good", 'context.screen.effect(:banner) { |_scene| [[["KEPT-BANNER", :tool]]] }'])
      moving(command: mod, rows: 30, cols: 120) do |screen, _server|
        screen.wait_for("KEPT-BANNER", "#{label}: another plugin's slot was lost")
        running(screen)
        sleep 0.6

        assert_includes status_row(screen), "esc to interrupt", "#{label}: the status row was damaged"
        assert screen.lines.grep(/ run .*sleep 30/).any?, "#{label}: the tool row was damaged"
        refute_includes screen.output, "\e]0;pwned", "#{label}: a control sequence reached the terminal"
        refute_match(/sleep 30 +AB/, screen.text, "#{label}: a wider icon moved the row")
        if point == "status_words" && label != "control"
          assert_includes status_row(screen), "Running bash", "#{label}: no local fallback"
          assert_equal 1, samples(screen, "Running bash").size, "#{label}: the fallback still moves"
        end
        quit(screen)
      end
    end
  end

  # allium:plugin-effect-and-still-fallback
  def test_motion_limits_and_unload_still_belong_to_the_screen
    mod = program(["alpha", <<~RUBY], ["beta", <<~OTHER])
      context.screen.effect(:status_words) { |_scene| [["ALPHA-MARK", :tool]] }
    RUBY
      context.screen.effect(:status_words) { |_scene| [["BETA-MARK", :tool]] }
      context.on("tool_call") do |_event|
        context.dispose
        nil
      end
    OTHER
    with_moving_terminal do |env|
      with_screen(sleeping, command: mod, env: env, home: @home) do |screen, _server|
        ready(screen)
        ask(screen, "go")
        allow_once(screen, "sleep 30")
        screen.wait_for(/ run .*sleep 30/)
        screen.wait_for("ALPHA-MARK", "the previous registration did not come back")
        refute_includes status_row(screen), "BETA-MARK"
        quit(screen)
      end
    end

    clock = program(["clock", <<~RUBY])
      context.screen.restyle(:status_words, period: 0.05)
      context.screen.effect(:status_words) do |scene|
        [["AT-\#{scene.at ? format("%.1f", scene.at) : "nil"}", :tool]]
      end
    RUBY
    put(".tlruby/agent/settings.json", { motion: "off" })
    moving(command: clock) do |screen, _server|
      running(screen)
      screen.wait_for("esc to interrupt")
      sleep 0.5
      screen.wait_for("AT-nil")
      # The seconds of the command are told, and nothing else moves: a period of
      # 0.05 would draw twenty times.
      before = screen.bytes
      sleep 1.0
      assert_operator screen.bytes - before, :<, 400, "a plugin re-enabled motion that is off"
      refute_match(/AT-\d/, screen.text, "a plugin was given time with motion off")
      quit(screen)
    end

    FileUtils.rm_f(File.join(@home, ".tlruby/agent/settings.json"))
    with_stilled_terminal do |env|
      with_screen(sleeping, command: clock, env: env, home: @home) do |screen, _server|
        running(screen)
        screen.wait_for("esc to interrupt")
        sleep 0.5
        screen.wait_for("AT-nil")
        refute_match(/AT-\d/, screen.text, "a plugin was given time where less motion is asked for")
        quit(screen)
      end
    end

    moving({ "SSH_CONNECTION" => "10.0.0.1 1 10.0.0.2 22" }, command: clock) do |screen, _server|
      running(screen)
      sleep 0.5
      screen.wait_for(/AT-\d/)
      before = screen.output.scan("\e[?2026h").size
      sleep 2.0

      assert_operator screen.output.scan("\e[?2026h").size - before, :<=, 31, "the SSH frame cap was broken"
      quit(screen)
    end
  end
end
