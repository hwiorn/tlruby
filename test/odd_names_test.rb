# frozen_string_literal: true

require "test_helper"
require "support/homes"
require "support/session_records"
require "support/tool_pipeline"
require "json"
require "tlruby/config"
require "tlruby/folder_import"
require "tlruby/prompt_templates"
require "tlruby/session/list"
require "tlruby/session/store"
require "tlruby/skills"
require "tlruby/system_prompt"
require "tlruby/tools/path"
require "tlruby/trash"
require "tlruby/tui/picker"

# File names that are not valid UTF-8, which Linux allows: one of them must not
# take the other files of its folder with it.
class OddNamesTest < Minitest::Test
  include Homes
  include SessionRecords
  include ToolPipeline

  # "caf" and the Latin-1 byte of an e with an acute accent.
  ODD = "caf\xE9".dup.force_encoding(Encoding::UTF_8).freeze

  def setup
    super
    skip "this file system takes only UTF-8 names" unless odd_names?
  end

  def odd_names?
    File.write(File.join(@home, ODD), "")
    File.delete(File.join(@home, ODD))
    true
  rescue Errno::EILSEQ
    false
  end

  def session(folder, name, id)
    FileUtils.mkdir_p(folder)
    write_records(File.join(folder, "#{name}.jsonl"), head(id), spoken("u1", nil, "user", words("asked #{id}")))
  end

  def test_a_session_file_with_an_odd_name_leaves_the_others_in_the_list
    folder = File.join(@home, "sessions")
    session(folder, "good", "good-id")
    session(folder, ODD, "odd-id")

    %i[used created].each do |order|
      listed = TLRuby::Session::List.new(folder, order: order).all

      assert_equal %w[good-id odd-id], listed.map(&:id).sort, "sorted by #{order}"
    end
  end

  def test_a_session_file_with_an_odd_name_leaves_the_others_to_be_found_by_id
    folder = File.join(@home, "sessions")
    session(folder, "good", "good-id")
    session(folder, ODD, "odd-id")

    { "good-id" => "good", "odd-id" => ODD }.each do |id, name|
      found = TLRuby::Session::Store.find(id, home: @home, cwd: "/work", folder: folder)

      assert_equal File.join(folder, "#{name}.jsonl").b, found.b
    end
  end

  def test_a_session_file_with_an_odd_name_can_be_named_by_its_path
    path = File.join(@home, "#{ODD}.jsonl")
    session(@home, ODD, "odd-id")

    assert_equal path, TLRuby::Session::List.find(path, home: @home, cwd: @cwd)
    assert_equal path, TLRuby::Session::Store.find(path, home: @home, cwd: @cwd)
  end

  # The bytes of the path, as the note's "from" writes them.
  def written(from) = from.b.gsub(/\\(\\|x\h\h)/) { _1 == "\\\\" ? "\\" : _1[2, 2].to_s.hex.chr }

  def test_what_has_an_odd_name_goes_to_the_trash_and_the_note_says_how_to_move_it_back
    trash = TLRuby::Trash.new(File.join(@home, "agent"))
    target = put("back\\slash/#{ODD}.jsonl", "kept")

    made = trash.take(target, "session-#{ODD}")
    note = JSON.parse(File.read(File.join(made, TLRuby::Trash::NOTE), encoding: Encoding::UTF_8))

    assert_predicate made, :valid_encoding?
    assert_match(/session-caf-/, "#{File.basename(made)}-")
    assert_includes note.fetch("from"), "caf\\xE9.jsonl"
    assert_includes note.fetch("escaped"), "\\xNN"
    assert_equal target.b, written(note.fetch("from"))

    File.rename(File.join(made, File.basename(target)).b, written(note.fetch("from")))

    assert_equal "kept", File.read(target)
  end

  def test_the_note_of_a_plain_name_is_written_as_it_is
    target = put("plain\\name/file", "kept")

    made = TLRuby::Trash.new(File.join(@home, "agent")).take(target, "file")
    note = JSON.parse(File.read(File.join(made, TLRuby::Trash::NOTE), encoding: Encoding::UTF_8))

    assert_equal [target, false], [note.fetch("from"), note.key?("escaped")]
  end

  def skill(folder, name) = put("#{folder}/#{name}/SKILL.md", "---\nname: #{name.scrub}\ndescription: Does.\n---\nBody\n")

  def test_skills_and_templates_with_odd_names_leave_the_others_loaded
    agent = File.join(@home, ".tlruby", "agent")
    skill(".tlruby/agent/skills", "good")
    skill(".tlruby/agent/skills", ODD)
    put(".tlruby/agent/skills/#{ODD}.md", "---\ndescription: Loose.\n---\nBody\n")
    put(".tlruby/agent/skills/good/#{ODD}.sh", "true\n")
    put(".tlruby/agent/prompts/good.md", "Good template\n")
    put(".tlruby/agent/prompts/#{ODD}.md", "Odd template\n")

    skills = TLRuby::Skills.load(home: @home, cwd: @cwd, trusted: true, agent_dir: agent)
    templates = TLRuby::PromptTemplates.load(cwd: @cwd, trusted: true, agent_dir: agent)

    assert skills.find("good"), "the skill beside the odd ones is gone"
    assert templates.find("good"), "the template beside the odd one is gone"
  end

  def test_rules_and_folders_with_odd_names_leave_the_instructions_readable
    agent = File.join(@home, ".tlruby", "agent")
    FileUtils.mkdir_p(agent)
    put("work/.git/HEAD", "ref: refs/heads/main\n")
    put("work/.clinerules/good.md", "rule that is read\n")
    put("work/.clinerules/#{ODD}.md", "odd rule\n")
    put("work/#{ODD}/AGENTS.md", "rule of the odd folder\n")

    built = TLRuby::SystemPrompt.build(cwd: File.join(@cwd, ODD), agent_dir: agent, tools: %w[read],
                                       model: "claude-opus-5-5", provider: "anthropic")

    assert_includes built.text.scrub, "rule that is read"
  end

  def beside_and_under_odd_names
    put("work/.gitignore", "*.log\n")
    put("work/#{ODD}.txt", "needle\n")
    put("work/#{ODD}/inside.txt", "needle\n")
    put("work/good.txt", "needle\n")
  end

  def assert_all_found(pipeline, calls)
    calls.each do |name, arguments|
      result = call_tool(pipeline, name, arguments)

      refute result.is_error, "#{name}: #{text_of(result)}"
      assert_includes text_of(result), "good.txt", name
      assert_includes text_of(result), "caf", name
    end
  end

  SEARCHES = [["find", { "pattern" => "*.txt" }], ["grep", { "pattern" => "needle" }]].freeze

  def test_the_tools_find_and_show_what_lies_beside_and_under_odd_names
    beside_and_under_odd_names

    assert_all_found(builtin_pipeline(@cwd), [["ls", {}], *SEARCHES])
  end

  def test_the_searches_do_the_same_without_rg_and_fd
    beside_and_under_odd_names
    tools = [TLRuby::Tools::Find.new(cwd: @cwd, fd: nil), TLRuby::Tools::Grep.new(cwd: @cwd, rg: nil)]

    assert_all_found(TLRuby::Tools::Pipeline.new(ToolPipeline::Registry.new(tools)), SEARCHES)
  end

  def test_an_odd_name_given_as_a_file_is_looked_up_as_it_is
    target = put("work/#{ODD}.txt", "here")

    assert_equal target.b, TLRuby::Tools::Path.find("#{ODD}.txt", @cwd).last.b
  end

  def test_a_folder_with_odd_names_is_imported_but_for_those
    put(".pi/agent/settings.json", { "theme" => "dark" })
    put(".pi/agent/prompts/good.md", "good")
    put(".pi/agent/prompts/#{ODD}.md", "odd")
    put(".pi/agent/skills/review/#{ODD}.sh", "true\n")
    put(".pi/agent/sessions/#{ODD}/#{ODD}.jsonl", "")

    report = TLRuby::FolderImport.new(source: File.join(@home, ".pi", "agent"),
                                      target: File.join(@home, ".tlruby", "agent"), kind: :pi, cwd: @cwd)
                                 .import(%i[settings skills instructions sessions])

    assert File.exist?(File.join(@home, ".tlruby", "agent", "prompts", "good.md"))
    report.skipped.each { assert_predicate "#{_1.name}: #{_1.reason}", :valid_encoding? }
  end
end
