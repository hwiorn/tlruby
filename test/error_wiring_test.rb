# frozen_string_literal: true

# The places of the program that take an error to the error log.

require "test_helper"
require "tlruby"
require "tlruby/acp/agent"
require "tlruby/session/store"
require "tlruby/tools/pipeline"
require "json"
require "stringio"

class ErrorWiringTest < Minitest::Test
  Call = TLRuby::LLM::ToolCall

  # A tool of a plugin, or of tlruby when its class says so, that fails.
  class Failing
    def initialize(error) = @error = error
    def name = "failing"
    def description = "fails"
    def parameters = { "type" => "object", "properties" => { "secret" => { "type" => "string" } } }
    def changed_path(_arguments) = nil
    def execute(_arguments, signal: nil) = raise(@error)
  end

  Registry = Struct.new(:tools) do
    def hooks(_event) = []
  end

  def setup
    @home = Dir.mktmpdir("tlruby-wiring")
    @agent_dir = File.join(@home, ".tlruby", "agent")
    @log = TLRuby::ErrorLog.new(@agent_dir, home: @home, env: {})
    @said = []
    @reporter = TLRuby::Reporter.new(@log, ->(text) { @said << text })
  end

  def teardown
    @log.close
    FileUtils.remove_entry(@home)
  end

  def lines
    path = File.join(@agent_dir, "logs", "errors.jsonl")
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line) } : []
  end

  def of(where) = lines.select { |line| line["where"] == where }

  def pipeline(tool) = TLRuby::Tools::Pipeline.new(Registry.new([tool]), reporter: @reporter)

  def call(pipeline) = pipeline.call(Call.new(id: "c1", name: "failing", arguments: { "secret" => "what was said" }))

  def test_the_line_of_an_error_is_said_the_first_time_only
    2.times { @reporter.report("here", RuntimeError.new("boom"), handled: "went on") }

    assert_equal 1, @said.size
    assert_match(/\AError: boom \(details in ~\/\.tlruby\/agent\/logs\/errors\.jsonl\)\z/, @said.first)
  end

  def test_an_error_of_a_plugins_tool_is_written_without_what_the_model_passed
    result = call(pipeline(Failing.new(RuntimeError.new("tool broke"))))

    assert_equal [true, "tool broke"], [result.is_error, result.content.first.text]
    assert_equal ["tool broke"], of("tool.execute").map { |line| line.dig("error", "message") }
    refute_includes JSON.generate(lines), "what was said"
    assert_equal 1, @said.size
  end

  def test_a_failure_the_model_is_to_expect_of_a_built_in_tool_is_not_written
    stub = Class.new(Failing)
    TLRuby::Tools.const_set(:FailingForTest, stub)
    [RuntimeError.new("no such text"), Errno::ENOENT.new("gone")].each { |error| call(pipeline(stub.new(error))) }

    assert_empty lines
    call(pipeline(stub.new(NoMethodError.new("a defect"))))

    assert_equal ["NoMethodError"], of("tool.execute").map { |line| line.dig("error", "class") }
  ensure
    TLRuby::Tools.send(:remove_const, :FailingForTest)
  end

  def test_todo_validation_errors_return_tool_errors_without_logging
    todo = TLRuby::Tools::Todo.new(TLRuby::Todo::Board.new)
    pipe = pipeline(todo)

    two_active = pipe.call(Call.new(
                             id: "t1",
                             name: "todo",
                             arguments: {
                               "items" => [
                                 { "text" => "first", "status" => "in_progress" },
                                 { "text" => "second", "status" => "in_progress" }
                               ]
                             }
                           ))
    assert two_active.is_error
    assert_includes two_active.content.first.text, "Only one item can be in_progress, but #1 and #2 are."

    cyclic = pipe.call(Call.new(
                         id: "t2",
                         name: "todo",
                         arguments: {
                           "items" => [
                             { "id" => 1, "text" => "a", "status" => "pending", "depends_on" => ["2"] },
                             { "id" => 2, "text" => "b", "status" => "pending", "depends_on" => ["1"] }
                           ]
                         }
                       ))
    assert cyclic.is_error
    assert_match(/cycle/i, cyclic.content.first.text)

    assert_empty lines
    assert_empty @said
  end

  def plugin(name, &apply)
    Class.new do
      define_method(:name) { name }
      define_method(:apply) { |context| apply.call(context) }
    end.new
  end

  def kernel = TLRuby::Kernel.new(warnings: StringIO.new, reporter: @reporter)

  def test_a_hook_that_raises_is_written_with_its_plugin_and_still_raises
    loaded = kernel
    loaded.load(plugin("noisy") { |context| context.hook("turn") { raise "hook broke" } })

    assert_raises(RuntimeError) { loaded.emit("turn", { "text" => "what was said" }) }
    assert_equal [["noisy", "hook broke"]],
                 of("plugin.hook").map { |line| [line.dig("plugin", "name"), line.dig("error", "message")] }
    refute_includes JSON.generate(lines), "what was said"
    assert_match(/\APlugin noisy failed: hook broke/, @said.first)
  end

  def test_a_plugin_that_does_not_load_or_release_is_written_with_its_name
    loaded = kernel

    assert_raises(TLRuby::Kernel::PluginError) { loaded.load(plugin("unready") { raise "no" }) }
    loaded.load(plugin("sticky") { |context| context.on_dispose { raise "stuck" } })
    loaded.unload("sticky")

    assert_equal([%w[plugin.load unready], %w[plugin.release sticky]],
                 lines.map { |line| [line["where"], line.dig("plugin", "name")] })
  end

  def test_a_prompt_that_fails_outside_the_protocol_is_written
    conversation = TLRuby::ACP::Conversation.allocate
    conversation.instance_variable_set(:@reporter, @reporter)
    def conversation.answer(_content, _cancel) = raise(IOError, "the file is gone")
    answered = []
    Sync { conversation.start([], &->(result) { answered << result }) }

    assert_equal ["the file is gone"], answered.map(&:message)
    assert_equal ["IOError"], of("acp.prompt").map { |line| line.dig("error", "class") }
  end

  def test_a_request_that_fails_is_written_and_one_the_client_got_wrong_is_not
    input, client = IO.pipe
    answers, output = IO.pipe
    %w[broken/one wrong/one].each_with_index do |name, id|
      client.puts(JSON.generate({ jsonrpc: "2.0", id: id, method: name }))
    end
    client.close
    handler = Object.new
    def handler.notification(_name, _params) = nil
    def handler.request(name, _params, _id)
      raise TLRuby::ACP::RequestError.invalid_params("wrong") if name == "wrong/one"

      raise ArgumentError, "a defect"
    end
    stdio = TLRuby::ACP::Stdio.new(input, output)
    TLRuby::ACP::Connection.new(stdio, StringIO.new, reporter: @reporter).serve(handler)
    stdio.close(1)
    output.close

    assert_equal ["a defect"], of("acp.request").map { |line| line.dig("error", "message") }
    assert_equal 2, answers.each_line.count
  ensure
    [input, client, answers, output].compact.each(&:close)
  end

  def run_cli(*argv, **options)
    out = StringIO.new
    err = StringIO.new
    env = { "HOME" => @home, "ANTHROPIC_API_KEY" => "test-key" }
    status = Dir.chdir(@home) { TLRuby::CLI.run(argv, out: out, err: err, input: StringIO.new, env: env, **options) }
    [status, err.string]
  end

  def test_a_plugin_that_ends_the_start_is_said_in_one_line_with_the_place_of_the_log
    status, err = run_cli("-p", "hi", plugins: [plugin("unready") { raise "no" }])

    assert_equal 1, status
    assert_includes err, "plugin unready failed to load: no (details in ~/.tlruby/agent/logs/errors.jsonl)"
    assert_equal ["plugin.load"], lines.map { |line| line["where"] }
  end

  def test_an_error_that_ends_the_run_is_written_and_said_with_the_place_of_the_log
    broken = plugin("broken") { raise NoMethodError, "a defect" }
    broken.define_singleton_method(:name) { nil.upcase }

    status, err = run_cli("-p", "hi", plugins: [broken])

    assert_equal 1, status
    assert_match(/\AError: .*upcase.* \(details in ~\/\.tlruby\/agent\/logs\/errors\.jsonl\)$/, err)
    assert_equal ["cli.run"], lines.map { |line| line["where"] }
  end

  def profile_folder(name) = File.join(@home, ".tlruby", "profiles", name)

  def test_the_log_is_under_the_folder_of_the_chosen_profile
    FileUtils.mkdir_p(profile_folder("work"), mode: 0o700)

    status, err = run_cli("--profile", "work", "-p", "hi", plugins: [plugin("unready") { raise "no" }])

    assert_equal 1, status
    assert_includes err, "(details in ~/.tlruby/profiles/work/logs/errors.jsonl)"
    assert_path_exists File.join(profile_folder("work"), "logs", "errors.jsonl")
    refute_path_exists File.join(@agent_dir, "logs")
  end

  def test_what_is_refused_before_a_profile_is_known_makes_no_file
    [["--profile", "no/such", "-p", "hi"], ["--profile", "missing", "-p", "hi"], ["--nonsense"],
     ["--profile", "missing", "--import-pi"]].each do |argv|
      status, = run_cli(*argv)

      assert_equal 1, status, argv.join(" ")
      assert_empty Dir.glob("**/*", File::FNM_DOTMATCH, base: @home).grep(/errors|profiles|logs/), argv.join(" ")
    end
  end

  def test_the_keys_of_the_profiles_files_are_taken_out_of_the_log
    FileUtils.mkdir_p(@agent_dir, mode: 0o700)
    File.write(File.join(@agent_dir, "auth.json"),
               JSON.generate("openai" => { "type" => "api_key", "key" => "stored-openai-key-0001" }), perm: 0o600)
    File.write(File.join(@agent_dir, "models.json"),
               JSON.generate("providers" => { "local" => { "baseUrl" => "http://127.0.0.1:1", "api" => "openai-completions",
                                                           "apiKey" => "stored-local-key-0002",
                                                           "models" => [{ "id" => "m" }] } }), perm: 0o600)
    telling = plugin("telling") { raise "stored-openai-key-0001 and stored-local-key-0002 were refused" }

    run_cli("-p", "hi", plugins: [telling])

    assert_equal ["plugin.load"], lines.map { |line| line["where"] }
    refute_includes JSON.generate(lines), "stored-openai-key-0001"
    refute_includes JSON.generate(lines), "stored-local-key-0002"
  end
end
