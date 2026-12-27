# frozen_string_literal: true

require "test_helper"
require "json"
require "support/tool_pipeline"

# How far a permission reaches, through the real policy, pipeline and tools.
class ApprovalScopeTest < Minitest::Test
  include ToolPipeline

  # Stands in for the operating system's isolation: the command itself is real.
  # A Sandbox by class, as the signatures of Policy and Bash ask for one.
  class Isolation < TLRuby::Tools::Sandbox
    def initialize(available, argv = nil)
      super(cwd: Dir.pwd)
      @available = available
      @argv = argv
    end

    def available? = @available

    def wrap(command) = @argv || command
  end
  Hooked = Struct.new(:tools, :verdict, :observer) do
    def hooks(event)
      return verdict ? [->(_call) { verdict }] : [] if event == "tool_call"

      event == "tool_execute" && observer ? [observer] : []
    end
  end

  def setup
    @base = File.realpath(Dir.mktmpdir)
    @folder, @project, @outside = %w[profile project outside].map do |name|
      File.join(@base, name).tap { |path| Dir.mkdir(path, 0o700) }
    end
    @asked = []
  end

  def teardown = FileUtils.remove_entry(@base)

  # allium:final-action-permission
  def test_a_grant_saved_for_a_confined_command_does_not_allow_it_unconfined
    assert_allowed(run_bash(bash_pipeline(:always, sandbox: Isolation.new(true)), "printf x"))
    result = run_bash(bash_pipeline(:deny, sandbox: nil), "printf x")

    assert_equal 2, @asked.size, "the confined grant ran the command unconfined"
    assert result.is_error
  end

  # allium:final-action-permission
  def test_a_grant_saved_for_one_shell_does_not_allow_another_shell
    assert_allowed(run_bash(bash_pipeline(:always), "printf x"))
    result = with_shell(other_shell) { run_bash(bash_pipeline(:deny), "printf x") }

    assert_equal 2, @asked.size, "the grant followed the command into another shell"
    assert result.is_error
  end

  # allium:final-action-permission
  def test_a_permanent_denial_comes_before_a_plugin_question
    questions = []
    asker = lambda do |question, _call|
      questions << question
      true
    end
    registry = Hooked.new([TLRuby::Tools::Write.new(cwd: @project)], [:ask, "Plugin: go on?"])
    pipeline = TLRuby::Tools::Pipeline.new(registry, asker: asker, policy: policy(:once))
    settings = File.join(@folder, "settings.json")
    result = call_tool(pipeline, "write", { "path" => settings, "content" => "{}" })

    assert_equal TLRuby::Tools::Policy::FORBIDDEN, text_of(result)
    assert_empty questions, "a plugin asked about a call that is never allowed"
    refute_path_exists settings
  end

  # allium:final-action-permission
  def test_the_prepared_call_and_its_observers_carry_the_rewritten_arguments
    final = { "path" => File.join(@project, "final.txt"), "content" => "final" }
    seen = []
    observer = ->(call) { seen << call.arguments }
    registry = Hooked.new([TLRuby::Tools::Write.new(cwd: @project)], final, observer)
    pipeline = TLRuby::Tools::Pipeline.new(registry, policy: policy(:deny))
    sent = { "path" => File.join(@project, "sent.txt"), "content" => "sent" }
    original = TLRuby::LLM::ToolCall.new(id: "w", name: "write", arguments: sent.dup)
    prepared = pipeline.prepare(original)
    assert_allowed(pipeline.execute(prepared))

    assert_equal sent, original.arguments, "the transcript's call was rewritten"
    assert_equal final, prepared.call.arguments, "Prepared#call still carries the arguments before the rewrite"
    assert_equal [final], seen
    assert_predicate prepared.call.arguments, :frozen?
    assert_equal "w", prepared.call.id
  end

  # allium:final-action-permission
  def test_a_cancel_that_arrives_with_the_answer_saves_no_grant
    %i[session always].each do |scope|
      signal = Flag.new(false)
      pipeline = bash_pipeline(scope) { signal.aborted = true }
      result = run_bash(pipeline, "printf #{scope}", signal: signal)
      assert_equal "Operation aborted", text_of(result)

      before = @asked.size
      signal.aborted = false
      run_bash(pipeline, "printf #{scope}", signal: signal)
      assert_equal before + 1, @asked.size, "#{scope}: the cancelled answer was kept as a grant"
      FileUtils.rm_f(File.join(@folder, "permissions.json"))
    end
  end

  # allium:confined-model-process
  def test_unavailable_isolation_without_anyone_to_ask_says_so
    pipeline = bash_pipeline(nil, sandbox: Isolation.new(false))
    result = run_bash(pipeline, "true")

    assert result.is_error
    assert_match(/(isolation|sandbox) is unavailable/i, text_of(result))
  end

  # allium:confined-model-process
  def test_a_retry_outside_the_sandbox_asks_about_the_same_tool_call
    denied = Isolation.new(true, ["/bin/sh", "-c", "echo 'Permission denied' >&2; exit 1"])
    guard = policy(:deny, sandbox: denied)
    # Passes on whatever Bash hands over, as the wiring in CLI.boot does.
    bash = TLRuby::Tools::Bash.new(cwd: @project, sandbox: denied,
                                   outside: ->(*given, **named) { guard.outside(*given, **named) })
    pipeline = TLRuby::Tools::Pipeline.new(Hooked.new([bash]), policy: guard)
    pipeline.call(TLRuby::LLM::ToolCall.new(id: "call-7", name: "bash", arguments: { "command" => "true" }))

    assert_equal ["call-7"], @asked.map(&:id)
  end

  private

  def policy(answer, sandbox: nil, &on_ask)
    confirm = answer && lambda do |_reason, call, _once_only|
      @asked << call
      on_ask&.call
      answer
    end
    TLRuby::Tools::Policy.new(cwd: @project, folder: @folder, session_id: "one", sandbox: sandbox,
                              confirm: confirm)
  end

  def bash_pipeline(answer, sandbox: nil, &on_ask)
    bash = TLRuby::Tools::Bash.new(cwd: @project, sandbox: sandbox)
    TLRuby::Tools::Pipeline.new(Hooked.new([bash]), policy: policy(answer, sandbox: sandbox, &on_ask))
  end

  def run_bash(pipeline, command, signal: nil)
    call_tool(pipeline, "bash", { "command" => command }, signal: signal)
  end

  def other_shell
    %w[/bin/sh /usr/bin/dash /bin/dash].find do |path|
      File.executable?(path) && path != TLRuby::Tools::Bash::SHELL
    end
  end

  def with_shell(shell)
    flunk "no second shell on this system" unless shell

    original = TLRuby::Tools::Bash.send(:remove_const, :SHELL)
    TLRuby::Tools::Bash.const_set(:SHELL, shell)
    yield
  ensure
    if original
      TLRuby::Tools::Bash.send(:remove_const, :SHELL)
      TLRuby::Tools::Bash.const_set(:SHELL, original)
    end
  end

  def assert_allowed(result) = refute(result.is_error, text_of(result))
end
