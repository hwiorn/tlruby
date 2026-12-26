# frozen_string_literal: true

module TLRuby
  # One writer at a time for a file that is read, changed and written again:
  # flock on "<file>.lock", which stays. The folder of the file must be there.
  module FileLock
    # Another process kept the lock too long.
    class Busy < StandardError; end

    TRIES = 50
    PAUSE = 0.02

    # Runs the block while this process holds the lock of +file+, and returns
    # what it returns.
    def self.hold(file)
      File.open("#{file}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        tries = TRIES
        until lock.flock(File::LOCK_EX | File::LOCK_NB)
          tries -= 1
          raise Busy, "another process holds its lock" if tries.zero?

          sleep(PAUSE)
        end
        yield
      end
    end
  end
end
