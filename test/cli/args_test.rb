# frozen_string_literal: true

# The option cases are ported from Pi (packages/coding-agent/test/args.test.ts
# at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "pty"
require "test_helper"
require "support/fake_llm"
require "support/pty_screen"
require "tlruby"

class ArgsTest < Minitest::Test
  # Options and commands Pi has and tlruby does not.
  LATER = [["--models", "a,b"], ["--list-models"], ["-e", "x.ts"],
           ["--extension", "x.ts"], ["--skill", "x"], ["--prompt-template", "x"], ["--theme", "dark"],
           ["-a"], ["--approve"]].freeze
  VALUE_OPTIONS = %w[--provider --model --api-key --system-prompt --append-system-prompt --session --session-id
                     --fork --session-dir --tools -t --exclude-tools -xt --thinking --tui-mode].freeze
  SUPPORTED = %w[--print --continue --mode --provider --model --api-key --system-prompt --append-system-prompt
                 --name --no-session --session --session-id --fork --session-dir --tools --exclude-tools
                 --no-tools --no-builtin-tools --thinking --no-context-files --no-approve --offline --verbose
                 --help --version --acp --no-skills --no-prompt-templates --no-banner --tui-mode].freeze

  def parse(*argv) = TLRuby::CLI::Args.parse(argv)

  def parsed(*argv)
    args = parse(*argv)
    assert_equal [], args.errors, argv.inspect
    args
  end

  def assert_error(message, *argv)
    assert_includes parse(*argv).errors, message, argv.inspect
  end

  # Runs the real command, which must fail before it asks anything.
  def assert_stops(*argv, stderr:, **options)
    FakeLLM.run(text: "unused") do |url, server|
      out, err, status = FakeLLM.tlruby(url, *argv, **options)

      assert_equal ["", stderr, 1], [out, err, status.exitstatus], argv.inspect
      assert_empty server.requests
    end
  end

  def test_an_unsupported_option_is_refused_by_name
    out, err, status = FakeLLM.tlruby("http://127.0.0.1:1", "--theme", "dark", "-p", "x")

    refute status.success?, "unsupported option was accepted"
    assert_equal ["", "Error: --theme is not supported by tlruby yet\n"], [out, err],
                 "unsupported option was accepted or refused without its name"
  end

  def test_use_theme_takes_a_name_as_the_setting_does_and_warns_of_any_other
    assert_equal "light", parsed("--use-theme", "light").use_theme
    assert_equal "system", parsed("--use-theme", "light/dark").use_theme
    assert_nil parsed.use_theme
    unknown = parsed("--use-theme", "purple")

    assert_nil unknown.use_theme
    assert_equal [%(Invalid theme "purple". Valid values: #{TLRuby::ThemeName::ALL.join(", ")})], unknown.warnings
    assert_includes parse("--use-theme").errors, "--use-theme requires a value"
  end

  def test_every_pi_option_without_support_is_named
    LATER.each do |argv|
      errors = parse(*argv, "-p", "hi").errors

      assert_equal 1, errors.size, argv.inspect
      assert errors.first.start_with?("#{argv.first} is not supported by tlruby yet"), errors.first
    end
  end

  def test_mode_rpc_is_rejected_and_points_to_acp
    args = parse("--mode", "rpc")

    assert_nil args.mode
    assert_equal 1, args.errors.size
    assert_includes args.errors.first, "--mode rpc"
    assert_includes args.errors.first, "--acp"
    refute_match(/\byet\b|\bPi\b/i, args.errors.first)
  end

  def test_mcp_receives_literal_arguments_and_uses_the_selected_profile
    literal = %w[add name -- my-program @foo --profile literal --help --no-mcp]
    [%w[--profile work mcp], %w[mcp --profile work]].each do |prefix|
      args = parsed(*prefix, *literal)
      assert_equal literal, args.mcp_args
      assert_equal "work", args.profile
      assert_empty args.messages
      assert_empty args.file_args
      refute args.help?
    end
    assert_equal ["list"], parsed("mcp", "list", "--profile", "other").mcp_args
    assert_equal ["mcp"], parsed("-p", "mcp").messages
    assert_nil parsed("--", "mcp").mcp_args
    assert_error "--profile requires a value", "mcp", "list", "--profile"
    assert_error "Specify --profile only once.", "--profile", "work", "mcp", "--profile", "other", "list"
    assert_includes TLRuby::CLI::Args::HELP, "tlruby mcp"
  end

  def test_an_unsupported_subcommand_in_first_place_is_an_unknown_command
    %w[install remove uninstall update list config auth].each do |command|
      assert_error "Unknown command: #{command}", command
      assert_equal [command], parsed("-p", command).messages
    end
  end

  # Yields the screen of the command with a terminal on both sides.
  def at_a_terminal(url, *argv)
    ScreenFolder.make do |home|
      env = FakeLLM.environment(url, home, { "TERM" => "xterm-256color" })
      PTYScreen.run([FakeLLM::EXE, *argv], env: env, chdir: home) { |screen| yield screen }
    end
  end

  def test_no_option_at_a_terminal_needs_print_mode
    args = parsed

    assert_equal [false, false, nil, nil, [], []],
                 [args.print?, args.continue?, args.mode, args.model, args.messages, args.file_args]
    # At a terminal, print mode is only what -p asks for: without it the screen opens.
    FakeLLM.run(text: "answered") do |url, server|
      [[], ["--mode", "text"]].each do |argv|
        at_a_terminal(url, *argv) do |screen|
          screen.wait_until("the screen never opened for #{argv}") do
            screen.alternate? && screen.output.include?("───")
          end
        end
      end
      assert_empty server.requests
      at_a_terminal(url, "hi") do |screen|
        screen.wait_for("answered")
        assert screen.alternate?
      end
      at_a_terminal(url, "-p", "hi") do |screen|
        screen.wait_for("DONE")
        assert_includes screen.text, "answered"
        refute_includes screen.output, "\e[?1049h"
      end
      assert_equal 2, server.requests.size
    end
  end

  def test_piped_input_runs_print_mode_without_the_option
    FakeLLM.run(text: "ok") do |url, server|
      assert_equal ["ok\n", ""], FakeLLM.tlruby(url, stdin: "  piped text \n").take(2)
      assert_equal ["ok\n", ""], FakeLLM.tlruby(url, "and this", stdin: "piped text\n").take(2)
      assert_equal ["", ""], FakeLLM.tlruby(url).take(2)

      asked = server.requests.map { |request| request.spoken.dig("messages", 0, "content", 0, "text") }
      assert_equal ["piped text", "piped textand this"], asked
    end
  end

  def test_output_that_is_not_a_terminal_runs_print_mode_as_in_pi
    FakeLLM.run(text: "ok") do |url, _server|
      terminal, keyboard = PTY.open
      reader, writer = IO.pipe
      ScreenFolder.make do |home|
        pid = Process.spawn(FakeLLM.environment(url, home), FakeLLM::EXE, "--no-session", "hi",
                            in: keyboard, out: writer, err: writer)
        writer.close

        assert_equal ["ok\n", 0], [reader.read, Process.wait2(pid).last.exitstatus]
      end
    ensure
      terminal&.close
      keyboard&.close
    end
  end

  def test_version_and_help_are_read_in_both_spellings
    assert_predicate parsed("-v"), :version?
    assert_predicate parsed("-h"), :help?
    args = parsed("--version", "--help", "some message")
    assert_equal [true, true, ["some message"]], [args.version?, args.help?, args.messages]
  end

  def test_print_takes_the_prompt_after_it_even_with_frontmatter
    prompt = "---\ntitle: hello\n---\nSay hi."

    assert_equal [true, [prompt]], parsed("-p", prompt).then { |args| [args.print?, args.messages] }
    args = parsed("-p", "--provider", "openai", "--model", "gpt-4o", "Say hi.")
    assert_equal [true, "openai", ["Say hi."]], [args.print?, args.provider, args.messages]
    assert_predicate parsed("--print"), :print?
  end

  def test_each_value_option_keeps_its_value
    args = parsed("--provider", "openai", "--model", "gpt-4o", "--api-key", "sk-test-key",
                  "--system-prompt", "-be terse", "--append-system-prompt", "one", "--append-system-prompt", "two",
                  "--session-dir", "/s", "--thinking", "high", "--mode", "json")

    assert_equal ["openai", "gpt-4o", "sk-test-key", "-be terse", %w[one two], "/s", "high", "json"],
                 [args.provider, args.model, args.api_key, args.system_prompt, args.append_system_prompt,
                  args.session_dir, args.thinking, args.mode]
    assert_equal "/path/to/session.jsonl", parsed("--session", "/path/to/session.jsonl").session
    assert_equal "orchestrated-session", parsed("--session-id", "orchestrated-session").session_id
    assert_equal ["1234abcd", []], parsed("--fork", "1234abcd").then { |fork| [fork.fork, fork.messages] }
    assert_equal "ephemeral-id", parsed("--session-id", "ephemeral-id", "--no-session").session_id
  end

  def test_flags_without_a_value_are_read
    args = parsed("-c", "--no-session", "-nc", "--offline", "--verbose", "-na")

    assert_equal [true] * 6, [args.continue?, args.no_session?, args.no_context_files?, args.offline?,
                              args.verbose?, args.no_approve?]
    assert_predicate parsed("--continue"), :continue?
    assert_predicate parsed("--no-context-files"), :no_context_files?
    assert_predicate parsed("--no-approve"), :no_approve?
  end

  def test_options_that_turn_off_what_tlruby_never_loads_are_accepted
    assert_predicate parsed("-ne", "--no-extensions", "--no-themes", "--no-mcp", "-p", "hi"), :no_mcp?
  end

  def test_skills_and_prompt_templates_are_turned_off_in_both_spellings
    %w[--no-skills -ns].each do |switch|
      args = parsed(switch, "-p", "hi")

      assert_equal [true, false], [args.no_skills?, args.no_prompt_templates?], switch
    end
    %w[--no-prompt-templates -np].each do |switch|
      args = parsed(switch, "-p", "hi")

      assert_equal [false, true], [args.no_skills?, args.no_prompt_templates?], switch
    end
  end

  def test_mode_takes_text_or_json
    assert_equal "text", parsed("--mode", "text").mode
    assert_equal "json", parsed("--mode", "json").mode
    assert_error "Invalid mode \"yaml\". Valid values: text, json", "--mode", "yaml"
    assert_error "Invalid mode \"\". Valid values: text, json", "--mode", ""
    assert_error "Invalid mode \"yaml\". Valid values: text, json", "--mode", "json", "--mode", "yaml"
    args = parse("--mode", "--version")
    assert_equal [["--mode requires text or json"], true], [args.errors, args.version?]
  end

  def test_names_are_trimmed_and_must_not_be_empty
    assert_equal "named session", parsed("-n", "  named session  ").name
    args = parsed("--name", "named-run", "--print", "--model", "gpt-4o", "hello")
    assert_equal ["named-run", true, "gpt-4o", ["hello"]], [args.name, args.print?, args.model, args.messages]
    assert_error "--name requires a value", "--name"
    assert_error "--name requires a non-empty value", "--name", "   "
  end

  def test_an_unknown_thinking_level_is_a_warning_and_is_not_used
    args = parsed("--thinking", "huge")

    assert_equal [nil, ["Invalid thinking level \"huge\". Valid values: off, minimal, low, medium, high, xhigh, max"]],
                 [args.thinking, args.warnings]
    %w[off minimal low medium high xhigh max].each { |level| assert_equal level, parsed("--thinking", level).thinking }
  end

  def test_no_banner_is_read_and_goes_with_every_other_option
    refute_predicate parsed, :no_banner?
    [[], ["-p", "hi"], ["--mode", "json"], ["--acp"], ["--continue"], ["--resume"], ["--fork", "abc"],
     ["--session", "abc"], ["--no-session"], ["--import-pi"], ["--export", "abc"]].each do |others|
      assert_predicate parsed("--no-banner", *others), :no_banner?, others.inspect
    end
  end

  def test_another_spelling_of_no_banner_is_refused
    %w[--no-banners --banner --nobanner --no-banner=1].each do |option|
      assert_error "Unknown option: #{option}", option
    end
    assert_error "Unknown option: -nb", "-nb"
  end

  def test_help_says_in_one_line_that_no_banner_is_for_programs
    lines = TLRuby::CLI::Args::HELP.lines.grep(/--no-banner/)

    assert_equal 1, lines.size
    assert_match(/program that starts tlruby/, lines.first)
  end

  def test_tool_lists_are_split_and_checked
    assert_predicate parsed("-nt"), :no_tools?
    assert_predicate parsed("--no-tools"), :no_tools?
    assert_predicate parsed("-nbt"), :no_builtin_tools?
    assert_predicate parsed("--no-builtin-tools"), :no_builtin_tools?
    assert_equal %w[read bash], parsed("--tools", " read, bash,").tools
    assert_equal %w[+grep -write], parsed("-t", "+grep,-write").tools
    assert_equal %w[bash write], parsed("--exclude-tools", "bash,write").exclude_tools
    assert_equal %w[bash], parsed("-xt", "bash").exclude_tools
    assert_equal %w[read], parsed("--no-tools", "--tools", "read").tools
    assert_error "--tools: tool names cannot be mixed with +name or -name entries", "--tools", "read,+grep"
    assert_error "-t: +name and -name entries take exact tool names, not patterns: +gr*", "-t", "+gr*"
  end

  def test_messages_and_files_are_told_apart
    args = parsed("hello", "@README.md", "explain this", "@src/main.rb")

    assert_equal [["hello", "explain this"], ["README.md", "src/main.rb"]], [args.messages, args.file_args]
    args = parsed("--provider", "anthropic", "--model", "claude-sonnet-5-6", "--print", "--thinking", "high",
                  "@prompt.md", "Do the task")
    assert_equal [["prompt.md"], ["Do the task"], "high", true],
                 [args.file_args, args.messages, args.thinking, args.print?]
  end

  def test_an_unknown_long_option_is_refused
    assert_error "Unknown option: --nope", "--nope"
    assert_error "Unknown option: --unknown-flag=value", "--unknown-flag=value"
    assert_error "Unknown option: --model=claude-haiku-4-5", "--model=claude-haiku-4-5"
    assert_stops "--nope", "-p", "hi", stderr: "Error: Unknown option: --nope\n"
  end

  def test_a_key_written_with_an_equals_sign_is_not_repeated_in_the_error
    assert_equal ["Unknown option: --api-key=..."], parse("--api-key=sk-secret-value", "-p", "hi").errors
    assert_stops "--api-key=sk-secret-value", "-p", "hi", stderr: "Error: Unknown option: --api-key=...\n"
  end

  def test_an_unknown_short_option_is_refused
    assert_error "Unknown option: -z", "-z"
    assert_error "Unknown option: -pc", "-pc"
    assert_stops "-z", "-p", "hi", stderr: "Error: Unknown option: -z\n"
  end

  def test_an_option_with_a_missing_value_says_so
    VALUE_OPTIONS.each { |option| assert_error "#{option} requires a value", "-p", "hi", option }
    assert_stops "-p", "hi", "--model", stderr: "Error: --model requires a value\n"
  end

  def test_everything_after_two_dashes_is_text
    args = parsed("-p", "--", "--theme", "-x", "--", "@a.md")

    assert_equal [["--theme", "-x", "--"], ["a.md"], true], [args.messages, args.file_args, args.print?]
    FakeLLM.run(text: "ok") do |url, server|
      out, err, = FakeLLM.tlruby(url, "-p", "--", "--help")

      assert_equal ["ok\n", ""], [out, err]
      assert_includes server.requests.first.body, "\"--help\""
    end
  end

  def test_options_that_contradict_each_other_are_refused
    assert_error "--fork cannot be combined with --session, --continue, --no-session",
                 "--fork", "a", "--session", "b", "-c", "--no-session"
    assert_error "--session-id cannot be combined with --session", "--session-id", "a", "--session", "b"
    assert_error "--session-id cannot be combined with --continue", "--session-id", "a", "-c"
    assert_error "--provider requires --model (for example: --provider openai --model <pattern>)",
                 "--provider", "openai"
    assert_error "--api-key requires a model to be specified via --model or --provider/--model",
                 "--api-key", "sk-x", "-p", "hi"
    assert_stops "--fork", "a", "-c", "-p", "hi", stderr: "Error: --fork cannot be combined with --continue\n"
  end

  def test_a_file_that_is_not_there_stops_the_run
    ScreenFolder.make do |dir|
      real = File.realpath(dir)

      assert_stops "-p", "@none.md", "read it", chdir: real, stderr: "Error: File not found: #{real}/none.md\n"
    end
  end

  def test_errors_go_to_stderr_one_per_line_with_status_one
    assert_stops "--theme", "dark", "--nope", "-p", "hi",
                 stderr: "Error: --theme is not supported by tlruby yet\nError: Unknown option: --nope\n"
  end

  def test_a_link_named_pi_changes_nothing
    ScreenFolder.make do |dir|
      link = File.join(dir, "pi")
      File.symlink(FakeLLM::EXE, link)
      [["--version"], ["--help"], ["--theme", "dark"], ["-p", "hi"]].each do |argv|
        FakeLLM.run(text: "ok") do |url, _server|
          direct = FakeLLM.tlruby(url, *argv)
          linked = FakeLLM.tlruby(url, *argv, command: link)

          assert_equal [direct[0], direct[1], direct[2].exitstatus], [linked[0], linked[1], linked[2].exitstatus]
        end
      end
    end
  end

  def test_help_names_every_supported_option_and_warns_about_the_key
    out, err, status = FakeLLM.tlruby("http://127.0.0.1:1", "--help", env: { "ANTHROPIC_API_KEY" => "sk-in-env" })

    assert_equal ["", 0], [err, status.exitstatus]
    SUPPORTED.each { |option| assert_includes out, option }
    assert_match(/--api-key.*process list/, out)
    refute_includes out, "sk-in-env"
    refute_includes out, "--theme"
  end

  def test_help_takes_no_more_than_300_ms_and_loads_nothing_heavy
    # As a user runs it: without this process's bundle or runtime type check.
    times = Array.new(3) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      system(ProjectCopy::ENVIRONMENT, FakeLLM::EXE, "--help", out: File::NULL, exception: true,
                                                               unsetenv_others: true)
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end
    assert_time(times.min, :<=, 0.3)

    %w[--help --version].each do |option|
      loaded = loaded_by(option)
      assert_includes loaded, "lib/tlruby/cli.rb"
      assert_empty loaded.grep(%r{lib/tlruby/(llm|agent|session|tools)|/async\.rb|net/http\.rb}), option
    end
  end

  def loaded_by(option)
    ScreenFolder.make do |dir|
      probe = File.join(dir, "probe.rb")
      list = File.join(dir, "loaded")
      File.write(probe, "at_exit { File.write(#{list.inspect}, $LOADED_FEATURES.join(\"\\n\")) }\n")
      env = { "RUBYOPT" => "#{ENV.fetch("RUBYOPT", "")} -r#{probe}" }
      system(env, FakeLLM::EXE, option, out: File::NULL, exception: true)
      File.read(list).lines(chomp: true).map { |path| path.delete_prefix("#{ProjectCopy::ROOT}/") }
    end
  end

  def test_version_is_one_line
    out, err, status = FakeLLM.tlruby("http://127.0.0.1:1", "-v")

    assert_equal ["tlruby #{TLRuby::VERSION}\n", "", 0], [out, err, status.exitstatus]
  end
end
