# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "support/tui_session"

# The real program on a terminal with names that clash: what the list shows, and
# what each name sends.
class CommandNamesEndToEndTest < Minitest::Test
  include TUISession

  def lay(folder, path, content)
    target = File.join(folder, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  def said(request)
    content = request.json.fetch("messages").last.fetch("content")
    content.is_a?(String) ? content : content.filter_map { |block| block["text"] }.join
  end

  # ledger: REQ-SKILL-8 reach
  # ledger: REQ-TUI-16 reach
  def test_every_name_is_listed_and_calls_what_it_says
    Dir.mktmpdir("tlruby-names") do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, File.join(project, ".git")])
      lay(home, ".tlruby/agent/prompts/model.md", "Template model $1.")
      lay(home, ".tlruby/agent/prompts/pdf.md", "Template pdf $1.")
      lay(home, ".tlruby/agent/prompts/copy.md", "Template copy $1.")
      lay(home, ".tlruby/agent/skills/pdf/SKILL.md", "---\ndescription: Does pdf.\n---\nSteps of pdf.\n")
      replies = %w[one two three four five].map { |word| says("#{word}-done") }

      with_screen(*replies, env: { "CLAUDE_CONFIG_DIR" => nil }, home: home, project: project,
                            rows: 50, cols: 120) do |screen, server|
        screen.wait_for("run the prompt template model as /prompt:model")
        screen.wait_for("run the skill pdf as /skill:pdf")
        screen.wait_for("the built-in one is")
        screen.type("/pd")
        screen.wait_for(/skill:pdf +\(tlruby\) Does pdf/)
        assert_match(/^\s*(?:→ )?pdf +Template pdf/, screen.text)
        screen.wait_for("prompt template · /pdf · ~/.tlruby/agent/prompts/pdf.md")
        screen.type("\x15")
        screen.wait_gone("(tlruby) Does pdf")
        screen.type("/tlruby:co")
        screen.wait_for("built-in · /tlruby:copy")
        screen.type("\x15")
        screen.wait_gone("built-in · /tlruby:copy")
        ask(screen, "/tlruby:copy")
        screen.wait_for("No agent messages to copy yet.")

        lines = ["/prompt:model a", "/pdf b", "/prompt:pdf c", "/copy e", "/skill:pdf d"]
        lines.zip(%w[one two three four five]) do |line, word|
          ask(screen, line)
          answered(screen, "#{word}-done")
        end
        sent = server.requests.map { |request| said(request) }

        assert_equal ["Template model a.", "Template pdf b.", "Template pdf c.", "Template copy e."], sent.first(4)
        assert_match(/\A<skill name="pdf" location=.*Steps of pdf\.\n<\/skill>\n\nd\z/m, sent.last)
        screen.key(:ctrl_c)
        screen.key(:ctrl_d)
        assert_equal 0, left(screen)
      end
    end
  end
end
