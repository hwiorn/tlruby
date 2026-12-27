# frozen_string_literal: true

require "test_helper"
require "support/tui_session"
require "tlruby/tui/app"

# ledger: REQ-INLINE-1. Exercise the real executable with the shell still present.
class InlineTest < Minitest::Test
  include TUISession

  REGULAR = %w[--tui-mode regular].freeze
  UP = "\e[5\x7e"
  DOWN = "\e[6\x7e"
  FIND = "\e[102;6u"
  RETURN = "Esc to return"

  def primary(screen)
    screen.wait_until("regular editor missing") do
      raise Minitest::Assertion, screen.output if screen.output.match?(/DONE|STOPPED/) && !screen.paste? && screen.output.include?("Error:")

      !screen.alternate? && screen.paste? && screen.text.include?("───")
    end
  end

  def finish(screen)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def test_only_regular_selects_inline_and_bad_values_fail_before_open
    with_screen do |screen|
      ready(screen)
      finish(screen)
    end
    [%w[--tui-mode], %w[--tui-mode mystery]].each do |args|
      with_screen(args: args) do |screen|
        refute_equal 0, left(screen)
        assert_includes screen.output, "--tui-mode"
        refute_includes screen.output, "\e[?1049h"
        refute_includes screen.output, "\e[?2004h"
      end
    end
    with_screen(args: REGULAR) do |screen|
      primary(screen)
      refute_includes screen.output, "\e[?1049h"
      refute_includes screen.output, "\e[2J"
      assert_includes screen.text, "▓"
      assert_includes screen.text, "claude-opus"
      finish(screen)
    end
  end

  def test_regular_opens_the_same_compressed_history_and_esc_returns
    answer = (1..560).map { |n| "memo-#{n.to_s.rjust(4, "0")}" }.join("\n")
    with_screen(says("tiny-sentinel"), says(answer), args: REGULAR + ["--no-banner"]) do |screen|
      primary(screen)
      [UP, DOWN].each do |key|
        screen.type(key)
        screen.wait_for(RETURN)
        assert screen.alternate?
        screen.key(:esc)
        primary(screen)
      end
      ask(screen, "first")
      answered(screen, "tiny-sentinel")
      screen.type(DOWN)
      screen.wait_for(RETURN)
      assert_includes screen.text, "tiny-sentinel"
      screen.key(:esc)
      primary(screen)
      ask(screen, "long")
      answered(screen, "memo-0560")
      screen.type(UP)
      screen.wait_for(RETURN)
      screen.wait_gone("memo-0560")
      screen.type(FIND)
      screen.wait_for("Find:")
      screen.type("memo-0008")
      screen.wait_for("1/1")
      screen.wait_for("memo-0008")
      screen.key(:esc)
      screen.wait_gone("Find:")
      assert screen.alternate?
      # Two distinct presses outside the plain terminal hold window.
      sleep 0.12
      screen.key(:esc)
      primary(screen)
      finish(screen)
      assert_equal (1..560).to_a, screen.primary.scan(/memo-(\d+)/).flatten.map(&:to_i)
      assert_equal 1, screen.primary.scan("tiny-sentinel").size
    end
  end

  def test_viewer_esc_respects_the_active_dialog_and_keeps_the_live_turn
    first = (1..55).map { |n| "anchor-#{n}" }.join("\n")
    with_screen(says(first), says("new-answer", " still-running", " now-finished", pause: 0.45),
                args: REGULAR) do |screen, server|
      primary(screen)
      ask(screen, "first")
      answered(screen, "anchor-55")
      ask(screen, "next")
      screen.type("draft")
      input_shows(screen, "draft")
      screen.type(UP)
      screen.wait_for(RETURN)
      anchor = screen.text[/anchor-\d+/]
      refute_nil anchor
      screen.wait_for("New messages")
      assert_includes screen.text, anchor
      screen.type(FIND)
      screen.wait_for("Find:")
      screen.key(:esc)
      screen.wait_gone("Find:")
      assert screen.alternate?
      # Two distinct presses outside the plain terminal hold window.
      sleep 0.12
      screen.key(:esc)
      primary(screen)
      input_shows(screen, "draft")
      answered(screen, "now-finished")
      screen.wait_for("Done")
      assert_equal 2, server.requests.size
      screen.key(:ctrl_c)
      screen.wait_until("draft not cleared") { screen.input_lines.join.empty? }
      finish(screen)
      assert_equal 1, screen.primary.scan("now-finished").size
    end

    with_screen(says("harmless\e[?1049h\e]52;c;YQ==\a-safe"),
                calls(["x", "bash", { command: "touch forbidden" }]), says("refused-ok"),
                args: REGULAR, rows: 42) do |screen, _, project|
      primary(screen)
      ask(screen, "control")
      answered(screen, "safe")
      refute_includes screen.output, "\e[?1049h"
      refute_includes screen.output, "\e]52;c;YQ=="
      ask(screen, "tool")
      screen.wait_for("touch forbidden")
      screen.wait_until("approval did not default to No") { marked_choice(screen) == "No" }
      sleep Patience.patient(QUIET_PASSED)
      screen.type(UP)
      screen.key(:esc)
      answered(screen, "refused-ok")
      refute screen.alternate?
      refute File.exist?(File.join(project, "forbidden"))
      finish(screen)
    end
  end

  def test_reopening_does_not_repeat_committed_rows_or_leave_terminal_modes
    answer = (1..300).map { |n| "sealed-#{n}!" }.join("\n")
    with_screen(says(answer), args: REGULAR, shell: PTYScreen::JOB_SHELL) do |screen|
      primary(screen)
      ask(screen, "many")
      answered(screen, "sealed-300!")
      screen.type("draft")
      input_shows(screen, "draft")
      2.times do |i|
        screen.resize(86 + i, 24 + i)
        screen.type(UP)
        screen.wait_for(RETURN)
        screen.key(:esc)
        primary(screen)
      end
      screen.key(:ctrl_z)
      screen.wait_for("STOPPED")
      screen.wait_until("shell settings not restored") { screen.restored? }
      screen.type("\r")
      primary(screen)
      input_shows(screen, "draft")
      screen.key(:ctrl_c)
      screen.wait_until("draft not cleared") { screen.input_lines.join.empty? }
      finish(screen)
      assert_equal (1..300).to_a, screen.primary.scan(/sealed-(\d+)!/).flatten.map(&:to_i)
    end
  end

  def test_finished_output_yields_between_batches_and_starts_over_only_on_replacement
    transcript = TLRuby::TUI::Transcript.new(TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({})))
    transcript.said(:note, (1..700).map { |i| "sealed-row-#{i}\n" }.join)
    delivered = []
    append = ->(rows) { rows.each { |runs| delivered << runs.map(&:first).join.strip } }
    transcript.inline(80, true, &append)
    count = delivered.size
    assert_operator count, :>, 0
    assert_operator count, :<, 700
    transcript.inline(100, false, &append)
    assert_equal count, delivered.size
    20.times { transcript.inline(65, true, &append) }
    assert_equal (1..700).map { |i| "sealed-row-#{i}" }, delivered.reject(&:empty?)
    transcript.clear
    transcript.said(:note, "new-conversation\n")
    transcript.inline(55, true, &append)
    assert_equal "new-conversation", delivered.last
  end

  def test_an_unchanged_frame_writes_nothing_and_wide_cells_keep_one_position
    ScreenFolder.make do |folder|
      path = File.join(folder, "same_frame")
      source = File.expand_path("../../lib/tlruby/tui/screen", __dir__)
      File.write(path, <<~'SOURCE'.sub("SCREEN_PATH", source.inspect), perm: 0o755)
        #!/usr/bin/env ruby
        require SCREEN_PATH
        screen = TLRuby::TUI::Screen.new(ENV, regular: true)
        begin
          screen.open
          2.times do
            screen.draw do |frame|
              frame.render_widget(Ratatui::Line.new([Ratatui::Span.raw("가B")]), Ratatui::Rect.new(0, 0, 4, 1))
              TLRuby::TUI::Inline.cursor(frame, 3, 0)
            end
            STDOUT.write("<frame>")
            STDOUT.flush
          end
        ensure
          screen.close
        end
      SOURCE
      with_screen(command: path, env: { "TLRUBY_NO_KEYBOARD_QUERY" => "1" }) do |screen|
        assert_equal 0, left(screen), screen.output
        assert_includes screen.output, "가B"
        assert_includes screen.output, "<frame><frame>"
      end
    end
  end

  def test_terminal_switch_interrupted_after_entering_alternate_restores_the_shell
    ScreenFolder.make do |folder|
      path = File.join(folder, "switch_failure.rb")
      inline = File.expand_path("../../lib/tlruby/tui/inline", __dir__)
      File.write(path, <<~SOURCE)
        require #{inline.inspect}
        module BrokenSwitch
          def emit(bytes)
            super
            raise TLRuby::TUI::Inline::Failure if bytes.include?("\\e[?1049h")
          end
        end
        TLRuby::TUI::Inline.prepend(BrokenSwitch)
      SOURCE
      with_screen(args: REGULAR, env: { "RUBYOPT" => "-r#{path}" }) do |screen|
        primary(screen)
        screen.type(UP)
        refute_equal 0, left(screen)
        assert_includes screen.output, "Cannot switch the regular terminal"
        assert_includes screen.output, "\e[?1049l"
      end
    end
  end

  def test_a_finished_shell_command_is_kept_even_before_the_first_model_message
    with_screen(args: REGULAR) do |screen, server|
      primary(screen)
      ask(screen, "!printf 'shell-''sentinel'")
      commands_done(screen)
      screen.wait_for("shell-sentinel")
      finish(screen)
      assert_empty server.requests
      assert_equal 1, screen.primary.scan("shell-sentinel").size
      refute_includes screen.primary, "▓"
    end
  end

  def test_hangup_ends_the_primary_editor_and_history_viewer_quietly
    [false, true].each do |viewer|
      with_screen(args: REGULAR, shell: nil) do |screen|
        primary(screen)
        if viewer
          screen.type(UP)
          screen.wait_for(RETURN)
        end
        status = screen.hang_up
        assert_equal 129, status.exitstatus, status.inspect
      end
    end
  end

  def test_external_editor_restores_the_live_primary_draft
    editor = File.expand_path("../support/tui_editor", __dir__)
    with_screen(args: REGULAR, env: { "EDITOR" => editor }) do |screen|
      primary(screen)
      screen.type("draft")
      input_shows(screen, "draft")
      screen.key(:ctrl_g)
      input_shows(screen, "draft edited")
      assert screen.paste?
      refute screen.alternate?
      screen.key(:ctrl_c)
      screen.wait_until("draft not cleared") { screen.input_lines.join.empty? }
      finish(screen)
    end
  end

  def test_an_unavailable_inline_screen_reports_the_failure_and_restores_the_shell
    ScreenFolder.make do |folder|
      path = File.join(folder, "no_memory_terminal.rb")
      File.write(path, <<~SOURCE)
        require "ratatui"
        Ratatui::Terminal.define_singleton_method(:test) { |*| raise "unavailable" }
      SOURCE
      with_screen(args: REGULAR, env: { "RUBYOPT" => "-r#{path}" }) do |screen|
        refute_equal 0, left(screen)
        assert_includes screen.output, "regular terminal"
        refute_includes screen.output, "\e[?1049l"
      end
    end
  end
end
