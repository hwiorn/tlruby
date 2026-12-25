# frozen_string_literal: true

# Stands for App: it keeps what the commands asked of it, over a real session.
# The lists it opens are the real ones.

require "tlruby/session/store"
require "tlruby/tui/pickers"

class FakeHost
  attr_reader :calls, :notices, :opened
  attr_accessor :session, :copy_failure

  def initialize(session = TLRuby::Session::Store.memory(cwd: "/work"))
    @session = session
    @calls = []
    @notices = []
    @opened = []
    @copy_failure = nil
  end

  def notice(text, kind = :note)
    @notices << [text, kind]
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

  def use_model(model)
    @calls << [:use_model, "#{model.provider}/#{model.id}"]
  end

  def use_thinking(level)
    @calls << [:use_thinking, level]
  end

  def copy(text)
    raise @copy_failure if @copy_failure

    @calls << [:copy, text]
  end

  def compact(instructions)
    @calls << [:compact, instructions]
  end

  %i[new_session open_sessions open_thinking open_forks open_branches show_hotkeys quit].each do |name|
    define_method(name) { @calls << [name] }
  end
end
