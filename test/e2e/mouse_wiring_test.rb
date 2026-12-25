# frozen_string_literal: true

require "test_helper"
require "json"
require "support/tui_session"

# The pointer in a real terminal: asked for, read, and given back. Nothing here
# copies, so the clipboard of whoever runs the tests is left alone.
class MouseWiringTest < Minitest::Test
  include TUISession

  # Button and drag reports on, as ratatui-rb asks for them.
  ASKED = "\e[?1002h"
  GIVEN_BACK = "\e[?1002l"
  WHEEL_UP = "\e[<64;5;5M"

  def wheel_and_quit(settings)
    Dir.mktmpdir("tlruby-mouse") do |home|
      agent = File.join(home, ".tlruby", "agent")
      FileUtils.mkdir_p(agent, mode: 0o700)
      File.write(File.join(agent, "settings.json"), JSON.generate(settings), perm: 0o600)
      with_screen(says((1..60).map { |number| "row-#{number}\n" }.join), home: home) do |screen, _server|
        ready(screen)
        ask(screen, "count")
        answered(screen, "row-60")
        yield screen
        screen.key(:ctrl_c)
        screen.key(:ctrl_c)
        screen.wait_until("the screen did not close") { !screen.alternate? }
        return screen.output
      end
    end
  end

  def test_the_wheel_scrolls_and_the_pointer_is_given_back_at_the_end
    output = wheel_and_quit({}) do |screen|
      5.times { screen.type(WHEEL_UP) }
      screen.wait_gone("row-60")
    end

    assert_includes output, ASKED
    assert_operator output.rindex(GIVEN_BACK).to_i, :>, output.rindex(ASKED), "the pointer was not given back"
  end

  def test_the_pointer_is_not_asked_for_when_the_settings_say_no
    output = wheel_and_quit({ "mouse" => false }) do |screen|
      refute_includes screen.text, "copy"
    end

    refute_includes output, ASKED
  end
end
