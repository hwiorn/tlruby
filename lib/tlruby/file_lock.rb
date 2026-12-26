# frozen_string_literal: true

module TLRuby
  # One writer at a time for a file that is read, changed and written again:
  # flock on "<file>.lock", which stays. It is beside the real file, so that
  # every link that leads to one file takes the same lock. The folder of the
  # file must be there.
  module FileLock
    # Another process kept the lock too long.
    class Busy < StandardError; end

    TRIES = 50
    PAUSE = 0.02

    # Runs the block while this process holds the lock of +file+, and returns
    # what it returns.
    def self.hold(file)
      beside(file) do |lock|
        tries = TRIES
        until lock.flock(File::LOCK_EX | File::LOCK_NB)
          tries -= 1
          raise Busy, "another process holds its lock" if tries.zero?

          sleep(PAUSE)
        end
        yield
      end
    end

    # The lock file of +file+, open and closed at the end of the block. Where
    # none can be made beside the real file, as in a folder that cannot be
    # written, it is beside the path as given.
    def self.beside(file)
      lock = begin
        create(File.realdirpath(file))
      rescue SystemCallError
        create(file)
      end
      begin
        yield lock
      ensure
        lock.close
      end
    end
    private_class_method :beside

    def self.create(file) = File.open("#{file}.lock", File::RDWR | File::CREAT, 0o600)
    private_class_method :create
  end
end
