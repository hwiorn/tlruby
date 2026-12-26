# frozen_string_literal: true

require "fileutils"
require "json"
require "time"

module TLRuby
  # tlruby's trash, in the user's folder of its own. What is deleted is moved
  # into a new folder there, beside a note of where it came from, so that it can
  # be moved back.
  class Trash
    class Refused < StandardError; end

    # Written beside what was moved.
    NOTE = "from.json"
    # What the note says of a path that is not UTF-8, which JSON cannot hold.
    ESCAPED = "the path is not UTF-8: in \"from\", \\xNN is the byte NN in hexadecimal and \\\\ is one " \
              "backslash, as printf %b reads them"

    # @dynamic folder
    attr_reader :folder

    # +agent_dir+ is tlruby's folder of the user's. +shown+ writes a path as the
    # screen does.
    def initialize(agent_dir, rename: ->(from, to) { File.rename(from, to) }, clock: -> { Time.now },
                   shown: ->(path) { path })
      @folder = File.join(agent_dir, "trash")
      @rename = rename
      @clock = clock
      @shown = shown
    end

    # Moves the file, folder or link +target+ into a folder of its own, named
    # after +name+, and returns that folder. Raises Refused or a
    # SystemCallError, and then nothing is removed.
    def take(target, name)
      made = make(name)
      kept = File.join(made, File.basename(target))
      begin
        File.write(File.join(made, NOTE), "#{JSON.pretty_generate(note(target))}\n")
        move(target, kept)
      rescue SystemCallError, Refused
        FileUtils.remove_entry(made, true) unless File.exist?(kept) || File.symlink?(kept)
        raise
      end
      made
    end

    private

    def note(target)
      deleted = @clock.call.iso8601
      path = target.dup.force_encoding(Encoding::UTF_8)
      return { "from" => path, "deleted" => deleted } if path.valid_encoding?

      written = path.each_char.map do |char|
        next char.bytes.map { format("\\x%02X", _1) }.join unless char.valid_encoding?

        char == "\\" ? "\\\\" : char
      end
      { "from" => written.join, "escaped" => ESCAPED, "deleted" => deleted }
    end

    # A folder of its own for each delete: <time>-<name>, with a number when
    # that is there.
    def make(name)
      plain = name.dup.force_encoding(Encoding::UTF_8).scrub("-").gsub(/[^\p{Alnum}._-]+/, "-")
      stamp = "#{@clock.call.strftime("%Y%m%d-%H%M%S")}-#{plain[0, 60]}"
      FileUtils.mkdir_p(@folder, mode: 0o700)
      made = File.join(@folder, stamp)
      number = 1
      begin
        Dir.mkdir(made, 0o700)
      rescue Errno::EEXIST
        number += 1
        made = File.join(@folder, "#{stamp}-#{number}")
        retry
      end
      made
    end

    # Across file systems: copied, compared, and only then removed.
    def move(from, to)
      @rename.call(from, to)
    rescue Errno::EXDEV
      begin
        copy(from, to)
        raise Refused, "the copy in the trash differs: nothing was removed" unless same?(from, to)
      rescue SystemCallError, Refused
        FileUtils.remove_entry(to, true)
        raise
      end
      begin
        FileUtils.remove_entry(from)
      rescue SystemCallError => error
        raise Refused, "#{@shown.call(from)} is copied to the trash but could not be removed (#{error.class})"
      end
    end

    # A link is made again as a link; what it leads to is not read.
    def copy(from, to)
      stat = File.lstat(from)
      if stat.symlink?
        File.symlink(File.readlink(from), to)
      elsif stat.directory?
        Dir.mkdir(to, 0o700)
        Dir.each_child(from) { |name| copy(File.join(from, name), File.join(to, name)) }
        File.chmod(stat.mode & 0o7777, to)
      elsif stat.file?
        File.open(to, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| IO.copy_stream(from, file) }
        File.chmod(stat.mode & 0o7777, to)
      else
        raise Refused, "#{@shown.call(from)} is neither a file, a folder nor a link: nothing was removed"
      end
    end

    def same?(one, other)
      first = File.lstat(one)
      return false unless first.ftype == File.lstat(other).ftype

      case first.ftype
      when "link" then File.readlink(one) == File.readlink(other)
      when "directory"
        names = Dir.children(one).sort
        names == Dir.children(other).sort &&
          names.all? { |name| same?(File.join(one, name), File.join(other, name)) }
      else FileUtils.compare_file(one, other)
      end
    end
  end
end
