# frozen_string_literal: true

require "tmpdir"

module TLRuby
  # The files that hold the whole output of long commands, in the temporary
  # folder. Those of the user's that are old are removed, so that they do not
  # stay for ever, in memory where the folder is memory.
  module OutputFiles
    PREFIX = "tlruby-bash"
    # As Tools::OutputAccumulator names them, here and for shell lines.
    NAME = /\Atlruby-(?:bash|job|spill)-[0-9a-f]{16}\.log\z/
    NAMED = /tlruby-(?:bash|job|spill)-[0-9a-f]{16}\.log/
    DAYS_KEPT = 7
    DAY_SECONDS = 86_400
    # How many names of the folder are looked at, so that a full one costs
    # little.
    MOST_NAMES = 20_000

    # Removes the old files of +user+ in +folder+. Nothing that goes wrong is
    # worth a word to the user or worth stopping for.
    def self.sweep(folder = Dir.tmpdir, user: Process.euid, most: MOST_NAMES)
      before = Time.now - (DAYS_KEPT * DAY_SECONDS)
      Dir.each_child(folder, encoding: Encoding::BINARY).first(most).grep(NAME).each do |name|
        path = File.join(folder, name)
        stat = own(path, user)
        next unless stat && stat.mtime < before

        File.open(path, File::RDONLY | File::NONBLOCK | File::NOFOLLOW) do |file|
          next unless file.flock(File::LOCK_EX | File::LOCK_NB)

          held = file.stat
          now = own(path, user)
          File.unlink(path) if now && held.dev == now.dev && held.ino == now.ino && now.mtime < before
        end
      rescue SystemCallError
        # Another run removed it first, or the system keeps it: it is left.
      end
    rescue SystemCallError
      # A folder that cannot be listed has nothing to remove that we can see.
    end

    # Makes the files +text+ names new again, so that a session that is
    # continued keeps those it may read.
    def self.keep(text, folder = Dir.tmpdir, user: Process.euid)
      found = text.scan(NAMED) #: Array[String]
      found.uniq.each do |name|
        path = File.join(folder, name)
        File.utime(nil, nil, path) if own(path, user)
      rescue SystemCallError
        # It was removed already, which reading it says.
      end
    end

    # What more to say of +path+, which is not there, when it was one of these.
    def self.gone(path)
      return unless File.basename(path).b.match?(NAME)

      "tlruby removes the full output of a command after #{DAYS_KEPT} days, and the system may clear its " \
        "temporary folder. Run the command again if you need the output."
    end

    # The file at +path+ itself, never what a link leads to, when it is a
    # regular file of +user+'s.
    def self.own(path, user)
      stat = File.lstat(path)
      stat if stat.file? && stat.uid == user
    end
    private_class_method :own
  end
end
