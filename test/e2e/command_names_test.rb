# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "json"
require "rbconfig"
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

  LIB = File.expand_path("../../lib", __dir__)

  # The body of a plugin that registers +commands+, each of which appends its
  # plugin, its name and its argument to +ran+. A tlruby with no commands for
  # plugins leaves them out, so what fails is what the user sees.
  def body(name, commands, ran, extra = "")
    registered = commands.map do |command|
      <<~RUBY
        context.command(#{command.inspect}, description: "#{name.capitalize} #{command}s") do |argument|
          File.write(#{ran.inspect}, "#{name}:#{command} \#{argument}\\n", mode: "a")
        end
      RUBY
    end
    "if context.respond_to?(:command)\n#{registered.join}end\n#{extra}"
  end

  def tool(name)
    <<~RUBY
      tool = Object.new
      tool.define_singleton_method(:name) { "#{name}_tool" }
      tool.define_singleton_method(:description) { "The tool of #{name}" }
      tool.define_singleton_method(:parameters) { { "type" => "object", "properties" => {} } }
      tool.define_singleton_method(:changed_path) { |_arguments| nil }
      tool.define_singleton_method(:prepare_arguments) { |arguments| arguments }
      tool.define_singleton_method(:execute) { |_arguments, signal: nil| TLRuby::Tools::Result.text("ok") }
      context.tool(tool)
    RUBY
  end

  # A program that is tlruby with the plugins of +bodies+, loaded in order.
  def program(home, bodies)
    files = bodies.map do |name, text|
      file = File.join(home, "plugin-#{name}.rb")
      File.write(file, "class #{name.capitalize}\n  def name = #{name.inspect}\n\n  def apply(context)\n" \
                       "#{text}  end\nend\n")
      [file, name.capitalize]
    end
    run = File.join(home, "run-tlruby")
    File.write(run, <<~RUBY)
      #!#{RbConfig.ruby}
      $LOAD_PATH.unshift #{LIB.inspect}
      require "tlruby"
      plugins = #{files.inspect}.map { |file, name| load(file) && Object.const_get(name).new }
      exit TLRuby::CLI.run(ARGV, plugins: plugins)
    RUBY
    File.chmod(0o700, run)
    run
  end

  def said(server) = JSON.generate(server.requests.last.json.fetch("messages").last)

  def ran(file) = File.exist?(file) ? File.readlines(file, chomp: true) : []

  def await_ran(screen, file, line)
    screen.wait_until("#{line.inspect} never ran: #{ran(file).inspect}") { ran(file).include?(line) }
  end

  def sent(screen, server, count)
    screen.wait_until("request #{count} was never sent") { server.requests.size >= count }
    answered(screen, "answer-#{count}")
  end

  def answers = (1..6).map { |number| says("answer-#{number}") }

  def leave(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def session(home, project, command: FakeLLM::EXE, &block)
    with_screen(*answers, command: command, env: { "CLAUDE_CONFIG_DIR" => nil }, home: home, project: project,
                          rows: 50, cols: 140, &block)
  end

  # allium:stable-plugin-command-names
  def test_caller_plugin_tools_still_follow_the_selected_tool_list
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, project])
      command = program(home, [["alpha", tool("alpha")]])
      { [] => true, ["--no-tools"] => false, ["--exclude-tools", "alpha_*"] => false,
        ["--no-builtin-tools"] => true }.each do |args, expected|
        with_screen(says("ok"), command: command, home: home, project: project, args: args) do |screen, server|
          ready(screen)
          ask(screen, "one")
          answered(screen, "ok")
          names = server.requests.first.json.fetch("tools", []).map { |item| item.fetch("name") }
          assert_equal expected, names.include?("alpha_tool"), "#{args.inspect}: #{names.inspect}"
          leave(screen)
        end
      end
    end
  end

  # allium:stable-plugin-command-names
  def test_each_qualified_plugin_name_calls_its_owner_in_either_load_order
    [%w[alpha beta], %w[beta alpha]].each do |order|
      ScreenFolder.make do |base|
        home, project = %w[home project].map { |name| File.join(base, name) }
        FileUtils.mkdir_p([home, project])
        marker = File.join(base, "ran")
        bodies = order.map do |name|
          [name, body(name, ["deploy", "#{name}-only"], marker, tool(name))]
        end
        session(home, project, command: program(home, bodies)) do |screen, server|
          ready(screen)
          first, second = order
          order.each do |name|
            ask(screen, "/#{name}:deploy by-long-name")
            await_ran(screen, marker, "#{name}:deploy by-long-name")
            ask(screen, "/#{name}-only mine")
            await_ran(screen, marker, "#{name}:#{name}-only mine")
          end
          ask(screen, "/deploy short")
          await_ran(screen, marker, "#{first}:deploy short")

          before = ran(marker)
          screen.type("/#{first}:dep")
          screen.wait_for("#{first.capitalize} deploys", "the short owner lost its qualified completion")
          screen.type("\t")
          input_shows(screen, "/#{first}:deploy")
          screen.type("\x15")
          assert_equal before, ran(marker), "completion ran a command"

          screen.type("/#{second}:dep")
          screen.wait_for("#{second.capitalize} deploys", "the displaced command is not offered")
          screen.type("\t")
          input_shows(screen, "/#{second}:deploy")
          ask(screen, " completed")
          await_ran(screen, marker, "#{second}:deploy completed")
          assert_empty server.requests, "a plugin command was sent to the model"

          ask(screen, "go")
          sent(screen, server, 1)
          tools = server.requests.first.json.fetch("tools").map { |one| one["name"] }
          assert_includes tools, "alpha_tool"
          assert_includes tools, "beta_tool"
          leave(screen)
        end
      end
    end
  end

  # allium:stable-plugin-command-names
  def test_plugin_commands_fit_between_user_skills_and_replaceable_built_ins
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      lay(home, ".tlruby/agent/prompts/report.md", "TEMPLATE-REPORT-BODY\n")
      lay(home, ".tlruby/agent/skills/pdf/SKILL.md", "---\ndescription: Does pdf.\n---\nUSER-PDF-STEPS\n")
      FileUtils.mkdir_p(project)
      marker = File.join(base, "ran")
      bodies = [["alpha", body("alpha", %w[status report pdf todo commit], marker)]]
      session(home, project, command: program(home, bodies)) do |screen, server|
        ready(screen)
        screen.wait_for("the built-in one is /tlruby:todo", "the replacement was not reported")
        assert_equal 1, screen.text.scan("the built-in one is /tlruby:todo").size

        # Core names win directly and as a follow-up.
        ask(screen, "/status")
        screen.wait_for(/Skills: \d+/)
        close_window(screen)
        screen.type("/status\e\r")
        screen.wait_for(/Skills: \d+/)
        close_window(screen)
        ask(screen, "/alpha:status long")
        await_ran(screen, marker, "alpha:status long")
        assert_equal ["alpha:status long"], ran(marker), "a plugin took a core command"

        # A template and a user skill come before the plugin.
        screen.type("/report")
        screen.wait_for("alpha:report", "the displaced long name is not listed")
        screen.wait_for("Alpha reports")
        screen.type("\x15")
        ask(screen, "/report")
        sent(screen, server, 1)
        assert_includes said(server), "TEMPLATE-REPORT-BODY"
        ask(screen, "/pdf")
        sent(screen, server, 2)
        assert_includes said(server), "USER-PDF-STEPS"
        ask(screen, "/alpha:pdf long")
        await_ran(screen, marker, "alpha:pdf long")

        # The plugin comes before a replaceable built-in and a shipped skill.
        ask(screen, "/todo short")
        await_ran(screen, marker, "alpha:todo short")
        ask(screen, "/commit short")
        await_ran(screen, marker, "alpha:commit short")
        assert_equal 2, server.requests.size
        screen.type("/tlruby:todo")
        screen.wait_for(/tlruby:todo .*text/, "the replaced built-in is not listed under its long name")
        screen.type("\x15")
        ask(screen, "/skill:commit")
        sent(screen, server, 3)
        leave(screen)
      end
    end
  end

  # allium:stable-plugin-command-names
  def test_unloading_a_winner_restores_the_previous_command_and_its_completion
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      marker = File.join(base, "ran")
      broken = File.join(home, "half.rb")
      lay(home, "half.rb", "class Half\n  def name = \"half\"\n\n  def apply(context)\n" \
                           "#{body('half', %w[deploy half-only], marker)}raise 'half-loaded'\n  end\nend\n")
      lay(home, ".tlruby/agent/settings.json", JSON.generate(plugins: [broken]))
      FileUtils.mkdir_p(project)
      drop = <<~RUBY
        context.command("drop", description: "Unloads alpha") { context.dispose } if context.respond_to?(:command)
      RUBY
      bodies = [["alpha", body("alpha", ["deploy"], marker, drop)], ["beta", body("beta", ["deploy"], marker)]]
      session(home, project, command: program(home, bodies)) do |screen, server|
        ready(screen)
        screen.wait_for("half-loaded", "the failed load was not said")
        ask(screen, "/deploy first")
        await_ran(screen, marker, "alpha:deploy first")
        ask(screen, "/drop")
        ask(screen, "/deploy second")
        await_ran(screen, marker, "beta:deploy second")

        3.times do
          screen.type("/dep")
          screen.wait_for("Beta deploys")
          assert_equal 1, screen.lines.grep(/\A\W*deploy\b.*Beta deploys/).size, "a live command is offered twice"
          refute_includes screen.text, "Alpha deploys", "a removed command is still offered"
          refute_includes screen.text, "Half deploys", "a failed load left a command behind"
          screen.type("\x15")
          screen.wait_gone("Beta deploys")
        end
        assert_equal ["alpha:deploy first", "beta:deploy second"], ran(marker), "completion ran a handler"

        ask(screen, "/alpha:deploy gone")
        sent(screen, server, 1)
        assert_includes said(server), "/alpha:deploy gone"
        leave(screen)
      end
    end
  end

  # allium:stable-plugin-command-names
  def test_a_reserved_or_invalid_plugin_name_never_takes_a_protected_command
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      marker = File.join(base, "ran")
      plugins = { "good" => ["good", "deploy"], "skill" => ["skill", "pdf"], "tlruby" => ["tlruby", "model"],
                  "prompt" => ["prompt", "report"], "mcp" => ["mcp", "steal"], "colon" => ["a:b", "steal"],
                  "control" => ["evil\e[31mSPOOF", "steal"], "twin" => ["good", "deploy"] }.map do |file, (name, command)|
        path = File.join(home, "#{file}.rb")
        note = file == "twin" ? "twin" : name
        lay(home, "#{file}.rb", <<~RUBY)
          TLRuby.plugin(#{name.inspect}) do |context|
            if context.respond_to?(:command)
              context.command(#{command.inspect}, description: "A command") do |_argument|
                File.write(#{marker.inspect}, #{"#{note}\n".inspect}, mode: "a")
              end
            end
          end
        RUBY
        path
      end
      lay(home, ".tlruby/agent/settings.json", JSON.generate(plugins: plugins))
      lay(home, ".tlruby/agent/prompts/report.md", "TEMPLATE-REPORT-BODY\n")
      lay(home, ".tlruby/agent/skills/pdf/SKILL.md", "---\ndescription: Does pdf.\n---\nUSER-PDF-STEPS\n")
      FileUtils.mkdir_p(project)
      session(home, project) do |screen, server|
        ready(screen)
        ask(screen, "/good:deploy")
        await_ran(screen, marker, "good")
        ask(screen, "/skill:pdf")
        sent(screen, server, 1)
        assert_includes said(server), "USER-PDF-STEPS"
        ask(screen, "/prompt:report")
        sent(screen, server, 2)
        assert_includes said(server), "TEMPLATE-REPORT-BODY"
        ask(screen, "/tlruby:model")
        screen.wait_for("Select model")
        screen.key(:esc)
        screen.wait_gone("Select model")
        ask(screen, "/mcp:steal")
        ask(screen, "/a:b:steal")
        sent(screen, server, 3)

        assert_equal ["good"], ran(marker), "a reserved, invalid or second plugin of a name took a command"
        refute_includes screen.output, "\e[31mSPOOF"
        leave(screen)
      end
    end
  end

  # ledger: REQ-SKILL-8 reach
  # ledger: REQ-TUI-16 reach
  # allium:stable-plugin-command-names
  def test_every_name_is_listed_and_calls_what_it_says
    ScreenFolder.make do |base|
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
        screen.wait_for("prompt template · Usage: /pdf · ~/.tlruby/agent/prompts/pdf.md")
        screen.type("\x15")
        screen.wait_gone("(tlruby) Does pdf")
        screen.type("/tlruby:co")
        screen.wait_for("built-in · Usage: /tlruby:copy")
        screen.type("\x15")
        screen.wait_gone("built-in · Usage: /tlruby:copy")
        ask(screen, "/tlruby:copy")
        screen.wait_for("Nothing to copy yet.")

        lines = ["/prompt:model a", "/pdf b", "/prompt:pdf c", "/copy e", "/skill:pdf d"]
        lines.zip(%w[one two three four five]) do |line, word|
          ask(screen, line)
          answered(screen, "#{word}-done")
        end
        sent = server.requests.map(&:last_said)

        assert_equal ["Template model a.", "Template pdf b.", "Template pdf c.", "Template copy e."], sent.first(4)
        assert_match(/\A<skill name="pdf" location=.*Steps of pdf\.\n<\/skill>\n\nd\z/m, sent.last)
        screen.key(:ctrl_c)
        screen.key(:ctrl_d)
        assert_equal 0, left(screen)
      end
    end
  end
end
