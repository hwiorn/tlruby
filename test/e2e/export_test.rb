# frozen_string_literal: true

require "test_helper"
require "support/session_files"
require "support/pty_screen"
require "support/timing"
require "support/tui_session"

# exe/tlruby on a terminal and on a command line, with a fake model server and
# a temporary HOME.
class ExportReachTest < Minitest::Test
  include SessionFiles
  include TUISession

  def test_export_on_the_screen_writes_the_page_and_says_where
    with_screen(says("the answer to keep")) do |screen, server, project|
      ready(screen)
      ask(screen, "keep this")
      answered(screen, "the answer to keep")
      ask(screen, "/export")
      screen.wait_for("Session exported to", "the session was not exported")
      screen.wait_for("Look at the file")
      page, = Dir.glob(File.join(project, "tlruby-session-*.html"))

      assert_includes File.read(page), "the answer to keep"
      assert_equal 1, server.requests.size, "the command went to the model"
      ask(screen, "/export #{File.basename(page)}")
      screen.wait_for("already exists")
    end
  end

  def test_export_from_the_command_line_needs_no_key_and_no_model
    Dir.mktmpdir("tlruby-export") do |home|
      FakeLLM.run(text: "never asked") do |url, server|
        path = write_session(File.join(home, "talk.jsonl"), header(home), said("a1", nil, "user", "no key here"))
        env = FakeLLM.environment(url, home).merge("ANTHROPIC_API_KEY" => nil, "OPENAI_API_KEY" => nil)
        out, err, status = Open3.capture3(env, FakeLLM::EXE, "--export", path, "out.html", stdin_data: "",
                                                                                          chdir: home)

        assert_equal ["", 0], [err, status.exitstatus], "the session was not exported"
        assert_includes out, File.join(File.realpath(home), "out.html")
        assert_includes File.read(File.join(home, "out.html")), "no key here"
        assert_empty server.requests
        refute_path_exists File.join(home, "talk.jsonl.lock")
      end
    end
  end
end
