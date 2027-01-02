# frozen_string_literal: true

# Stands for App: it keeps what the commands asked of it, over a real session.
# The lists it opens are the real ones.

require "tlruby/session/store"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/pickers"

class FakeHost
  def clash_report = nil

  # +popups+ is what /status and /usage show in a window, as [title, text].
  attr_reader :calls, :notices, :opened, :popups
  # +about+ is what /status and /usage are told of the program, +limit_notice+
  # what /usage is told of a usage limit that is waited out, +profile+ the name
  # of a profile that is not the default.
  attr_accessor :session, :about, :limit_notice, :profile

  def initialize(session = TLRuby::Session::Store.memory(cwd: "/work"))
    @session = session
    @calls = []
    @notices = []
    @opened = []
    @popups = []
    @about = TLRuby::TUI::BuiltinCommands::About.new(
      provider: "anthropic", model: "claude-opus-5-5", thinking: "high", key_source: "ANTHROPIC_API_KEY",
      context_window: 1_000_000, folder: "/work", instructions: "Context files: /work/AGENTS.md", skills: nil
    )
  end

  # The one model here whose replies truly cost nothing.
  def free_reply?(_provider, id, _usage) = id == "local-free"

  def notice(text, kind = :note)
    @notices << [text, kind]
  end

  def open_popup(title, text)
    @popups << [title, text]
  end

  def models
    [%w[anthropic claude-opus-5-5], %w[anthropic claude-sonnet-5-6], %w[openai gpt-6.2-sol]].map do |provider, id|
      TLRuby::TUI::Pickers::Model.new(provider, id)
    end
  end

  def thinking_levels = %w[off minimal low medium high]

  def open_models(query)
    @calls << [:open_models, query]
    picker = TLRuby::TUI::Pickers.models(models, current: models.first)
    picker.type(query) unless query.empty?
    @opened << picker
  end

  def sessions = Array.new

  def resume_session(named)
    @calls << [:resume_session, named]
  end

  def open_tasks = @calls << [:open_tasks]

  def open_hooks
    @calls << [:open_hooks]
  end

  def open_mcp(argument)
    @calls << [:open_mcp, argument]
  end

  def open_theme(name)
    @calls << [:open_theme, name]
  end

  def running? = false

  def theme_report = "Theme: system (dark, from COLORFGBG)"

  def session_named(name)
    @calls << [:session_named, name]
  end

  def use_model(model)
    @calls << [:use_model, "#{model.provider}/#{model.id}"]
  end

  def use_thinking(level)
    @calls << [:use_thinking, level]
  end

  def copy(text)
    @calls << [:copy, text]
  end

  def compact(instructions)
    @calls << [:compact, instructions]
  end

  %i[new_session open_sessions open_thinking open_forks open_branches open_rewind open_skills quit].each do |name|
    define_method(name) { @calls << [name] }
  end
  def send_prompt(text) = @calls << [:send_prompt, text]
end
