# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/session/store"
require "support/saved_sessions"
require "support/tui_session"

# REQ-SESSION-6 with the real command in a terminal: /resume and -r find a
# session by what was said in it.
class SessionSearchEndToEndTest < Minitest::Test
  include TUISession
  include SavedSessions

  def with_sessions
    Dir.mktmpdir("tlruby-search-e2e") do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      saved_session(home, project, id: "01a9f3c2-0000-7000-8000-000000000001", asked: "tidy the parser",
                                   answer: "the tokenizer drops a \e]0;pwned\aquokka byte")
      saved_session(home, project, id: "02bb0000-0000-7000-8000-000000000002", asked: "write release notes",
                                   answer: "they mention the wombat")
      yield home, project
    end
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def test_resume_finds_a_session_by_what_was_said_and_opens_it
    with_sessions do |home, project|
      with_screen(says("and-more"), home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/resume")
        screen.wait_for("write release notes")
        screen.type("quokka")
        screen.wait_gone("write release notes")
        screen.wait_for("drops a", "where it matched never appeared")

        assert_includes screen.text, "tidy the parser"
        refute_includes screen.output, "\e]0;pwned"
        screen.key(:enter)
        screen.wait_gone("Resume session")
        ask(screen, "go on")
        answered(screen, "and-more")

        assert_includes server.requests.last.body, "tidy the parser"
        quit(screen)
      end
    end
  end

  def test_a_paste_into_the_list_of_dash_r_is_searched
    with_sessions do |home, project|
      with_screen(args: ["-r"], home: home, project: project) do |screen, _server|
        screen.wait_for("write release notes")
        screen.type("\e[200~\"mention the wombat\"\e[201~")
        screen.wait_gone("tidy the parser")
        screen.wait_for("they mention the wombat", "the pasted phrase was never searched")

        assert_includes screen.text, "write release notes"
        # Closing the list of -r chooses nothing, and the program ends.
        screen.key(:esc)
        screen.wait_for("No session selected")
        assert_equal 0, left(screen)
      end
    end
  end
end
