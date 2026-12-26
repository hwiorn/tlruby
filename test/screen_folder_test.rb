# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/screen_folder"

# Screens show the paths of the folders a test makes, so a long temporary path
# wraps their lines or pushes them out of a window.
class ScreenFolderTest < Minitest::Test
  # The length every folder has: that of a short name in /private/tmp of macOS.
  LENGTH = "/private/tmp/tl-012345".length

  def test_the_folder_is_real_and_of_one_length_however_long_the_temporary_path_is
    Dir.mktmpdir("tlruby-a-temporary-folder-with-a-very-long-name-as-a-runner-may-have") do |long|
      before = ENV.fetch("TMPDIR", nil)
      ENV["TMPDIR"] = long
      made = ScreenFolder.make do |folder|
        assert_equal LENGTH, folder.length, folder
        assert_equal File.realpath(folder), folder, "a screen shows the real path"
        assert_equal 0o700, File.stat(folder).mode & 0o777
        File.write(File.join(folder, "kept"), "until the block ends")
        folder
      end

      refute_path_exists made
    ensure
      ENV["TMPDIR"] = before
    end
  end

  def test_without_a_block_the_folder_stays_and_each_call_makes_another
    first, second = Array.new(2) { ScreenFolder.make }

    refute_equal first, second
    assert File.directory?(first)
  ensure
    [first, second].compact.each { |folder| FileUtils.remove_entry(folder) }
  end
end
