# frozen_string_literal: true

require "test_helper"
require "json"
require "socket"
require "support/approved_operations"
require "support/fake_llm"
require "support/npm_package"
require "support/pty_screen"

# The launcher of the npm package, run by node from the built package: where it
# installs, what it says, and that the program it starts is as the gem's own.
class NpmPackageTest < Minitest::Test
  include ApprovedOperations

  LAUNCHER_SOURCE = File.join(ProjectCopy::ROOT, "npm/bin/tlruby.js")
  VERSION_SAID = /\Atlruby (\d+\.\d+\.\d+)\n\z/
  VERSION = File.read(File.join(ProjectCopy::ROOT, "lib/tlruby.rb"))[/VERSION = "([^"]+)"/, 1]
  # The places for a Ruby that no environment variable moves.
  SYSTEM_RUBIES = "{/opt/rubies/*,{/opt/homebrew,/usr/local,/home/linuxbrew/.linuxbrew}/opt/ruby{,@*}}/bin/ruby"

  def setup
    assert_path_exists LAUNCHER_SOURCE, "the npm package is missing"
    skip "node is not installed" unless NpmPackage.node
    skip "the bundle keeps no .gem files to install from" unless NpmPackage.cached?

    @dir = NpmPackage.temporary("test")
    @home = NpmPackage.home(File.join(@dir, "home"))
    @project = File.join(@dir, "project")
    FileUtils.mkdir_p(@project)
  end

  def environment(own = {}) = NpmPackage.environment(@home, own)

  # The launcher where the installation of the Ruby of the tests is at hand.
  def ready(own = {}) = environment({ "XDG_DATA_HOME" => NpmPackage.installed }.merge(own))

  def launch(env, *argv, stdin: "", package: NpmPackage.built)
    NpmPackage.run(package, env, *argv, chdir: @project, stdin: stdin)
  end

  def data = NpmPackage.data(@home)

  def installations(folder = data) = Dir.children(folder).grep_v(/\A\./).sort

  def leftovers(folder = data) = Dir.exist?(folder) ? Dir.children(folder).grep(/\A\.installing-/) : []

  def assert_version(out, err, status, version = VERSION)
    assert_equal 0, status, err
    assert_equal version, out[VERSION_SAID, 1], out + err
  end

  # The text of the last message of the first request of +server+.
  def said(server)
    content = server.requests.fetch(0).spoken.fetch("messages").last.fetch("content")
    content.is_a?(String) ? content : content.map { |block| block["text"] }.join
  end

  def terminal(env, *argv, shell: PTYScreen::SHELL, &block)
    PTYScreen.run(argv, env: ENV.keys.to_h { |name| [name, nil] }.merge(env), chdir: @project, shell: shell, &block)
  end

  def wait_until(what, within: 60)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + patient(within)
    until yield
      flunk "waited #{within}s for #{what}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
  end

  # A RubyGems source that takes a request and never answers it.
  def silent_source
    server = TCPServer.new("127.0.0.1", 0)
    taken = []
    listener = Thread.new { loop { taken << server.accept } }
    yield "http://127.0.0.1:#{server.addr[1]}/", taken
  ensure
    listener&.kill&.join
    taken&.each(&:close)
    server&.close
  end

  # The installed gem itself, without the launcher: what it needs in the
  # environment and the command.
  def gem_itself
    folder = Dir[File.join(NpmPackage.installed, "tlruby/npm/*")].fetch(0)
    [{ "GEM_HOME" => folder, "GEM_PATH" => folder }, [RbConfig.ruby, File.join(folder, "bin/tlruby")]]
  end

  # Starts the launcher, in a process group of its own unless +command+ makes
  # one itself.
  def start(env, *argv, command: NpmPackage.command(NpmPackage.built), pgroup: true)
    spawn(env, *command, *argv, pgroup: pgroup, unsetenv_others: true, chdir: @project,
                                in: File::NULL, out: File::NULL, err: File::NULL)
  end

  def gone?(group)
    Process.kill(0, -group)
    false
  # macOS answers EPERM for a group of which only zombies are left.
  rescue Errno::ESRCH, Errno::EPERM
    true
  end

  def child_of(parent)
    listed, = Open3.capture2("ps", "-A", "-o", "pid=,ppid=")
    listed.lines.map { |line| line.split.map(&:to_i) }.find { |_, of| of == parent }.fetch(0)
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # A `ruby` in +folder+ that says it is Ruby +version+.
  def ruby_saying(folder, version)
    FileUtils.mkdir_p(folder)
    preload = File.join(folder, "old.rb")
    # RbConfig checks the version as it loads, so it is loaded first.
    File.write(preload, "require \"rbconfig\"\nObject.send(:remove_const, :RUBY_VERSION)\nRUBY_VERSION = #{version.dump}\n")
    script(File.join(folder, "ruby"), "exec '#{RbConfig.ruby}' -r'#{preload}' \"$@\"")
  end

  def script(path, body)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  # A search path with node on it and no ruby.
  def without_ruby
    bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(bin)
    File.symlink(NpmPackage.node, File.join(bin, "node"))
    bin
  end

  def skip_where_a_system_ruby_is
    found = Dir[SYSTEM_RUBIES].first
    skip "this machine has a Ruby at #{found}, which no test can take away" if found
  end

  # A Ruby of another version than the tests run on, of those mise holds.
  def another_ruby
    folders = Dir[File.join(ENV.fetch(CleanEnvironment::PROGRAMS), "ruby", "*")]
    releases = folders.select { |folder| File.basename(folder).match?(/\A\d+\.\d+\.\d+\z/) }
    others = releases.reject { |folder| File.basename(folder).start_with?(RUBY_VERSION[/\A\d+\.\d+/]) }
    newest = others.select { |folder| Gem::Version.new(File.basename(folder)) >= Gem::Version.new("3.4") }
                   .max_by { |folder| Gem::Version.new(File.basename(folder)) }
    newest ? File.join(newest, "bin/ruby") : skip("no other Ruby of 3.4 or newer is installed with mise")
  end

  # A copy of this checkout whose version is +version+, and its package.
  def package_of_version(version)
    copy = File.join(@dir, "checkout")
    FileUtils.mkdir_p(copy)
    %w[tlruby.gemspec LICENSE NOTICE README.md script npm lib exe sig docs].each do |name|
      FileUtils.cp_r(File.join(ProjectCopy::ROOT, name), copy)
    end
    main = File.join(copy, "lib/tlruby.rb")
    File.write(main, File.read(main).sub(/VERSION = "[^"]+"/, "VERSION = \"#{version}\""))
    NpmPackage.build(copy, File.join(@dir, "next-package"))
  end

  # What is below +folder+, with the time each file last changed.
  def snapshot(folder)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: folder).to_h { |name| [name, File.lstat(File.join(folder, name)).mtime] }
  end

  # -- the versions no longer used

  MARK = ".tlruby-npm"

  # A data folder of its own with a copy of the installation, so that no test
  # writes into the shared one.
  def upgraded
    base = File.join(@dir, "upgraded")
    FileUtils.cp_r(NpmPackage.installed, base)
    root = File.join(base, "tlruby/npm")
    [environment("XDG_DATA_HOME" => base), root, installations(root).fetch(0)]
  end

  def installation(version) = "#{version}-ruby3.3.0-x86_64-linux"

  # A folder below +root+ as the launcher leaves an installation, or without its
  # mark.
  def plant(root, name, mark: true)
    folder = File.join(root, name)
    FileUtils.mkdir_p(File.join(folder, "gems"))
    File.write(File.join(folder, "gems/file"), "x")
    File.write(File.join(folder, MARK), "") if mark
    folder
  end

  def start_tlruby(env, argument = "--help", package: NpmPackage.built)
    out, err, status = launch(env, argument, package: package)

    assert_equal 0, status, out + err
    err
  end

  def dead_pid
    pid = Process.spawn(RbConfig.ruby, "--disable=gems", "-e", "")
    Process.wait(pid)
    pid
  end

  def test_versions_no_longer_used_are_removed_and_the_newest_earlier_one_stays
    env, root, here = upgraded
    %w[0.0.2 0.0.9 0.0.10 99.0.0].each { |version| plant(root, installation(version)) }
    plant(root, "0.0.10.pre.1-ruby3.3.0-arm64-darwin24")
    other_ruby = "#{VERSION}-ruby3.3.0-x86_64-linux"
    plant(root, other_ruby)
    plant(root, ".removing-#{dead_pid}-#{installation("0.0.1")}")
    plant(root, ".removing-#{Process.pid}-#{installation("0.0.1")}")

    assert_equal "", start_tlruby(env)

    assert_equal [here, other_ruby, installation("0.0.10"), installation("99.0.0")].sort, installations(root)
    assert_equal [".removing-#{Process.pid}-#{installation("0.0.1")}"], Dir.children(root).grep(/\A\./)
  end

  def test_only_folders_the_launcher_made_are_removed_and_no_link_is_followed
    env, root, here = upgraded
    outside = plant(@dir, "outside")
    plant(root, installation("0.0.9"))
    plant(root, "backup")
    plant(root, installation("0.0.1"), mark: false)
    File.symlink(outside, File.join(root, installation("0.0.2")))
    File.write(File.join(root, installation("0.0.3")), "a file")
    File.symlink(File.join(outside, MARK), File.join(plant(root, installation("0.0.4"), mark: false), MARK))
    File.symlink(outside, File.join(plant(root, installation("0.0.5")), "linked"))
    kept = ["backup", *%w[0.0.1 0.0.2 0.0.3 0.0.4 0.0.9].map { |version| installation(version) }]

    start_tlruby(env)

    assert_equal [here, *kept].sort, installations(root)
    assert_path_exists File.join(outside, "gems/file"), "a link was followed"
  end

  # tlruby runs with its installation among its arguments.
  def test_a_version_a_program_is_running_from_is_kept
    env, root, = upgraded
    used = plant(root, installation("0.0.1"))
    unused = plant(root, installation("0.0.2"))
    plant(root, installation("0.0.9"))
    pid = Process.spawn(RbConfig.ruby, "--disable=gems", "-e", "sleep", used)

    start_tlruby(env)

    assert_equal [true, false], [used, unused].map { |folder| File.exist?(folder) }
  ensure
    if pid
      Process.kill(:KILL, pid)
      Process.wait(pid)
    end
  end

  # allium:runtime-ownership
  def test_another_installation_with_the_same_name_is_not_the_one_in_use
    env, root, here = upgraded
    mine = plant(root, installation("0.0.1"))
    plant(root, installation("0.0.9"))
    theirs = plant(File.join(@dir, "other/tlruby/npm"), installation("0.0.1"))
    wait = "$stdout.puts(:ready); $stdout.flush; $stdin.read"
    other = IO.popen([RbConfig.ruby, "--disable=gems", "-e", wait, theirs], "r+")

    assert_equal "ready\n", other.gets
    start_tlruby(env)

    refute_path_exists mine, "a program running from another data folder kept it"
    assert_path_exists theirs
    assert_equal [here, installation("0.0.9")].sort, installations(root)
  ensure
    other&.close
  end

  # allium:runtime-ownership
  def test_a_running_ruby_without_a_lock_keeps_its_installation_below_a_folder_with_a_tab
    assert_unlocked_running_installation_is_kept("data\there")
  end

  # allium:runtime-ownership
  def test_a_running_ruby_without_a_lock_keeps_its_installation_below_a_folder_with_a_newline
    assert_unlocked_running_installation_is_kept("data\nhere")
  end

  # allium:runtime-ownership
  def test_a_running_ruby_without_a_lock_keeps_its_installation_below_a_folder_with_a_space
    assert_unlocked_running_installation_is_kept("data here")
  end

  # allium:runtime-ownership
  def test_a_running_ruby_without_a_lock_keeps_its_installation_below_a_korean_folder
    assert_unlocked_running_installation_is_kept("데이터 폴더")
  end

  # allium:runtime-ownership
  def test_a_running_ruby_reached_through_a_link_with_a_tab_keeps_its_installation_until_it_ends
    assert_unlocked_running_installation_is_kept("real-home", link_name: "other\thome")
  end

  # allium:runtime-ownership
  def test_a_running_ruby_reached_through_a_link_with_a_newline_keeps_its_installation_until_it_ends
    assert_unlocked_running_installation_is_kept("real-home", link_name: "other\nhome")
  end

  # allium:runtime-ownership
  def test_a_ruby_of_another_data_folder_does_not_keep_an_idle_installation_beside_a_folder_with_a_tab
    assert_unlocked_running_installation_is_kept("data\there", other_data: "dataXhere")
  end

  # allium:runtime-ownership
  def test_a_ruby_of_another_data_folder_does_not_keep_an_idle_installation_beside_a_folder_with_a_newline
    assert_unlocked_running_installation_is_kept("data\nhere", other_data: "dataXXXhere")
  end

  # allium:runtime-ownership
  def test_a_running_ruby_below_a_folder_holding_another_data_path_after_a_space_keeps_its_installation
    assert_unlocked_running_installation_is_kept("place #{File.join(@dir, "suffix")}",
      other_data: "suffix", same_name: true)
  end

  # allium:runtime-ownership
  def test_a_running_ruby_below_a_folder_holding_another_data_path_after_an_equals_sign_keeps_its_installation
    assert_unlocked_running_installation_is_kept("place=#{File.join(@dir, "suffix")}",
      other_data: "suffix", same_name: true)
  end

  # allium:runtime-ownership
  def test_a_running_ruby_below_a_folder_holding_another_data_path_after_a_colon_keeps_its_installation
    assert_unlocked_running_installation_is_kept("place:#{File.join(@dir, "suffix")}",
      other_data: "suffix", same_name: true)
  end

  # allium:runtime-ownership
  def test_a_running_ruby_reached_through_a_link_holding_another_data_path_after_a_space_keeps_its_installation
    assert_unlocked_running_installation_is_kept("real-home", link_name: "alias #{File.join(@dir, "suffix")}",
      other_data: "suffix", same_name: true)
  end

  # allium:runtime-ownership
  def test_a_running_ruby_reached_through_a_link_holding_another_data_path_after_a_newline_keeps_its_installation
    assert_unlocked_running_installation_is_kept("real-home", link_name: "alias\n#{File.join(@dir, "suffix")}",
      other_data: "suffix", same_name: true)
  end

  # allium:runtime-ownership
  def test_a_ruby_of_a_separate_data_root_with_a_space_does_not_keep_an_idle_installation_of_the_same_name
    assert_idle_installation_is_removed_beside_a_ruby_below("other home")
  end

  # allium:runtime-ownership
  def test_a_ruby_of_a_separate_data_root_with_a_korean_name_and_a_space_does_not_keep_an_idle_installation_of_the_same_name
    assert_idle_installation_is_removed_beside_a_ruby_below("다른 폴더")
  end

  # allium:runtime-ownership
  def test_a_ruby_of_a_separate_data_root_with_a_tab_does_not_keep_an_idle_installation_of_the_same_name
    assert_idle_installation_is_removed_beside_a_ruby_below("other\thome")
  end

  # allium:runtime-ownership
  def test_a_ruby_of_a_separate_data_root_with_a_newline_does_not_keep_an_idle_installation_of_the_same_name
    assert_idle_installation_is_removed_beside_a_ruby_below("other\nhome")
  end

  # allium:runtime-ownership
  def test_a_diagnostic_instead_of_processes_never_authorizes_removal
    assert_unusable_process_list_removes_nothing { "process listing unavailable\n" }
  end

  # allium:runtime-ownership
  def test_a_diagnostic_mixed_with_valid_processes_never_authorizes_removal
    assert_unusable_process_list_removes_nothing { "  452 /usr/bin/editor\ntruncated\n  903 /usr/bin/env\n" }
  end

  # allium:runtime-ownership
  def test_an_unrecognized_program_under_the_install_root_never_authorizes_removal
    assert_unusable_process_list_removes_nothing { "ruby /tmp/tlruby/npm/unknown.rb\n" }
  end

  # allium:runtime-ownership
  def test_a_numberless_list_naming_a_sibling_cannot_authorize_removal
    assert_unusable_process_list_removes_nothing do |used|
      other = File.join(File.dirname(used), installation("0.0.2"))
      assert_path_exists other
      "ruby #{other}\n"
    end
  end

  # allium:runtime-ownership
  def test_a_well_formed_listing_missing_the_launcher_never_authorizes_removal
    assert_unusable_process_list_removes_nothing { "  1 /usr/bin/init\n" }
  end

  # allium:runtime-ownership
  def test_a_listing_missing_the_observer_never_authorizes_removal
    assert_unusable_process_list_removes_nothing(launcher: true) { "1 /sbin/init\n" }
  end

  # allium:runtime-ownership
  def test_a_diagnostic_on_the_error_stream_never_authorizes_removal
    assert_unusable_process_list_removes_nothing(warning: true) { "  1 /usr/bin/init\n" }
  end

  # allium:runtime-ownership
  def test_an_incomplete_command_among_processes_never_authorizes_removal
    assert_unusable_process_list_removes_nothing { "  452 /usr/bin/editor\n   903 \n" }
  end

  # allium:runtime-ownership
  def test_an_empty_process_list_removes_nothing_while_a_ruby_holds_an_installation
    assert_unusable_process_list_removes_nothing { "\n" }
  end

  # allium:runtime-ownership
  def test_a_blank_process_list_removes_nothing_while_a_ruby_holds_an_installation
    assert_unusable_process_list_removes_nothing { "   \n \t\n" }
  end

  # allium:runtime-ownership
  def test_a_process_list_of_nul_bytes_removes_nothing_while_a_ruby_holds_an_installation
    assert_unusable_process_list_removes_nothing { "\0\0\0\n" }
  end

  # allium:runtime-ownership
  def test_a_process_list_with_a_nul_in_a_record_removes_nothing_while_a_ruby_holds_an_installation
    assert_unusable_process_list_removes_nothing { "ruby\0--help\n" }
  end

  # allium:runtime-ownership
  def test_a_process_list_clipped_inside_an_installation_path_removes_nothing_while_a_ruby_holds_it
    assert_unusable_process_list_removes_nothing { |used| "ruby #{used.delete_suffix("-x86_64-linux")}\n" }
  end

  # allium:runtime-ownership
  def test_partial_output_of_a_failed_process_listing_removes_nothing_while_a_ruby_holds_an_installation
    assert_unusable_process_list_removes_nothing(status: 1) { "ruby --help\n" }
  end

  # allium:runtime-ownership
  def test_partial_output_with_a_spawn_error_removes_nothing_while_a_ruby_holds_an_installation
    failing = <<~JAVASCRIPT
      const listNow = held.spawnSync;
      held.spawnSync = (command, args, options) => {
        const listed = listNow(command, args, options);
        return args.includes('axww') ? { ...listed, error: new Error('listing broke off') } : listed;
      };
    JAVASCRIPT
    assert_unusable_process_list_removes_nothing(javascript: failing) { "ruby --help\n" }
  end

  # allium:runtime-ownership
  def test_a_running_ruby_below_a_data_folder_named_as_its_installation_keeps_it
    assert_unlocked_running_installation_is_kept(installation("0.0.1"), times: 1000)
  end

  # allium:runtime-ownership
  def test_a_running_ruby_deeper_below_a_folder_named_as_its_installation_keeps_it
    assert_unlocked_running_installation_is_kept("#{installation("0.0.1")}/inside")
  end

  # allium:runtime-ownership
  def test_a_running_ruby_reached_through_a_link_named_as_its_installation_keeps_it
    assert_unlocked_running_installation_is_kept("real-home", link_name: installation("0.0.1"))
  end

  # allium:runtime-ownership
  def test_a_listed_path_below_a_data_folder_named_as_its_installation_keeps_it_however_often_it_is_given
    assert_listed_installation_is_kept(installation("0.0.1"), times: 1000)
  end

  # allium:runtime-ownership
  def test_a_listed_path_below_installation_folders_twice_named_as_it_keeps_it
    assert_listed_installation_is_kept("alt/tlruby/npm/#{installation("0.0.1")}/inside")
  end

  # allium:runtime-ownership
  def test_a_listed_link_named_as_its_installation_keeps_it
    assert_listed_installation_is_kept("real-home", link_name: installation("0.0.1"))
  end

  # allium:runtime-ownership
  def test_a_process_list_of_only_its_header_removes_nothing_while_a_ruby_holds_an_installation
    assert_unusable_process_list_removes_nothing { "PID COMMAND\n" }
  end

  # allium:runtime-ownership
  def test_a_process_list_of_numbers_without_commands_removes_nothing_while_a_ruby_holds_an_installation
    assert_unusable_process_list_removes_nothing { "4242 \n 4243   \t\n" }
  end

  # allium:runtime-ownership
  def test_a_process_list_clipped_before_an_installation_name_removes_nothing_while_a_ruby_holds_it
    assert_unusable_process_list_removes_nothing { |used| "ruby #{File.dirname(used)}/\n" }
  end

  # A Ruby that holds no lock, as one started by an earlier launcher, and that
  # has nothing in its environment, runs from an old installation below
  # +data_name+, reached through the link +link_name+ when one is given, while
  # the launcher cleans up. Another one runs from an installation below
  # +other_data+ whose basename is that of an idle one here, or of the one in use
  # with +same_name+. Each is given its installation +times+ over. Once the first
  # one has ended, its installation goes too.
  def assert_unlocked_running_installation_is_kept(data_name, link_name: nil, other_data: "elsewhere",
    same_name: false, times: 1)
    base = File.join(@dir, data_name)
    FileUtils.mkdir_p(File.dirname(base))
    FileUtils.cp_r(NpmPackage.installed, base)
    root = File.join(base, "tlruby/npm")
    here = installations(root).fetch(0)
    used, idle, = ["0.0.1", "0.0.2", "0.0.9"].map do |version|
      File.join(root, installation(version)).tap { |folder| FileUtils.cp_r(File.join(root, here), folder) }
    end
    theirs = File.join(@dir, other_data, "tlruby/npm", File.basename(same_name ? used : idle))
    FileUtils.mkdir_p(File.dirname(theirs))
    FileUtils.cp_r(idle, theirs)
    program = <<~RUBY
      file = Dir[File.join(ARGV[0], "gems/tlruby-*/lib/tlruby.rb")].fetch(0)
      held = File.open(file)
      answer = lambda do
        $stdout.puts(File.exist?(file) && File.identical?(file, held) ? "uses" : "lost")
        $stdout.flush
      end
      answer.call
      $stdin.gets
      answer.call
      $stdin.read
    RUBY
    named = used
    if link_name
      link = File.join(@dir, link_name)
      FileUtils.mkdir_p(File.dirname(link))
      File.symlink(base, link)
      named = File.join(link, used.delete_prefix("#{base}/"))
    end
    running, other = [named, theirs].map do |folder|
      IO.popen([{}, RbConfig.ruby, "--disable=gems", "-e", program, *Array.new(times, folder)], "r+",
        unsetenv_others: true)
    end
    assert_equal ["uses\n", "uses\n"], [running.gets, other.gets]
    assert alive?(running.pid), "the Ruby using #{used.inspect} is not running"
    File.open(File.join(used, MARK)) do |mark|
      assert_equal 0, mark.flock(File::LOCK_EX | File::LOCK_NB), "a lock is held on #{used.inspect}"
    end

    start_tlruby(environment("XDG_DATA_HOME" => base))

    assert_equal [here, installation("0.0.1"), installation("0.0.9")].sort, installations(root)
    running.puts
    assert_equal "uses\n", running.gets
    running.close
    running = nil

    start_tlruby(environment("XDG_DATA_HOME" => base))

    assert_equal [here, installation("0.0.9")].sort, installations(root)
    assert_path_exists theirs
  ensure
    running&.close
    other&.close
  end

  # A Ruby runs from an installation of the data folder +other_name+, which no
  # link joins to this one, while the launcher clears up an idle installation of
  # the same name here.
  def assert_idle_installation_is_removed_beside_a_ruby_below(other_name)
    env, root, here = upgraded
    idle, = %w[0.0.1 0.0.9].map { |version| plant(root, installation(version)) }
    theirs = plant(File.join(@dir, other_name, "tlruby/npm"), File.basename(idle))
    wait = "$stdout.puts(:ready); $stdout.flush; $stdin.read"
    other = IO.popen([RbConfig.ruby, "--disable=gems", "-e", wait, theirs], "r+")

    assert_equal "ready\n", other.gets
    start_tlruby(env)

    assert_equal [here, installation("0.0.9")].sort, installations(root)
    assert_path_exists theirs
  ensure
    other&.close
  end

  # A Ruby holds a file of an old installation below +data_name+ while the
  # launcher sees the installation +times+ over, through +link_name+ where
  # given. Only the second listing includes the process numbers it asked for.
  def assert_listed_installation_is_kept(data_name, link_name: nil, times: 1)
    base = File.join(@dir, data_name)
    FileUtils.mkdir_p(File.dirname(base))
    FileUtils.cp_r(NpmPackage.installed, base)
    root = File.join(base, "tlruby/npm")
    here = installations(root).fetch(0)
    used, = %w[0.0.1 0.0.2 0.0.9].map { |version| plant(root, installation(version)) }
    named = used
    if link_name
      File.symlink(base, File.join(@dir, link_name))
      named = File.join(@dir, link_name, used.delete_prefix("#{base}/"))
    end
    listing = File.join(@dir, "processes")
    File.write(listing, "ruby #{Array.new(times, named).join(" ")}\n")
    tools = File.join(@dir, "tools")
    script(File.join(tools, "ps"), "cat '#{listing}'")
    program = <<~RUBY
      file = File.join(ARGV[0], "gems/file")
      held = File.open(file)
      answer = lambda do
        $stdout.puts(File.exist?(file) && File.identical?(file, held) ? "uses" : "lost")
        $stdout.flush
      end
      answer.call
      $stdin.gets
      answer.call
    RUBY
    running = IO.popen([RbConfig.ruby, "--disable=gems", "-e", program, used], "r+")
    assert_equal "uses\n", running.gets
    env = environment("XDG_DATA_HOME" => base)
    path = env.merge("PATH" => "#{tools}:#{env.fetch("PATH")}")

    before = installations(root)
    start_tlruby(path)
    assert_equal before, installations(root), "arguments alone cannot prove a complete snapshot"

    script(File.join(tools, "ps"), "echo \"$PPID node\"\necho \"$$ ps\"\nprintf '#{running.pid} '; cat '#{listing}'")
    start_tlruby(path)
    running.puts
    assert_equal "uses\n", running.gets
    assert_equal [here, installation("0.0.1"), installation("0.0.9")].sort, installations(root)
  ensure
    running&.close
  end

  # The launcher asks a ps of the test's own, which prints what the block makes
  # of the path of an installation a Ruby holds a file of, and ends with +status+.
  def assert_unusable_process_list_removes_nothing(status: 0, javascript: "", warning: false, launcher: false)
    env, root, = upgraded
    used, = %w[0.0.1 0.0.2 0.0.9].map { |version| plant(root, installation(version)) }
    before = installations(root)
    listing = File.join(@dir, "processes")
    File.binwrite(listing, yield(used))
    asked = File.join(@dir, "asked")
    tools = File.join(@dir, "tools")
    diagnostic = warning ? "echo 'incomplete list' >&2\necho \"  $PPID node\"\necho \"  $$ ps\"" : ""
    diagnostic = 'echo "  $PPID node"' if launcher
    script(File.join(tools, "ps"), ": > '#{asked}'\ncat '#{listing}'\n#{diagnostic}\nexit #{status}")
    package = package_with_barrier(NpmPackage.built, "unusable-list", javascript)
    program = <<~RUBY
      file = File.join(ARGV[0], "gems/file")
      held = File.open(file)
      answer = lambda do
        $stdout.puts(File.exist?(file) && File.identical?(file, held) ? "uses" : "lost")
        $stdout.flush
      end
      answer.call
      $stdin.gets
      answer.call
    RUBY
    running = IO.popen([RbConfig.ruby, "--disable=gems", "-e", program, used], "r+")
    assert_equal "uses\n", running.gets

    start_tlruby(env.merge("PATH" => "#{tools}:#{env.fetch("PATH")}"), package: package)

    assert_path_exists asked, "the launcher did not ask for the running programs"
    running.puts
    assert_equal "uses\n", running.gets
    assert_equal before, installations(root)
  ensure
    running&.close
  end

  # A copy of the package whose launcher, once it has chosen +folder+ and before
  # it starts Ruby from it, runs the launcher of +newer+ to its end and writes
  # to +report+ what that left.
  def package_held_before_ruby(folder, newer, report)
    copy = File.join(@dir, "held")
    FileUtils.cp_r(NpmPackage.built, copy)
    launcher = File.join(copy, "bin/tlruby.js")
    barrier = <<~JAVASCRIPT
      const held = require('child_process');
      const spawnNow = held.spawn;
      held.spawn = (command, args, options) => {
        if (args.includes('--disable=rubyopt') && args.includes(#{JSON.generate(folder)})) {
          const newer = held.spawnSync(process.execPath, [#{JSON.generate(File.join(newer, "bin/tlruby.js"))}, '--help'],
            { encoding: 'utf8', timeout: 60000 });
          const left = require('fs').readdirSync(#{JSON.generate(File.dirname(folder))});
          require('fs').writeFileSync(#{JSON.generate(report)},
            JSON.stringify({ status: newer.status, stderr: newer.stderr, left }));
        }
        return spawnNow(command, args, options);
      };
    JAVASCRIPT
    source = File.read(launcher)
    changed = source.sub(/^const \{ spawn, spawnSync \}/) { |line| "#{barrier}#{line}" }
    refute_equal source, changed, "the barrier found no place in the launcher"
    File.write(launcher, changed)
    copy
  end

  # allium:runtime-ownership
  def test_starting_tlruby_holds_its_installation_before_spawning_ruby
    env, root, here = upgraded
    plant(root, installation("9.0.0"))
    newer = package_of_version("9.8.7")
    report = File.join(@dir, "newer.json")
    held = package_held_before_ruby(File.join(root, here), newer, report)

    out, err, status = launch(env, "--help", package: held)

    assert_path_exists report, "no newer launcher ran before Ruby started"
    ran = JSON.parse(File.read(report))
    assert_equal 0, ran.fetch("status"), ran.fetch("stderr")
    assert_equal 0, status, out + err
    assert_includes ran.fetch("left"), here
    start_tlruby(env, package: newer)
    refute_includes installations(root), here, "it stayed once nothing ran from it"
  end

  def test_a_running_tlruby_keeps_its_installation_from_a_newer_one
    env, root, here = upgraded
    plant(root, installation("9.0.0"))
    newer = package_of_version("9.8.7")
    while_running = nil
    reply = lambda do |_|
      start_tlruby(env, package: newer)
      while_running = installations(root)
      FakeLLM.reply(FakeLLM.text_events("done"))
    end
    FakeLLM.run(reply) do |url, _|
      out, err, status = launch(FakeLLM.environment(url, @home, env), "-p", "hi")

      assert_equal ["done\n", 0], [out, status], err
    end

    assert_includes while_running, here
    start_tlruby(env, package: newer)
    refute_includes installations(root), here, "it stayed once nothing ran from it"
  end

  # -- launchers held at a barrier while others run

  # A launcher of a test: its process, where its barrier reports, what it wrote.
  Launched = Struct.new(:pid, :barrier, :out, :err, :status)

  # How long a launcher stays at a barrier nobody opens before it gives up.
  BARRIER_SECONDS = 180

  def teardown
    @launched.to_a.reject(&:status).each do |launched|
      begin
        Process.kill(:KILL, -launched.pid)
      rescue Errno::ESRCH
        # It ended by itself and only waits to be reaped.
      end
      Process.wait(launched.pid)
    end
  end

  # A copy of +package+ whose launcher runs +javascript+ before anything of its
  # own. There, +park()+ reports that it was reached and waits to be let go.
  def package_with_barrier(package, name, javascript)
    copy = File.join(@dir, name)
    FileUtils.cp_r(package, copy)
    launcher = File.join(copy, "bin/tlruby.js")
    barrier = <<~JAVASCRIPT
      const held = require('child_process');
      const disk = require('fs');
      const park = () => {
        disk.writeFileSync(#{JSON.generate("#{copy}.reached")}, '');
        const nap = new Int32Array(new SharedArrayBuffer(4));
        const until = Date.now() + #{patient(BARRIER_SECONDS) * 1000};
        while (!disk.existsSync(#{JSON.generate("#{copy}.go")})) {
          if (Date.now() > until) process.exit(97);
          Atomics.wait(nap, 0, 0, 20);
        }
      };
      #{javascript}
    JAVASCRIPT
    source = File.read(launcher)
    changed = source.sub(/^const \{ spawn, spawnSync \}/) { |line| "#{barrier}#{line}" }
    refute_equal source, changed, "the barrier found no place in the launcher"
    File.write(launcher, changed)
    copy
  end

  # Parks once the launcher is about to start Ruby from the installation +folder+.
  def package_parked_at_start(name, folder)
    package_with_barrier(NpmPackage.built, name, <<~JAVASCRIPT)
      const spawnNow = held.spawn;
      held.spawn = (command, args, options) => {
        if (args.includes(#{JSON.generate(folder)})) park();
        return spawnNow(command, args, options);
      };
    JAVASCRIPT
  end

  # Parks once the launcher has decided to remove the installation +folder+ and
  # is about to take it away. A launcher that takes it in another way, or leaves
  # it, runs through.
  def package_parked_before_removing(package, name, folder)
    package_with_barrier(package, name, <<~JAVASCRIPT)
      const renameNow = disk.renameSync;
      disk.renameSync = (from, to) => {
        if (from === #{JSON.generate(folder)} && to.includes('.removing-')) park();
        return renameNow(from, to);
      };
    JAVASCRIPT
  end

  def launch_aside(env, package, *argv)
    out = "#{package}.out"
    err = "#{package}.err"
    pid = Process.spawn(env, *NpmPackage.command(package), *argv, in: File::NULL, out: out, err: err,
                        unsetenv_others: true, chdir: @project, pgroup: true)
    Launched.new(pid, package, out, err, nil).tap { |launched| (@launched ||= []) << launched }
  end

  def ended?(launched)
    launched.status ||= Process.wait2(launched.pid, Process::WNOHANG)&.last
    !launched.status.nil?
  end

  def parked?(launched) = File.exist?("#{launched.barrier}.reached")

  def wait_for_barrier_or_end(launched)
    wait_until("#{File.basename(launched.barrier)} to reach its barrier or end") do
      parked?(launched) || ended?(launched)
    end
  end

  def let_go(launched) = File.write("#{launched.barrier}.go", "")

  def finish(launched)
    let_go(launched)
    wait_until("#{File.basename(launched.barrier)} to end") { ended?(launched) }
  end

  def assert_served(launched)
    err = File.read(launched.err)

    assert_equal 0, launched.status.exitstatus, err
    assert_equal VERSION, File.read(launched.out)[VERSION_SAID, 1], err
  end

  # The launcher said itself why it did not start, and Ruby never failed for a
  # missing installation.
  def assert_refused(launched)
    err = File.read(launched.err)

    assert_equal 1, launched.status.exitstatus, err
    assert_match(/^tlruby: /, err)
    refute_match(/GemNotFoundException|^\s+from /, err)
  end

  # For a launcher that started while another was retiring its installation:
  # one that got as far as Ruby keeps the installation until that has run.
  def assert_possession_or_refusal(launched, folder, cleaners)
    wait_for_barrier_or_end(launched)
    cleaners.each { |cleaner| finish(cleaner) }
    cleaners.each { |cleaner| assert_equal 0, cleaner.status.exitstatus, File.read(cleaner.err) }
    return assert_refused(launched) unless parked?(launched)

    assert_path_exists folder, "removed under a launcher that was about to start Ruby from it"
    finish(launched)
    assert_served(launched)
  end

  # An installation that is superseded, with the version before the newest one
  # of +newer+ installed, so that +newer+ removes it.
  def superseded_installation
    env, root, here = upgraded
    newer = package_of_version("9.8.7")
    start_tlruby(env, package: newer)
    plant(root, installation("9.0.0"))
    [env, root, here, newer]
  end

  # allium:runtime-ownership
  def test_a_start_that_outlasts_its_wait_for_a_paused_removal_keeps_its_installation_or_refuses
    env, root, here, newer = superseded_installation
    folder = File.join(root, here)
    cleaner = launch_aside(env, package_parked_before_removing(newer, "cleaner", folder), "--help")
    wait_for_barrier_or_end(cleaner)

    old = launch_aside(env, package_parked_at_start("old", folder), "--version")

    assert_possession_or_refusal(old, folder, [cleaner])
  end

  # allium:runtime-ownership
  def test_a_removal_decided_before_a_reinstall_does_not_take_the_new_installation
    env, root, here, newer = superseded_installation
    folder = File.join(root, here)
    first, second = %w[first-cleaner second-cleaner].map do |name|
      package_parked_before_removing(newer, name, folder)
    end
    first = launch_aside(env, first, "--help")
    wait_for_barrier_or_end(first)
    second = launch_aside(env, second, "--help")
    # One that waits for the first one instead of deciding beside it comes to
    # neither until that is let go.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + patient(15)
    sleep 0.02 until parked?(second) || ended?(second) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    finish(first)

    assert_equal 0, first.status.exitstatus, File.read(first.err)
    old = launch_aside(env, package_parked_at_start("old", folder), "--version")

    assert_possession_or_refusal(old, folder, [second])
  end

  # allium:runtime-ownership
  def test_a_start_keeps_its_installation_when_newer_versions_arrive_after_it_chose_it
    env, root, here = upgraded
    folder = File.join(root, here)
    newer = package_of_version("9.8.7")
    old = launch_aside(env, package_parked_at_start("old", folder), "--version")
    wait_for_barrier_or_end(old)

    assert parked?(old), File.read(old.err)
    File.rename(plant(File.join(@dir, "arriving"), installation("9.0.0")), File.join(root, installation("9.0.0")))
    start_tlruby(env, package: newer)

    assert_path_exists folder, "removed under a launcher that was about to start Ruby from it"
    finish(old)
    assert_served(old)
    start_tlruby(env, package: newer)
    refute_includes installations(root), here, "it stayed once nothing ran from it"
  end

  # allium:runtime-ownership
  def test_a_start_from_a_read_only_folder_keeps_its_installation_when_it_becomes_writable
    skip "root writes into a folder that is read-only" if Process.uid.zero?
    env, root, here, newer = superseded_installation
    folder = File.join(root, here)
    mode = File.stat(root).mode & 0o7777
    begin
      File.chmod(0o555, root)
      old = launch_aside(env, package_parked_at_start("old", folder), "--version")
      wait_for_barrier_or_end(old)

      assert parked?(old), File.read(old.err)
    ensure
      File.chmod(mode, root)
    end
    start_tlruby(env, package: newer)

    assert_path_exists folder, "removed under a launcher that was about to start Ruby from it"
    finish(old)
    assert_served(old)
  end

  def test_folders_the_launcher_did_not_make_stay_though_named_like_its_entries
    env, root, here, newer = superseded_installation
    gone = dead_pid
    unrelated = [".removing-#{gone}-unrelated", ".using-#{gone}-unrelated", ".using-#{gone}-#{here}",
                 ".removing-#{gone}-#{installation("0.0.2")}"]
    unrelated.each { |name| plant(root, name, mark: false) }

    start_tlruby(env, package: newer)

    assert_empty(unrelated.reject { |name| File.exist?(File.join(root, name, "gems/file")) })
  end

  def test_a_folder_in_the_place_of_its_own_lease_is_not_removed
    env, root, here, = superseded_installation
    package = package_with_barrier(NpmPackage.built, "own-name", <<~JAVASCRIPT)
      const own = require('path').join(#{JSON.generate(root)}, `.using-${process.pid}-` + #{JSON.generate(here)});
      disk.mkdirSync(own);
      disk.writeFileSync(require('path').join(own, 'kept'), 'x');
    JAVASCRIPT
    launched = launch_aside(env, package, "--version")
    finish(launched)

    assert_path_exists File.join(root, ".using-#{launched.pid}-#{here}", "kept"), File.read(launched.err)
    launched.status.success? ? assert_served(launched) : assert_refused(launched)
  end

  # allium:runtime-ownership
  def test_an_unmarked_installation_gone_during_the_mark_check_is_installed_again
    env, root, name = upgraded
    here = File.join(root, name)
    File.delete(File.join(here, MARK))
    aside = File.join(@dir, "gone")
    package = package_with_barrier(NpmPackage.built, "gone-at-check", <<~JAVASCRIPT)
      const lstatNow = disk.lstatSync;
      let gone = false;
      disk.lstatSync = (file, options) => {
        const found = lstatNow(file, options);
        if (!gone && file === #{JSON.generate(File.join(here, MARK))}) {
          gone = true;
          disk.renameSync(#{JSON.generate(here)}, #{JSON.generate(aside)});
        }
        return found;
      };
    JAVASCRIPT
    launched = launch_aside(env, package, "--version")
    finish(launched)

    assert_path_exists aside, "the mark of the unmarked installation was never checked"
    assert_served(launched)
  end

  # allium:runtime-ownership
  def test_a_retirement_candidate_that_is_no_longer_the_checked_folder_is_left_alone
    env, root, = upgraded
    old = plant(root, installation("0.0.1"))
    plant(root, installation("0.0.9"))
    leftover = plant(root, ".removing-#{dead_pid}-#{installation("0.0.2")}")
    other = File.join(@dir, "unrelated")
    FileUtils.mkdir_p(other)
    File.write(File.join(other, "kept"), "x")
    # Stands for another folder found where the old installation was retired to.
    replacement = plant(@dir, "replacement")
    package = package_with_barrier(NpmPackage.built, "changed-candidate", <<~JAVASCRIPT)
      const renameNow = disk.renameSync;
      let linked = false;
      const linkAfter = (call) => (file, ...rest) => {
        const found = call(file, ...rest);
        if (!linked && file === #{JSON.generate(File.join(leftover, MARK))}) {
          linked = true;
          renameNow(#{JSON.generate(leftover)}, #{JSON.generate(File.join(@dir, "checked-leftover"))});
          disk.symlinkSync(#{JSON.generate(other)}, #{JSON.generate(leftover)});
        }
        return found;
      };
      disk.lstatSync = linkAfter(disk.lstatSync);
      disk.openSync = linkAfter(disk.openSync);
      disk.renameSync = (from, to) => {
        renameNow(from, to);
        if (from === #{JSON.generate(old)} && to.includes('.removing-')) {
          renameNow(to, #{JSON.generate(File.join(@dir, "retired-original"))});
          renameNow(#{JSON.generate(replacement)}, to);
        }
      };
    JAVASCRIPT
    launched = launch_aside(env, package, "--help")
    finish(launched)

    assert_equal 0, launched.status.exitstatus, File.read(launched.err)
    assert_path_exists File.join(@dir, "checked-leftover"), "the interrupted candidate was never changed"
    assert_path_exists File.join(@dir, "retired-original"), "the active candidate was never changed"
    retired = File.join(root, ".removing-#{launched.pid}-#{installation("0.0.1")}")
    preserved = {
      behind_the_link: File.join(other, "kept"),
      in_the_replacement: File.join(retired, "gems/file")
    }.transform_values { |file| File.file?(file) ? File.read(file) : nil }

    assert_equal({ behind_the_link: "x", in_the_replacement: "x" }, preserved, File.read(launched.err))
  end

  def test_the_version_is_shown_without_removing_anything
    env, root, = upgraded
    %w[0.0.1 0.0.9].each { |version| plant(root, installation(version)) }
    before = installations(root)

    %w[--version -v].each { |argument| start_tlruby(env, argument) }

    assert_equal before, installations(root)
  end

  def test_an_old_version_that_cannot_be_removed_does_not_stop_the_start
    skip "root removes anything" if Process.uid.zero?
    env, root, = upgraded
    File.chmod(0o500, File.join(plant(root, installation("0.0.1")), "gems"))
    removable = plant(root, installation("0.0.2"))
    plant(root, installation("0.0.9"))

    err = start_tlruby(env)

    assert_includes err, "tlruby: could not remove "
    refute_path_exists removable
  ensure
    Dir.glob(File.join(@dir, "upgraded/**/gems"), File::FNM_DOTMATCH).each { |folder| File.chmod(0o700, folder) }
  end

  def test_nothing_is_removed_when_the_running_programs_cannot_be_listed
    env, root, = upgraded
    %w[0.0.1 0.0.9].each { |version| plant(root, installation(version)) }
    before = installations(root)
    only_node = File.join(@dir, "only-node")
    FileUtils.mkdir_p(only_node)
    File.symlink(NpmPackage.node, File.join(only_node, "node"))

    start_tlruby(env.merge("PATH" => only_node, "TLRUBY_RUBY" => RbConfig.ruby))

    assert_equal before, installations(root)
  end

  # A finite list of processes, made up and printed by a ps of the test's own:
  # many arguments naming an installation of the same basename in another data
  # folder, then one naming a used installation through a link.
  # allium:runtime-ownership
  def test_a_long_list_of_arguments_with_the_same_basename_is_cleared_up_in_time
    env, root, here = upgraded
    used, idle, = %w[0.0.1 0.0.2 0.0.9].map { |version| plant(root, installation(version)) }
    theirs = plant(File.join(@dir, "elsewhere/tlruby/npm"), installation("0.0.2"))
    link = File.join(@dir, "linked")
    File.symlink(File.join(@dir, "upgraded"), link)
    listing = File.join(@dir, "processes")
    File.write(listing, " 1 ruby #{Array.new(3000, theirs).join(" ")}\n 2 ruby #{link}/tlruby/npm/#{File.basename(used)}\n")
    tools = File.join(@dir, "tools")
    FileUtils.mkdir_p(tools)
    script(File.join(tools, "ps"), "echo \"$PPID node\"\necho \"$$ ps\"\ncat '#{listing}'")
    package = package_with_barrier(NpmPackage.built, "long-list", "")

    launched = launch_aside(env.merge("PATH" => "#{tools}:#{env.fetch("PATH")}"), package, "--help")
    wait_until("the launcher to clear up a long list of processes", within: 30) { ended?(launched) }

    assert_equal 0, launched.status.exitstatus, File.read(launched.err)
    assert_equal [here, installation("0.0.1"), installation("0.0.9")].sort, installations(root)
    refute_path_exists idle
    assert_path_exists theirs
  end

  # -- what is typed and piped

  def test_without_arguments_the_screen_starts
    FakeLLM.run(text: "hello") do |url, _|
      terminal(FakeLLM.environment(url, @home, ready), *NpmPackage.command(NpmPackage.built)) do |screen|
        screen.wait_for("───", within: 20.0)
        screen.key(:ctrl_c)
        screen.key(:ctrl_d)
        screen.wait_for("DONE")

        assert_equal "0", screen.output[/EXIT (\d+)/, 1]
        assert screen.restored?, screen.output
      end
    end
  end

  def test_arguments_with_blanks_and_hangul_reach_tlruby_unchanged
    typed = "두 칸  띄운   글 'a b' \"c\" $HOME * ; %s"
    FakeLLM.run(text: "answer") do |url, server|
      out, err, status = launch(FakeLLM.environment(url, @home, ready), "-p", typed)

      assert_equal ["answer\n", 0], [out, status], err
      assert_equal typed, said(server)
    end
  end

  def test_the_exit_code_and_errors_are_those_of_tlruby_itself
    env, command = gem_itself
    _, own_err, own = Open3.capture3(environment(env), *command, "--no-such-option",
                                     chdir: @project, unsetenv_others: true)
    _, err, status = launch(ready, "--no-such-option")

    refute_equal 0, own.exitstatus
    assert_equal [own.exitstatus, own_err], [status, err]
  end

  def test_folders_with_blanks_in_their_paths_install_and_run
    spaced = File.join(@dir, "my folder 폴더")
    package = File.join(spaced, "the package")
    FileUtils.mkdir_p(spaced)
    FileUtils.cp_r(NpmPackage.built, package)
    @home = NpmPackage.home(File.join(spaced, "my home"))
    @project = File.join(spaced, "my project")
    FileUtils.mkdir_p(@project)

    assert_version(*launch(environment, "--version", package: package))
    assert_version(*launch(environment, "--version", package: package))
    assert_equal 1, installations.size
  end

  def test_text_on_standard_input_reaches_tlruby
    FakeLLM.run(text: "answer") do |url, server|
      out, err, status = launch(FakeLLM.environment(url, @home, ready), "-p", stdin: "파이프로 넘긴 글\n")

      assert_equal ["answer\n", 0], [out, status], err
      assert_includes said(server), "파이프로 넘긴 글"
    end
  end

  # -- one run after another

  def test_the_first_run_installs_into_tlrubys_own_folder_and_runs
    out, err, status = launch(environment, "--version")

    assert_version(out, err, status)
    key = "#{VERSION}-ruby#{RUBY_VERSION}-#{RbConfig::CONFIG.fetch("arch")}"
    assert_equal [key], installations
    assert_path_exists File.join(data, key, "gems/tlruby-#{VERSION}/exe/tlruby")
    assert_path_exists File.join(data, key, MARK)
    assert_empty leftovers
  end

  def test_the_second_run_installs_nothing
    env = ready
    NpmPackage.home(@home, "http://127.0.0.1:9/")
    before = snapshot(NpmPackage.installed)

    out, err, status = launch(env, "--version")

    assert_version(out, err, status)
    assert_equal "", err
    assert_equal before, snapshot(NpmPackage.installed)
  end

  def test_a_newer_package_installs_beside_the_older_one
    assert_version(*launch(environment, "--version"))
    older = installations
    package = package_of_version("9.8.7")

    out, err, status = launch(environment, "--version", package: package)

    assert_version(out, err, status, "9.8.7")
    assert_includes err, "installing tlruby 9.8.7"
    assert_equal older, installations & older
    assert_equal 2, installations.size
    assert_version(*launch(environment, "--version"))
  end

  def test_another_ruby_gets_an_installation_of_its_own
    other = another_ruby
    assert_version(*launch(environment, "--version"))

    out, err, status = launch(environment("TLRUBY_RUBY" => other), "--version")

    assert_version(out, err, status)
    version = File.basename(File.dirname(other, 2))
    assert_includes err, "(Ruby #{version})"
    assert_equal 2, installations.size
    assert_equal 1, installations.grep(/-ruby#{Regexp.escape(version)}-/).size
    FakeLLM.run(text: "from the other") do |url, _|
      out, err, status = launch(FakeLLM.environment(url, @home, environment("TLRUBY_RUBY" => other)), "-p", "hi")

      assert_equal ["from the other\n", 0], [out, status], err
    end
  end

  def test_two_first_runs_at_once_both_end_well
    env = environment
    runs = Array.new(2) { Thread.new { launch(env, "--version") } }.map(&:value)

    runs.each { |run| assert_version(*run) }
    assert_equal 1, installations.size
    assert_empty leftovers
  end

  def test_a_first_run_killed_midway_installs_again
    silent_source do |url, taken|
      NpmPackage.home(@home, url)
      pid = start(environment, "--version")
      wait_until("the installation to ask for gems") { taken.any? && leftovers.any? }
      Process.kill(:KILL, -pid)
      Process.wait(pid)
      wait_until("the installation to end") { gone?(pid) }
    end
    assert_equal 1, leftovers.size
    assert_empty installations
    NpmPackage.home(@home)

    assert_version(*launch(environment, "--version"))
    assert_empty leftovers
    assert_equal 1, installations.size
  end

  def test_ctrl_c_while_installing_leaves_nothing_behind
    silent_source do |url, taken|
      NpmPackage.home(@home, url)
      pid = start(environment, "--version")
      wait_until("the installation to ask for gems") { taken.any? && leftovers.any? }
      Process.kill(:INT, -pid)
      _, status = Process.wait2(pid)

      assert_equal Signal.list.fetch("INT"), status.termsig, status.inspect
    end
    assert_empty leftovers
    assert_empty installations
  end

  # -- what can be missing

  def test_without_any_ruby_it_says_what_is_needed_and_how_to_install_it
    skip_where_a_system_ruby_is

    out, err, status = launch(environment("PATH" => without_ruby), "--version")

    assert_equal ["", 1], [out, status]
    assert_includes err, "tlruby: needs Ruby 3.3 or newer"
    assert_includes err, "no ruby in PATH"
    assert_includes err, "mise use -g ruby@"
    assert_includes err, "https://www.ruby-lang.org/en/documentation/installation/"
    assert_includes err, "TLRUBY_RUBY"
    refute_path_exists data
  end

  def test_an_older_ruby_is_named_and_refused
    skip_where_a_system_ruby_is
    old = ruby_saying(File.join(@dir, "old"), "3.2.6")

    out, err, status = launch(environment("PATH" => "#{File.dirname(old)}:#{without_ruby}"), "--version")

    assert_equal ["", 1], [out, status]
    assert_includes err, "needs Ruby 3.3 or newer"
    assert_includes err, "#{old} is Ruby 3.2.6"
    refute_path_exists data
  end

  def test_a_ruby_ratatui_has_no_build_for_is_named_and_refused
    skip_where_a_system_ruby_is
    newer = ruby_saying(File.join(@dir, "newer"), "4.2.0")

    out, err, status = launch(environment("PATH" => "#{File.dirname(newer)}:#{without_ruby}"), "--version")

    assert_equal ["", 1], [out, status]
    assert_includes err, "tlruby: needs Ruby 3.3 or newer, older than 4.2, and none was found."
    assert_includes err, "#{newer} is Ruby 4.2.0"
    _, err, status = launch(environment("TLRUBY_RUBY" => newer), "--version")

    assert_equal 1, status, err
    assert_includes err, "which is Ruby 4.2.0; tlruby needs Ruby 3.3 or newer, older than 4.2."
    refute_path_exists data
  end

  def test_a_supported_ruby_is_taken_where_the_one_of_path_is_too_new
    newer = ruby_saying(File.join(@dir, "newer"), "4.2.0")
    script(File.join(@home, ".asdf/installs/ruby/#{RUBY_VERSION}/bin/ruby"), "exec '#{RbConfig.ruby}' \"$@\"")
    env = ready("PATH" => "#{File.dirname(newer)}:#{without_ruby}")

    assert_version(*launch(env, "--version"))
  end

  # The launcher names the bound in one place; this holds it to the gem's.
  def test_the_launcher_takes_the_rubies_ratatui_is_built_for
    bound = Gem.loaded_specs.fetch("ratatui-rb").required_ruby_version.requirements.find { |sign, _| sign == "<" }
    skip "the ratatui-rb of this bundle is built from its source, which names no bound" unless bound

    assert_includes File.read(LAUNCHER_SOURCE), "const BEFORE = '#{bound.last}';"
  end

  def test_the_ruby_that_tlruby_ruby_names_is_the_only_one_tried
    old = ruby_saying(File.join(@dir, "old"), "3.2.6")
    { old => "#{old}, which is Ruby 3.2.6", "/no/such/ruby" => "/no/such/ruby, which cannot be run",
      "ruby" => "must be the full path" }.each do |named, saying|
      _, err, status = launch(environment("TLRUBY_RUBY" => named), "--version")

      assert_equal 1, status, err
      assert_includes err, "TLRUBY_RUBY"
      assert_includes err, saying
    end
    refute_path_exists data
  end

  def test_a_ruby_of_a_version_manager_is_found_where_path_has_none_that_will_do
    old = ruby_saying(File.join(@dir, "old"), "3.2.6")
    # The newest suitable one is used: the older one in rbenv would have to
    # install, and no source answers.
    ruby_saying(File.join(@home, ".rbenv/versions/3.3.0/bin"), "3.3.0")
    script(File.join(@home, ".asdf/installs/ruby/#{RUBY_VERSION}/bin/ruby"), "exec '#{RbConfig.ruby}' \"$@\"")
    env = ready("PATH" => "#{File.dirname(old)}:#{without_ruby}")
    NpmPackage.home(@home, "http://127.0.0.1:9/")

    assert_version(*launch(env, "--version"))
  end

  def test_without_the_network_it_shows_gems_error_and_leaves_nothing
    NpmPackage.home(@home, "http://127.0.0.1:9/")

    out, err, status = launch(environment, "--version")

    assert_equal ["", 1], [out, status]
    assert_match(/^ERROR: /, err)
    assert_includes err, "tlruby: the installation failed and nothing was installed"
    assert_includes err, "network"
    assert_empty installations
    assert_empty leftovers
  end

  def test_a_folder_that_cannot_be_written_is_named
    skip "root writes everywhere" if Process.uid.zero?

    locked = File.join(@dir, "locked")
    FileUtils.mkdir_p(locked)
    File.chmod(0o500, locked)
    out, err, status = launch(environment("XDG_DATA_HOME" => locked), "--version")

    assert_equal ["", 1], [out, status]
    assert_includes err, "tlruby: cannot write to #{locked}/tlruby/npm"
    assert_includes err, "XDG_DATA_HOME"
    assert_empty Dir.children(locked)
  end

  # -- what is not to be trusted

  def test_the_project_folder_and_its_ruby_settings_do_not_reach_the_install_or_the_start
    marker = File.join(@dir, "ran")
    lib = File.join(@project, "lib")
    FileUtils.mkdir_p(lib)
    hostile = "File.write(#{marker.dump}, __FILE__)\n"
    %w[evil fileutils rbconfig].each { |name| File.write(File.join(lib, "#{name}.rb"), hostile) }
    File.write(File.join(@project, "Gemfile"), "#{hostile}gem \"a-gem-tlruby-has-not\"\n")
    File.write(File.join(@project, ".ruby-version"), "3.2.6\n")
    File.write(File.join(@project, "async-99.0.0.gem"), "not a gem")
    # As a shim of a version manager, which reads the folder it is run in.
    old = ruby_saying(File.join(@dir, "old"), "3.2.6")
    shims = File.join(@dir, "shims")
    script(File.join(shims, "ruby"),
           "if [ -f .ruby-version ]; then exec '#{old}' \"$@\"; fi\nexec '#{RbConfig.ruby}' \"$@\"")
    env = environment("RUBYOPT" => "-I#{lib} -revil", "RUBYLIB" => lib,
                      "BUNDLE_GEMFILE" => File.join(@project, "Gemfile"),
                      "RUBYGEMS_GEMDEPS" => File.join(@project, "Gemfile"))
    env["PATH"] = "#{shims}:#{env.fetch("PATH")}"

    assert_version(*launch(env, "--version"))
    assert_version(*launch(env, "--version"))
    refute_path_exists marker
  end

  def test_a_command_tlruby_runs_sees_the_users_own_environment
    call = FakeLLM.reply(FakeLLM.tool_events(["c1", "bash", { command: "env" }]))
    lib = File.join(@dir, "own lib")
    own = { "RUBYLIB" => lib, "RUBYOPT" => "-W0", "BUNDLE_GEMFILE" => File.join(@project, "Gemfile"),
            "GEM_HOME" => File.join(@dir, "own gems"), "GEM_PATH" => File.join(@dir, "own gems") }
    FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("seen"))) do |url, server|
      env = FakeLLM.environment(url, @home, ready(own))
      approve_operation(@home, @project, "bash", { command: "env" })
      _, err, status = launch(env, "-p", "show")

      assert_equal 0, status, err
      result = server.requests.fetch(1).json.fetch("messages").last.fetch("content").fetch(0).fetch("content")
      dump = result.is_a?(String) ? result : result.map { |block| block["text"] }.join
      seen = dump.scan(/^([A-Za-z_]\w*)=(.*)$/).to_h
      added = /\A(BUNDLE|GEM_|RUBY|TLRUBY)/
      # The one variable tlruby gives its commands.
      refute_empty seen.delete("TLRUBY_SESSION_ID").to_s
      assert_equal env.compact.select { |name, _| name.match?(added) }, seen.select { |name, _| name.match?(added) }
      assert_equal env["PATH"], seen["PATH"]
    end
  end

  def test_npm_runs_no_script_when_it_installs_the_package
    package = JSON.parse(File.read(File.join(NpmPackage.built, "package.json")))

    refute_includes package.keys, "scripts"
    refute_includes package.keys, "dependencies"
    # Without a binding.gyp npm makes up no install script.
    assert_empty Dir.glob("**/binding.gyp", base: NpmPackage.built)
  end

  # A RubyGems source that serves the folder of NpmPackage.source and notes
  # each path it is asked for.
  def noting_source
    root = NpmPackage.source.delete_prefix("file://")
    server = TCPServer.new("127.0.0.1", 0)
    asked = Queue.new
    listener = Thread.new { loop { Thread.new(server.accept) { |socket| serve(socket, root, asked) } } }
    yield "http://127.0.0.1:#{server.addr[1]}/", asked
  ensure
    listener&.kill&.join
    server&.close
  end

  def serve(socket, root, asked)
    while (line = socket.gets)
      verb, path = line.split
      nil while (header = socket.gets) && header != "\r\n"
      asked << path
      file = File.join(root, path.split("?").first)
      body = File.file?(file) ? File.binread(file) : ""
      socket.write("HTTP/1.1 #{File.file?(file) ? "200 OK" : "404 Not Found"}\r\nContent-Length: #{body.bytesize}\r\n\r\n")
      socket.write(body) unless verb == "HEAD"
    end
  rescue Errno::ECONNRESET, Errno::EPIPE
    # gem closed a connection it no longer needs.
  ensure
    socket.close
  end

  def test_tlruby_itself_comes_from_the_package_and_no_source_is_asked_for_it
    noting_source do |url, asked|
      NpmPackage.home(@home, url)

      assert_version(*launch(environment, "--version"))
      paths = Array.new(asked.size) { asked.pop }
      assert(paths.any? { |path| path.include?("async") }, paths.join("\n"))
      assert_empty paths.grep(/tlruby/)
    end
  end

  def test_the_users_gem_folders_are_not_changed
    own = File.join(@home, "own gems")
    FileUtils.mkdir_p(File.join(own, "gems"))
    File.write(File.join(own, "kept"), "")
    File.write(File.join(@home, ".gemrc"), "---\n:sources:\n- #{NpmPackage.source}\ngem: --user-install\n")
    of_ruby = Dir.children(File.join(Gem.default_dir, "specifications")).sort
    before = snapshot(own)

    assert_version(*launch(environment("GEM_HOME" => own, "GEM_PATH" => own), "--version"))

    assert_equal before, snapshot(own)
    assert_equal of_ruby, Dir.children(File.join(Gem.default_dir, "specifications")).sort
    # The launcher's folder of data: ~/.local/share, on macOS ~/Library's.
    data = File.dirname(NpmPackage.data(@home), 2)
    top = data.delete_prefix(File.join(@home, "")).split("/").first
    assert_equal [".gemrc", top, "own gems"].sort, Dir.children(@home).sort - [".tlruby"]
    assert_equal ["tlruby"], Dir.children(data)
  end

  # -- what it costs

  def test_a_second_run_costs_at_most_200_ms_more_than_the_gem_itself
    env, command = gem_itself
    median = lambda do |env, *command|
      times = Array.new(9) do
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        out, status = Open3.capture2e(env, *command, "--version", chdir: @project, unsetenv_others: true)
        assert status.success?, out
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - began
      end
      times.sort.fetch(4)
    end

    direct = median.call(environment(env), *command)
    launched = median.call(ready, *NpmPackage.command(NpmPackage.built))

    assert_operator launched - direct, :<=, 0.2, "direct #{direct.round(3)}s, launched #{launched.round(3)}s"
  end

  # -- what is said

  def test_one_line_says_what_is_installed_and_where_and_a_failure_shows_gems_error
    out, err, status = launch(environment, "--version")

    assert_version(out, err, status)
    folder = File.join(data, installations.fetch(0))
    assert_equal "tlruby: first run: installing tlruby #{VERSION} and the gems it needs into #{folder} " \
                 "(Ruby #{RUBY_VERSION})\n", err
    @home = NpmPackage.home(File.join(@dir, "another home"), "file://#{@dir}/nothing-here/")
    _, err, status = launch(environment, "--version")

    assert_equal 1, status
    assert_match(/\Atlruby: first run: installing .*\nERROR: /, err)
  end

  # -- signals

  def test_term_and_hup_sent_to_the_launcher_end_the_screen_as_they_end_tlruby
    { TERM: 143, HUP: 129 }.each do |signal, status|
      FakeLLM.run(text: "hello") do |url, _|
        terminal(FakeLLM.environment(url, @home, ready), *NpmPackage.command(NpmPackage.built)) do |screen|
          screen.wait_for("───", within: 20.0)
          launcher = screen.command_pid
          program = child_of(launcher)
          Process.kill(signal, launcher)
          screen.wait_for("DONE", within: 20.0)

          assert_equal status, screen.output[/EXIT (\d+)/, 1].to_i, signal.to_s
          assert screen.restored?, screen.output
          wait_until("tlruby to end", within: 10) { !alive?(program) }
        end
      end
    end
  end

  def test_int_sent_to_a_launcher_without_a_terminal_reaches_tlruby
    setsid = NpmPackage.program("setsid") or skip("setsid is not installed")
    env, command = gem_itself
    ends = [[env, command], [ready, NpmPackage.command(NpmPackage.built)]].map do |own, started|
      FakeLLM.run(FakeLLM.reply([FakeLLM.message_start], finish: :hang)) do |url, server|
        pid = start(FakeLLM.environment(url, @home, environment(own)), "-p", "wait",
                    command: [setsid, *started], pgroup: false)
        wait_until("the request") { server.requests.any? }
        Process.kill(:INT, pid)
        ended = nil
        wait_until("it to end", within: 10) { (ended = Process.wait2(pid, Process::WNOHANG)) }
        wait_until("tlruby to end", within: 10) { gone?(pid) }
        [ended.last.exitstatus, ended.last.termsig]
      end
    end

    assert_equal ends.first, ends.last
  end

  def test_ctrl_c_in_print_mode_ends_as_it_ends_tlruby_itself
    env, command = gem_itself
    ends = [[env, command], [ready, NpmPackage.command(NpmPackage.built)]].map do |own, started|
      FakeLLM.run(FakeLLM.reply([FakeLLM.message_start], finish: :hang)) do |url, server|
        terminal(FakeLLM.environment(url, @home, environment(own)), *started, "-p", "wait") do |screen|
          wait_until("the request") { server.requests.any? }
          screen.key(:ctrl_c)
          screen.wait_for("DONE", within: 20.0)
          [screen.output[/EXIT (\d+)/, 1], screen.restored?]
        end
      end
    end

    assert_equal ends.first, ends.last
  end
end
