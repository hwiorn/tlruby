# frozen_string_literal: true

require "test_helper"
require "json"
require "support/fake_llm"
require "tlruby/output_files"
require "tlruby/session/store"
require "tlruby/shell_line"
require "tlruby/tools/bash"
require "tlruby/tools/read"

# The whole output of a long command is kept in a file of the temporary folder.
# tlruby removes those of its own that are old.
class OutputFilesTest < Minitest::Test
  Files = TLRuby::OutputFiles
  DAY = 86_400

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-outputs"))
    @tmp = File.join(@dir, "tmp")
    Dir.mkdir(@tmp)
  end

  def teardown
    File.chmod(0o700, @tmp) if File.directory?(@tmp)
    FileUtils.remove_entry(@dir)
  end

  def output(digit, folder: @tmp) = File.join(folder, "tlruby-bash-#{digit.to_s * 16}.log")

  # Dir.tmpdir says what the environment says, as for a program started there.
  def in_temporary_folder(folder)
    before = ENV.fetch("TMPDIR", nil)
    ENV["TMPDIR"] = folder
    yield
  ensure
    ENV["TMPDIR"] = before
  end

  def aged(path, days)
    File.write(path, "out") unless File.exist?(path)
    time = Time.now - (days * DAY)
    File.utime(time, time, path)
    path
  end

  def test_old_files_of_its_own_are_removed_and_young_ones_stay
    old = aged(output(1), 8)
    young = aged(output(2), 6)

    Files.sweep(@tmp)

    refute_path_exists old
    assert_path_exists young
  end

  def test_only_the_exact_name_is_removed
    names = %w[tlruby-bash-0123456789abcde.log tlruby-bash-0123456789abcdef0.log tlruby-bash-0123456789ABCDEF.log
               tlruby-bash-0123456789abcdef.log.bak xtlruby-bash-0123456789abcdef.log pi-bash-0123456789abcdef.log
               notes.log]
    paths = names.map { |name| aged(File.join(@tmp, name), 30) }
    bytes = File.join(@tmp, "bad-\xFF".b)
    begin
      paths << aged(bytes, 30)
    rescue SystemCallError
      # A file system that takes UTF-8 names only has no such file to leave.
    end

    Files.sweep(@tmp)

    paths.each { |path| assert_path_exists path }
  end

  def test_links_and_folders_of_that_name_stay_and_so_does_what_a_link_leads_to
    target = aged(File.join(@dir, "target.txt"), 30)
    File.symlink(target, output(3))
    Dir.mkdir(output(4))
    File.utime(Time.now - (30 * DAY), Time.now - (30 * DAY), output(4))

    Files.sweep(@tmp)

    assert File.symlink?(output(3))
    assert_path_exists target
    assert File.directory?(output(4))
  end

  def test_the_files_of_another_user_stay
    old = aged(output(5), 30)

    Files.sweep(@tmp, user: Process.euid + 1)

    assert_path_exists old
  end

  def test_no_more_names_are_looked_at_than_the_bound
    5.times { |digit| aged(output(digit), 30) }

    Files.sweep(@tmp, most: 2)

    assert_equal 3, Dir.children(@tmp).size
  end

  def test_a_folder_that_is_not_there_or_takes_no_change_fails_nothing
    Files.sweep(File.join(@dir, "no-such-folder"))
    skip "root writes anywhere" if Process.uid.zero?

    old = aged(output(6), 30)
    File.chmod(0o500, @tmp)
    Files.sweep(@tmp)

    assert_path_exists old
  end

  def test_what_bash_and_a_shell_line_write_is_removed_when_old
    bash = TLRuby::Tools::Bash.new(cwd: @dir, tmp_dir: @tmp)
    runner = TLRuby::ShellLine::Runner.new(cwd: @dir, tmp_dir: @tmp)
    bash.execute({ "command" => "seq 1 3000" }, signal: nil)
    runner.run(TLRuby::ShellLine.parse("!seq 3000"), signal: nil)
    made = Dir.children(@tmp).map { |name| aged(File.join(@tmp, name), 8) }
    runner.close
    bash.close

    Files.sweep(@tmp)

    assert_equal 2, made.size
    assert_empty Dir.children(@tmp)
  end

  def test_a_start_of_the_program_removes_old_files
    old = aged(output(7), 8)
    young = aged(output(8), 1)

    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, _server|
      _out, err, status = FakeLLM.tlruby(url, "-p", "hi", env: { "TMPDIR" => @tmp }, home: @dir, chdir: @dir)
      assert_equal 0, status.exitstatus, err
    end

    refute_path_exists old
    assert_path_exists young
  end

  def test_a_session_that_is_continued_keeps_the_files_it_names
    named = aged(output(9), 6.9)
    other = aged(output("a"), 6.9)
    path = File.join(@dir, "s.jsonl")
    header = { type: "session", version: 3, id: "s1", timestamp: "2026-12-01T00:00:00.000Z", cwd: @dir }
    said = { type: "message", id: "u1", parentId: nil, timestamp: "2026-12-01T00:00:01.000Z",
             message: { role: "user", content: "Full output: #{named}", timestamp: 1 } }
    File.write(path, "#{JSON.generate(header)}\n#{JSON.generate(said)}\n")

    in_temporary_folder(@tmp) { TLRuby::Session::Store.open(path, cwd: @dir, warnings: StringIO.new) }

    assert_in_delta Time.now.to_f, File.mtime(named).to_f, 60
    assert_operator File.mtime(other), :<, Time.now - (6 * DAY)
  end

  def test_read_says_plainly_that_a_removed_output_file_is_gone
    read = TLRuby::Tools::Read.new(cwd: @dir)

    error = assert_raises(RuntimeError) { read.execute({ "path" => output("b") }, signal: nil) }

    assert_match(/\AENOENT: /, error.message)
    assert_includes error.message, "\ntlruby removes the full output of a command after 7 days, and the system " \
                                   "may clear its temporary folder. Run the command again if you need the output."
    plain = assert_raises(RuntimeError) { read.execute({ "path" => "gone.txt" }, signal: nil) }
    refute_includes plain.message, "7 days"
  end
end
