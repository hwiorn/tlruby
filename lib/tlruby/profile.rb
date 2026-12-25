# frozen_string_literal: true

require "fileutils"
require "securerandom"

module TLRuby
  # The one folder that holds the settings, API keys, models, keyboard keys,
  # skills, instructions, sessions and logs of a profile. The default profile is
  # ~/.tlruby/agent, or what TLRUBY_CODING_AGENT_DIR names; every other one is
  # ~/.tlruby/profiles/<name>. Nothing is read across profiles.
  class Profile
    # A profile that cannot be used or made; the message says why.
    class Refused < StandardError; end

    DEFAULT = "default"
    # Letters and digits of any script, then also marks, "_", "." and "-".
    NAME = /\A[\p{L}\p{N}][\p{L}\p{M}\p{N}_.-]*\z/
    NAME_BYTES = 100
    STAGING = ".new-"

    # @dynamic name, folder, notices
    attr_reader :name, :folder, :notices

    # The profile of --profile (+option+), else of TLRUBY_PROFILE, else the
    # default one. It need not exist yet; see #exist? and #create.
    def self.select(home:, env:, option: nil, cwd: Dir.pwd)
      variable = env["TLRUBY_PROFILE"].to_s
      given = option || (variable unless variable.empty?)
      profile = new(given ? checked(given) : DEFAULT, home: home, env: env, cwd: cwd)
      profile.check
      profile
    end

    # +given+ as the name of a profile, or Refused.
    def self.checked(given)
      name = given.dup.force_encoding(Encoding::UTF_8)
      name = name.unicode_normalize(:nfc) if name.valid_encoding?
      unless name?(name)
        raise Refused, "\"#{printable(name)}\" is not a profile name: use letters, digits, \"_\", \"-\" and \".\", " \
                       "starting with a letter or a digit."
      end
      if name != DEFAULT && name.casecmp?(DEFAULT)
        raise Refused, "\"#{name}\" is too close to the default profile: write default."
      end

      name
    end
    private_class_method :checked

    def self.name?(name)
      name.valid_encoding? && name.bytesize <= NAME_BYTES && NAME.match?(name) && !name.include?("..")
    end
    private_class_method :name?

    # "default" and then the profiles there are, by name.
    def self.names(home)
      return [DEFAULT] if home.empty?

      root = File.join(home, ".tlruby", "profiles")
      found = Dir.children(root, encoding: Encoding::UTF_8).select { |entry| listed?(root, entry) }
      [DEFAULT, *found.sort]
    rescue Errno::ENOENT, Errno::ENOTDIR
      [DEFAULT]
    rescue SystemCallError => error
      raise Refused, "The profiles cannot be listed: #{reason(error)}."
    end

    def self.listed?(root, entry)
      name?(entry) && entry != DEFAULT && entry.unicode_normalize(:nfc) == entry &&
        File.lstat(File.join(root, entry)).directory?
    end
    private_class_method :listed?

    # A path a variable names, with "~" for +home+ and relative to +cwd+.
    def self.expand(path, home, cwd)
      path = path.sub(%r{\A~(?=/|\z)}) { home } unless home.empty?
      File.expand_path(File.absolute_path?(path) ? path : File.join(cwd, path))
    end

    # The folder of the sessions begun in +cwd+, below a profile's sessions.
    def self.session_folder_name(cwd) = "--#{cwd.sub(%r{\A[/\\]}, "").tr("/\\\\:", "-")}--"

    # +text+ without control and format characters, for a message.
    def self.printable(text) = text.dup.force_encoding(Encoding::UTF_8).scrub("?").gsub(/[\p{Cc}\p{Cf}\u2028\u2029]/, "?")

    # +path+ as a message shows it: below +home+ with a tilde, and printable.
    def self.shown(path, home)
      below = File.join(home, "")
      printable(!home.empty? && path.start_with?(below) ? "~/#{path.delete_prefix(below)}" : path)
    end

    # What the system says of +error+, without the path.
    def self.reason(error) = SystemCallError.new(nil, error.errno).message

    # Removes the staging folders that processes which are gone left in +root+.
    def self.sweep(root, prefix)
      Dir.children(root).each do |entry|
        pid = entry.b[/\A#{Regexp.escape(prefix)}(\d+)-\h+\z/, 1]
        FileUtils.rm_rf(File.join(root, entry)) if pid && !running?(pid.to_i)
      end
    end

    def self.running?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end
    private_class_method :running?

    def initialize(name, home:, env:, cwd:)
      @name = name
      @home = home
      @notices = [] #: Array[String]
      moved = env["TLRUBY_CODING_AGENT_DIR"].to_s
      if default?
        @folder = if !moved.empty? then Profile.expand(moved, home, cwd)
                  elsif !home.empty? then File.join(home, ".tlruby", "agent")
                  end
      else
        raise Refused, "HOME is not set, so there is no folder for profile #{name}." if home.empty?

        @folder = File.join(home, ".tlruby", "profiles", name)
        @notices << "TLRUBY_CODING_AGENT_DIR is not used: profile #{name} has its own folder." unless moved.empty?
      end
    end

    def default? = name == DEFAULT

    # The name to show on the status line and in /status, nil for the default.
    def label = (name unless default?)

    # What the command that reopens a session needs before --resume, or nil. A
    # name holds no character a shell reads.
    def reopen_arguments = ("--profile #{name}" unless default?)

    def exist? = default? || File.directory?(folder.to_s)

    # Where the sessions begun in +cwd+ are kept, or nil without a folder.
    def session_folder(cwd)
      own = folder
      File.join(own, "sessions", Profile.session_folder_name(cwd)) if own
    end

    # The path of +file+ in this profile, or of its folder, as a message shows it.
    def shown(file = nil) = Profile.shown(file ? File.join(folder.to_s, file) : folder.to_s, @home)

    # Refuses a named profile whose folder cannot be one of its own.
    def check
      path = folder
      return if default? || !path

      stat = File.lstat(path)
      problem = if stat.symlink? then "is a link; a profile folder has to be a folder of its own"
                elsif !stat.directory? then "is not a folder"
                elsif !File.writable?(path) || !File.executable?(path) then "cannot be written"
                end
      raise Refused, "#{shown}: profile #{name} #{problem}." if problem
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => error
      raise Refused, "Profile #{name} cannot be used: #{Profile.reason(error)}."
    end

    # The profiles whose names are close to this one's.
    def similar
      wanted = name.downcase
      Profile.names(@home).select { |other| other != name && close?(wanted, other.downcase) }
    end

    # What to say when this profile does not exist. +screen+ is false where
    # nothing can be asked, and then nothing is made.
    def missing(screen: true)
      said = +"There is no profile \"#{name}\"."
      near = similar
      said << " Did you mean #{near.join(" or ")}?" unless near.empty?
      said << " Profiles: #{Profile.names(@home).join(", ")}."
      said << " tlruby makes a profile only when it can ask: start it in a terminal with --profile #{name}." unless screen
      said
    end

    # Makes the folder of a named profile. The block gets a folder to fill; it
    # takes the profile's name only when the block returns, so an end in the
    # middle leaves no profile.
    def create
      path = folder.to_s
      taken = -> { File.exist?(path) || File.symlink?(path) }
      raise Refused, "Profile #{name} already exists." if default? || taken.call

      staging = stage(File.dirname(path))
      begin
        yield staging if block_given?
        raise Refused, "Profile #{name} already exists." if taken.call

        File.rename(staging, path)
      ensure
        FileUtils.rm_rf(staging)
      end
    rescue SystemCallError => error
      raise Refused, "Profile #{name} was not created: #{Profile.reason(error)}."
    end

    private

    def stage(root)
      FileUtils.mkdir_p(root, mode: 0o700)
      Profile.sweep(root, STAGING)
      staging = File.join(root, "#{STAGING}#{Process.pid}-#{SecureRandom.hex(4)}")
      Dir.mkdir(staging, 0o700)
      staging
    end

    # One name begins the other, or they are a slip or two apart.
    def close?(wanted, other)
      short, long = wanted.length <= other.length ? [wanted, other] : [other, wanted]
      return true if short.length >= 2 && long.start_with?(short)

      distance(wanted, other) <= (wanted.length <= 4 ? 1 : 2)
    end

    # Edits between two words, two swapped letters counting as one.
    def distance(from, to)
      rows = Array.new(from.length + 1) { |i| Array.new(to.length + 1) { |j| i.zero? ? j : 0 } }
      (1..from.length).each do |i|
        rows.fetch(i)[0] = i
        (1..to.length).each { |j| rows.fetch(i)[j] = step(rows, from, to, i, j) }
      end
      rows.fetch(from.length).fetch(to.length)
    end

    def step(rows, from, to, i, j)
      best = [rows.fetch(i - 1).fetch(j) + 1, rows.fetch(i).fetch(j - 1) + 1,
              rows.fetch(i - 1).fetch(j - 1) + (from[i - 1] == to[j - 1] ? 0 : 1)].min.to_i
      swapped = i > 1 && j > 1 && from[i - 1] == to[j - 2] && from[i - 2] == to[j - 1]
      swapped ? [best, rows.fetch(i - 2).fetch(j - 2) + 1].min.to_i : best
    end
  end
end
