# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require_relative "../support/tui_session"

# Diffs as the real program draws them on a terminal: after an edit, in the
# answer, in what a ! line printed, in the exported file and once the session
# is opened again.
class DiffViewEndToEndTest < Minitest::Test
  include TUISession

  ADDED = [108, 184, 140].freeze
  REMOVED = [211, 98, 117].freeze
  CTRL_O = "\x0F"
  ENV_DARK = { "COLORTERM" => "truecolor", "COLORFGBG" => "15;0" }.freeze

  def test_the_diffs_of_a_session_are_coloured_exported_and_shown_again
    ScreenFolder.make do |base|
      home = File.join(base, "home")
      project = File.join(base, "project")
      FileUtils.mkdir_p([home, project])
      prepare(project)
      work(home, project)
      assert_exported(File.join(project, "out.html"))
      reopen(home, project)
    end
  end

  private

  def prepare(project)
    File.write(File.join(project, "notes.txt"), "one\nalpha beta gamma\nthree\n")
    File.write(File.join(project, "old.txt"), "same\nleft side\n")
    File.write(File.join(project, "new.txt"), "same\nright side\n")
  end

  def work(home, project)
    edit = ["t1", "edit", { path: "notes.txt", edits: [{ oldText: "beta", newText: "delta" }] }]
    replies = [calls(edit), says("```diff\n-from the model\n+for the reader\n```\n")]
    with_screen(*replies, env: ENV_DARK, home: home, project: project, rows: 40) do |screen, server|
      ready(screen)
      ask(screen, "고쳐 줘")
      allow_once(screen, edit)
      screen.wait_for("+for the reader", "the answer never came")

      assert_coloured(screen, "-2 alpha beta gamma" => REMOVED, "+2 alpha delta gamma" => ADDED,
                              "-from the model" => REMOVED, "+for the reader" => ADDED)
      assert_match(/edit (?:[\d.]+m?s )?notes\.txt  \+1 -1/, screen.text)
      assert_includes screen.output, "38;2;#{ADDED.join(";")}"
      assert_includes screen.output, "38;2;#{REMOVED.join(";")}"
      sent = server.requests.last.json.fetch("messages").last.fetch("content").first.fetch("content")
      assert_equal "Successfully replaced 1 block(s) in notes.txt.", sent, "the model is told as before"
      shell(screen)
      export(screen, File.join(project, "out.html"))
      quit(screen)
    end
  end

  def shell(screen)
    ask(screen, "!diff -u old.txt new.txt")
    screen.wait_for("+right side", "the output of the command never came")
    # The export holds what the command gave only once it has ended.
    screen.wait_for(/(?:ran|err) .*diff -u old\.txt new\.txt/, "the command never ended")
    assert_coloured(screen, "-left side" => REMOVED, "+right side" => ADDED)
    screen.type(CTRL_O)
    screen.wait_for("--- old.txt", "Ctrl+O did not open the output")
    assert_coloured(screen, "-left side" => REMOVED, "+right side" => ADDED)
    screen.type(CTRL_O)
    screen.wait_until("Ctrl+O did not close the output") { !screen.text.include?("--- old.txt") }
  end

  def export(screen, path)
    ask(screen, "/export out.html")
    screen.wait_until("the session was never exported") { File.file?(path) }
  end

  def assert_exported(path)
    page = File.read(path, encoding: Encoding::UTF_8)

    assert_includes page, '<span class="removed_word">beta</span>'
    assert_includes page, '<span class="added_word">delta</span>'
    assert_includes page, '<span class="removed">-left side</span>'
    assert_includes page, '<span class="added">+right side</span>'
  end

  def reopen(home, project)
    with_screen(env: ENV_DARK, args: ["--continue"], home: home, project: project, rows: 40) do |screen, *|
      screen.wait_for("+right side", "the session was not opened again")

      assert_coloured(screen, "-2 alpha beta gamma" => REMOVED, "+2 alpha delta gamma" => ADDED,
                              "-left side" => REMOVED, "+right side" => ADDED)
      assert_match(/edit (?:[\d.]+m?s )?notes\.txt  \+1 -1/, screen.text)
      quit(screen)
    end
  end

  def assert_coloured(screen, rows)
    rows.each do |text, rgb|
      screen.wait_until("#{text.inspect} is not on the screen in #{rgb}") do
        row = screen.row_of(text)
        row && screen.styled.fetch(row).fetch(screen.lines.fetch(row).index(text))[1].fg == rgb
      end
    end
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end
end
