# frozen_string_literal: true

require "test_helper"
require "rbconfig"

# Every skill is looked at when tlruby starts, and what malloc gave out for that
# mostly stays with the process.
class SkillsMemoryTest < Minitest::Test
  SKILLS = 200
  SMAPS = "/proc/self/smaps_rollup"
  # In a process of its own, so that nothing the tests loaded or freed counts.
  SCRIPT = <<~'RUBY'
    lib, home = ARGV
    require "#{lib}/tlruby"
    own = -> { File.read("/proc/self/smaps_rollup")[/^Private_Dirty:\s+(\d+)/, 1].to_i }
    load_skills = lambda do
      TLRuby::Skills.load(home: home, cwd: home, trusted: false, agent_dir: "#{home}/agent")
    end
    TLRuby::Skills
    require "psych"
    GC.start
    before = own.call
    found = load_skills.call
    puts [found.skills.size, own.call - before].join(" ")
  RUBY

  # Too little is left of one large buffer to show in the figure above, so what a
  # read asks for is seen here.
  ASKED = <<~'RUBY'
    lib, path = ARGV
    require "#{lib}/tlruby"
    require "#{lib}/tlruby/resource_files"
    asked = []
    File.prepend(Module.new { define_method(:read) { |length = nil, *rest| asked << length; super(length, *rest) } })
    found = TLRuby::ResourceFiles.front_matter(path)
    puts [found["name"], asked.compact.max].join(" ")
  RUBY

  def test_the_front_matter_of_a_small_file_asks_for_no_more_than_the_file_holds
    Dir.mktmpdir("tlruby-skills-memory") do |home|
      path = File.join(home, "SKILL.md")
      File.write(path, "---\nname: small\ndescription: Does a thing.\n---\n\nBody.\n")

      assert_equal ["small", File.size(path).to_s], child(ASKED, path)
    end
  end

  def test_reading_two_hundred_small_skills_takes_memory_for_what_is_read
    skip "the memory of a process is read from /proc" unless File.readable?(SMAPS)

    Dir.mktmpdir("tlruby-skills-memory") do |home|
      SKILLS.times do |number|
        folder = File.join(home, "agent/skills/skill-#{number}")
        FileUtils.mkdir_p(folder)
        File.write(File.join(folder, "SKILL.md"),
                   "---\nname: skill-#{number}\ndescription: Does thing #{number} when asked.\n---\n\nBody.\n")
      end

      found, kilobytes = child(SCRIPT, home).map(&:to_i)

      assert_equal SKILLS, found
      # 3.6 MB as it is, 14.5 MB with a buffer of 128 KB for each file (Ruby 4.0).
      assert_operator kilobytes, :<, 8 * 1024, "200 small files took #{kilobytes} KB"
    end
  end

  private

  def child(script, argument)
    env = { "BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile"), "MALLOC_ARENA_MAX" => nil }
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-rbundler/setup", "-e", script,
                                      File.join(ProjectCopy::ROOT, "lib"), argument)

    assert_predicate status, :success?, err
    out.split
  end
end
