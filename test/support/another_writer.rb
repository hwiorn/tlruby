# frozen_string_literal: true

require "json"

# Another tlruby that changes a file while the block runs: it holds the file's
# lock, writes +content+ to it and only then lets go.
module AnotherWriter
  # How long the block gets to run into the lock.
  HELD = 0.2

  def while_another_writes(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      waiting = Thread.new { yield }
      sleep HELD
      File.write(path, JSON.generate(content))
      lock.flock(File::LOCK_UN)
      waiting.value
    end
  end

  # Runs the block while the lock of +path+ is never let go of.
  def while_the_lock_is_kept(path)
    FileUtils.mkdir_p(File.dirname(path))
    File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      yield
    end
  end
end
