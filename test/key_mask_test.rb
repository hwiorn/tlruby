# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "json"
require "async"
require "support/tool_pipeline"
require "tlruby/config"
require "tlruby/llm/message"
require "tlruby/shell_line"
require "tlruby/tools/bash"

# The values of the keys the program knows are not shown, kept or sent. Every
# test has key values of its own: what is known is known to the whole process.
class KeyMaskTest < Minitest::Test
  include ToolPipeline
  include TLRuby

  HIDDEN = "[redacted]"

  def setup
    @dir = Dir.mktmpdir("key-mask")
    @agent = File.join(@dir, ".tlruby", "agent")
    FileUtils.mkdir_p(@agent)
  end

  def teardown = FileUtils.remove_entry(@dir)

  # What a run does at its start: the settings, with the keys, are read.
  def read(env = {}) = Config.load(home: @dir, cwd: @dir, env: env, project: false)

  def secret(name, value)
    File.write(File.join(@agent, name), JSON.generate(value), perm: 0o600)
  end

  # The command reads what it prints from a file, so that the key is in the
  # output and not in the command.
  def shown(text)
    File.write(File.join(@dir, "shown"), text)
    "cat shown"
  end

  def bash(command, &on_partial)
    pipeline = Tools::Pipeline.new(Registry.new([Tools::Bash.new(cwd: @dir, tmp_dir: @dir)]))
    call_tool(pipeline, "bash", { "command" => command }, &on_partial)
  end

  def shell(command, &partial)
    runner = ShellLine::Runner.new(cwd: @dir, tmp_dir: @dir)
    runner.run(ShellLine.parse("!#{command}"), &partial)
  ensure
    runner&.close
  end

  def said(execution) = execution.messages.map { |message| message.content.map(&:text).join }.join

  def test_keys_the_user_exported_are_masked_for_a_shell_line_and_the_model
    anthropic = "sk-ant-exported-0000000001"
    openai = "sk-openai-exported-0000002"
    read("ANTHROPIC_API_KEY" => anthropic, "OPENAI_API_KEY" => "  #{openai}\n")
    command = shown("ANTHROPIC_API_KEY=#{anthropic}\nOPENAI_API_KEY=#{openai}\n")
    seen = []
    execution = shell(command) { |text| seen << text }
    kept = "ANTHROPIC_API_KEY=#{HIDDEN}\nOPENAI_API_KEY=#{HIDDEN}\n"

    assert_equal kept, execution.output
    assert_equal kept, execution.to_h["output"]
    [said(execution), seen.join, JSON.generate(execution.to_h)].each do |text|
      refute_includes text, anthropic
      refute_includes text, openai
    end
  end

  def test_keys_are_masked_in_what_the_bash_tool_gives_and_shows_while_it_runs
    key = "sk-ant-bash-tool-000000003"
    read("ANTHROPIC_API_KEY" => key)
    partials = []
    result = bash("#{shown("key: #{key}\n")}; sleep 0.3; echo end") { |partial| partials << text_of(partial) }

    assert_equal "key: #{HIDDEN}\nend\n", text_of(result)
    refute_empty partials.reject(&:empty?)
    partials.each { |text| refute_includes text, key }
  end

  def test_keys_of_the_files_and_of_the_option_are_masked
    stored = "sk-auth-json-literal-00004"
    custom = "sk-models-json-literal-005"
    named = "sk-named-by-a-variable-006"
    told = "sk-told-by-a-command-00007"
    option = "sk-given-as-option-0000008"
    File.write(File.join(@dir, "told"), told)
    secret("auth.json", "anthropic" => { "type" => "api_key", "key" => stored },
                        "openai" => { "type" => "api_key", "key" => "!cat #{File.join(@dir, "told")}" })
    secret("models.json", "providers" => {
             "local" => { "apiKey" => custom, "baseUrl" => "http://127.0.0.1:9", "api" => "openai-completions" },
             "other" => { "apiKey" => "${MY_GATEWAY}", "baseUrl" => "http://127.0.0.1:9",
                          "api" => "openai-completions" }
           })
    config = read("MY_GATEWAY" => named)

    # A key that a command gives is known once it has been asked for.
    assert_equal told, config.connection("openai").key
    assert_equal option, config.connection("anthropic", api_key: option).key
    result = bash(shown([stored, custom, named, told, option].join(" ")))

    assert_equal ([HIDDEN] * 5).join(" "), text_of(result)
  end

  def test_a_key_split_over_two_pieces_of_output_is_masked
    key = "sk-ant-split-over-two-0010"
    read("ANTHROPIC_API_KEY" => key)
    command = "printf 'a %s' #{key[0, 9]}; sleep 0.3; printf '%s b\\n' #{key[9..]}"
    partials = []
    result = bash(command) { |partial| partials << text_of(partial) }
    execution = shell(command)

    assert_equal "a #{HIDDEN} b\n", text_of(result)
    assert_equal "a #{HIDDEN} b\n", execution.output
    partials.each { |text| refute_includes text, key[0, 9] }
  end

  def test_every_way_of_cutting_a_key_into_pieces_is_masked
    key = "sk-cut-everywhere-000000011"
    read("ANTHROPIC_API_KEY" => key)
    whole = "한 #{key}#{key} 둘 #{key[0, 12]}".b

    (1..5).each do |size|
      output = Tools::OutputAccumulator.new(dir: @dir, prefix: "cut")
      whole.bytes.each_slice(size) { |piece| output.append(piece.pack("C*")) }
      output.finish

      assert_equal "한 #{HIDDEN}#{HIDDEN} 둘 #{key[0, 12]}", output.snapshot.content, "pieces of #{size}"
    end
  end

  def test_the_file_with_the_whole_output_has_no_key
    key = "sk-ant-in-the-overflow-0012"
    read("ANTHROPIC_API_KEY" => key)
    File.write(File.join(@dir, "long"), "first #{key}\n#{"line\n" * 3000}last #{key}\n")
    result = bash("cat long")
    execution = shell("cat long")

    [result.details.fetch(:fullOutputPath), execution.full_output_path].each do |path|
      written = File.binread(path)

      assert_equal "first #{HIDDEN}\n#{"line\n" * 3000}last #{HIDDEN}\n", written
    end
    refute_includes text_of(result), key
  end

  def test_a_value_shorter_than_eight_characters_is_left_alone
    read("ANTHROPIC_API_KEY" => "local12", "OPENAI_API_KEY" => "local123")

    assert_equal "local12 #{HIDDEN}", text_of(bash(shown("local12 local123")))
  end

  def test_a_command_still_gets_the_variable_as_it_is
    key = "sk-ant-command-gets-it-0013"
    env = { "ANTHROPIC_API_KEY" => key }
    read(env)

    result = bash("K=#{key}; echo ${#K}; echo \"$K\" > got")

    assert_equal "#{key.length}\n", text_of(result)
    assert_equal "#{key}\n", File.read(File.join(@dir, "got"))
    assert_equal({ "ANTHROPIC_API_KEY" => key }, env)
  end
end
