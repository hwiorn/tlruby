# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "tmpdir"

# Folders for tests of a screen. A screen shows their paths, so they are short
# and have one length everywhere: a long temporary path, as of a CI runner on
# macOS, wraps the lines of the screen and pushes text below the fold of a
# window, and paths of one length wrap them alike on every machine.
module ScreenFolder
  # /tmp is a link on macOS, and tlruby shows the path behind it.
  ROOT = File.realpath(File.directory?("/tmp") && File.writable?("/tmp") ? "/tmp" : Dir.tmpdir)
  # The length of a folder: that of a short name in the /private/tmp of macOS.
  LENGTH = "/private/tmp/tl-012345".length
  NAME = [LENGTH - ROOT.length - "/tl-".length, 6].max

  # As Dir.mktmpdir: with a block the folder lasts as long as the block.
  def self.make
    folder = new_folder
    return folder unless block_given?

    begin
      yield folder
    ensure
      FileUtils.remove_entry(folder)
    end
  end

  def self.new_folder
    folder = File.join(ROOT, "tl-#{SecureRandom.alphanumeric(NAME)}")
    Dir.mkdir(folder, 0o700)
    folder
  rescue Errno::EEXIST
    retry
  end
  private_class_method :new_folder
end
