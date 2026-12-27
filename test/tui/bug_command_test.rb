# frozen_string_literal: true

require_relative "../test_helper"
require "uri"
require "tlruby"
require "tlruby/command_names"
require "tlruby/tui/commands"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/bug_command"
require_relative "../support/fake_host"

class BugCommandTest < Minitest::Test
  BugFakeSession = Struct.new(:branch)
  BugFakeHost = Struct.new(:about, :session, :notices, :popups, keyword_init: true) do
    def notice(text, kind = :info)
      notices << [text, kind]
    end

    def open_popup(title, text)
      popups << [title, text]
    end
  end

  def make_host(about: nil, session: nil)
    BugFakeHost.new(about: about, session: session, notices: [], popups: [])
  end

  def test_bug_is_registered_in_command_names_and_builtin_commands
    assert_includes TLRuby::CommandNames::BUILTIN, "bug"
    assert_includes TLRuby::CommandNames::REPLACEABLE, "bug"

    commands = TLRuby::TUI::Commands.new { |_text, _kind| }
    host = FakeHost.new
    TLRuby::TUI::BuiltinCommands.register(commands, host)
    assert_includes commands.names, "bug"
  end

  def test_issue_url_includes_safe_diagnostics_and_excludes_secrets_and_paths
    about = TLRuby::TUI::BuiltinCommands::About.new(
      provider: "openrouter",
      model: "deepseek/deepseek-v4.1-flash-1214",
      thinking: "medium",
      key_source: "OPENROUTER_API_KEY (sk-or-v1-supersecret123456)",
      context_window: 128_000,
      folder: "/home/secret-user/private-repo",
      instructions: nil,
      skills: nil
    )
    url = TLRuby::TUI::BugCommand.issue_url("crash with sk-ant-secret1234567890\e[31m on paste", about: about)
    uri = URI.parse(url)
    assert_equal "https", uri.scheme
    assert_equal "github.com", uri.host
    assert_equal "/hwiorn/tlruby/issues/new", uri.path

    params = URI.decode_www_form(uri.query.to_s).to_h
    assert_equal "bug", params["labels"]
    assert_includes params["title"], "crash with"
    refute_includes params["title"], "sk-ant-secret1234567890"
    refute_includes params["title"], "\e"

    body = params["body"]
    assert_includes body, TLRuby::VERSION
    assert_includes body, RUBY_VERSION
    assert_includes body, "openrouter"
    assert_includes body, "deepseek/deepseek-v4.1-flash-1214"
    refute_includes body, "sk-or-v1-supersecret123456"
    refute_includes body, "sk-ant-secret1234567890"
    refute_includes body, "/home/secret-user/private-repo"
    assert_operator url.bytesize, :<=, TLRuby::TUI::BugCommand::MAX_URL_BYTES
  end

  def test_report_body_includes_session_context_and_ai_analysis_with_redaction
    session = BugFakeSession.new([
      { "type" => "compaction", "summary" => "Migrating TUI scrollback cache" },
      { "type" => "message", "message" => { "role" => "user", "content" => "Fix scrollback in #{Dir.home}/work with Bearer tok_secret_1234567890" } },
      { "type" => "message", "message" => {
        "role" => "assistant",
        "stopReason" => "error",
        "errorMessage" => "rate limit 429",
        "content" => [{ "type" => "toolCall", "name" => "read" }, { "type" => "toolCall", "name" => "bash" }]
      } },
      { "type" => "message", "message" => {
        "role" => "toolResult",
        "toolName" => "bash",
        "isError" => true,
        "content" => [{ "type" => "text", "text" => "exit 1: sk-ant-leakedsecret999" }]
      } }
    ])
    host = make_host(session: session)
    opened = nil
    TLRuby::TUI::BugCommand.run(
      "scrollback error",
      host,
      opener: ->(u) { opened = u; true },
      analyzer: ->(arg, ctx, _about) { "Root cause for #{arg}: saw #{ctx.lines.size} context lines." }
    )

    params = URI.decode_www_form(URI.parse(opened).query.to_s).to_h
    body = params["body"]
    assert_includes body, "## AI Analysis"
    assert_includes body, "Root cause for scrollback error"
    assert_includes body, "## Context Analysis"
    assert_includes body, "prior summary: Migrating TUI scrollback cache"
    assert_includes body, "working on: Fix scrollback in ~/work"
    assert_includes body, "recent tools: read, bash"
    assert_includes body, "observed error: assistant(error): rate limit 429"
    assert_includes body, "observed error: tool(bash): exit 1: [REDACTED]"
    refute_includes body, "tok_secret_1234567890"
    refute_includes body, "sk-ant-leakedsecret999"
    refute_includes body, Dir.home
  end

  def test_run_opens_browser_and_reports_notice_when_opener_succeeds
    host = make_host
    opened = nil
    TLRuby::TUI::BugCommand.run("scrollback flicker", host, opener: ->(u) { opened = u; true })

    assert opened
    assert_includes opened, "https://github.com/hwiorn/tlruby/issues/new?"
    assert_equal 1, host.notices.size
    assert_equal :info, host.notices.first[1]
    assert_includes host.notices.first[0], "github.com/hwiorn/tlruby/issues/new"
    assert_empty host.popups
  end

  def test_run_falls_back_to_popup_when_browser_cannot_open
    host = make_host
    TLRuby::TUI::BugCommand.run("ssh headless issue", host, opener: ->(_u) { false })

    assert_equal 1, host.popups.size
    title, text = host.popups.first
    assert_equal "Report a bug", title
    assert_includes text, "https://github.com/hwiorn/tlruby/issues/new?"
    assert_includes text, "ssh headless issue"
  end

  def test_run_handles_opener_exception_without_crashing
    host = make_host
    TLRuby::TUI::BugCommand.run("no browser binary", host, opener: ->(_u) { raise Errno::ENOENT, "xdg-open" })

    assert_equal 1, host.popups.size
    assert_includes host.popups.first[1], "https://github.com/hwiorn/tlruby/issues/new?"
  end
end
