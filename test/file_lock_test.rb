# frozen_string_literal: true

require "test_helper"
require "tlruby/file_lock"

# Two profiles can reach one settings.json or auth.json through links: whoever
# writes it must be the only writer, by whichever name it came.
class FileLockTest < Minitest::Test
  Lock = TLRuby::FileLock

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-lock"))
    @shared = folder("shared")
    @one = folder("one")
    @two = folder("two")
  end

  def teardown
    File.chmod(0o700, @shared)
    FileUtils.remove_entry(@dir)
  end

  def folder(name) = File.join(@dir, name).tap { |path| Dir.mkdir(path) }

  def link(folder, target, name = "settings.json")
    File.join(folder, name).tap { |path| File.symlink(target, path) }
  end

  def assert_one_lock(first, second)
    Lock.hold(first) do
      assert_raises(Lock::Busy, "#{second} did not wait for #{first}") { Lock.hold(second) { flunk } }
    end
  end

  def test_two_links_to_one_file_and_the_file_itself_take_one_lock
    real = File.join(@shared, "settings.json")
    File.write(real, "{}")
    first = link(@one, real)
    second = link(@two, "../shared/settings.json")

    assert_one_lock(first, second)
    assert_one_lock(second, real)
    assert_path_exists "#{real}.lock"
    refute_path_exists "#{first}.lock"
  end

  def test_a_file_not_there_yet_in_a_linked_folder_takes_one_lock
    File.symlink(@shared, File.join(@dir, "other"))

    assert_one_lock(File.join(@dir, "other", "auth.json"), File.join(@shared, "auth.json"))
  end

  def test_links_that_lead_to_a_file_not_there_yet_take_one_lock
    target = File.join(@shared, "settings.json")

    assert_one_lock(link(@one, target), link(@two, target))
  end

  def test_a_link_that_leads_to_no_folder_is_locked_beside_itself
    path = link(@one, File.join(@dir, "gone", "settings.json"))

    assert_equal :ran, Lock.hold(path) { :ran }
    assert_path_exists "#{path}.lock"
  end

  def test_links_that_go_round_are_locked_beside_the_name_given
    first = File.join(@one, "settings.json")
    File.symlink("settings.json", first)

    assert_equal :ran, Lock.hold(first) { :ran }
  end

  def test_a_link_into_a_folder_that_cannot_be_written_is_locked_beside_itself
    skip "root writes anywhere" if Process.uid.zero?

    real = File.join(@shared, "settings.json")
    File.write(real, "{}")
    path = link(@one, real)
    File.chmod(0o500, @shared)

    assert_equal :ran, Lock.hold(path) { :ran }
    assert_path_exists "#{path}.lock"
    refute_path_exists "#{real}.lock"
  end

  # What the block raises is its own, and is never taken for a lock that could
  # not be made: the block runs once.
  def test_an_error_of_the_block_is_passed_on_and_the_block_runs_once
    real = File.join(@shared, "settings.json")
    path = link(@one, real)
    runs = 0

    assert_raises(Errno::EACCES) do
      Lock.hold(path) do
        runs += 1
        raise Errno::EACCES
      end
    end
    assert_equal 1, runs
  end
end
