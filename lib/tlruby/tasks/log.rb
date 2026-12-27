# frozen_string_literal: true

require "securerandom"
require_relative "../key_mask"

module TLRuby
  class Tasks
    # A single writer from launch to EOF, adopted in place on promotion.
    class Log
      # @dynamic path
      attr_reader :path

      def initialize(dir)
        @dir = dir
        @mask = KeyMask::SHARED.stream
        @file = @identity = @path = nil
        @bytes = 0
      end

      def open
        return if @file

        path = File.join(@dir, "tlruby-job-#{SecureRandom.hex(8)}.log").freeze
        file = File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600)
        @file = file
        stat = file.stat
        @identity = [stat.dev, stat.ino]
        @path = path
        raise IOError, "Cannot lock job log" unless file.flock(File::LOCK_SH | File::LOCK_NB)

        file.binmode
        file.sync = true
      end

      def adopt(output)
        file, path, mask = output.release_spool
        @file = file
        stat = file.stat
        @identity = [stat.dev, stat.ino]
        @path = path.freeze
        @bytes = stat.size
        @mask = mask
        raise IOError, "Job log size limit reached" if @bytes > LOG_BYTES

        file.sync = true
      end

      def append(chunk) = write(@mask.push(chunk))

      def finish
        write(@mask.finish)
      ensure
        close
      end

      def close
        file = @file
        @file = nil
        file&.close
      end

      def discard
        close
        path = @path or return
        stat = File.lstat(path)
        File.unlink(path) if [stat.dev, stat.ino] == @identity
      rescue Errno::ENOENT
        # Already removed, not a path we should replace.
      end

      # Never follow a replacement path. Negative offsets count from the end.
      def page(offset, bytes)
        path = @path or return
        return unless bytes.positive?

        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          stat = file.stat
          next unless stat.file? && stat.owned? && (stat.mode & 0o777) == 0o600 &&
                      [stat.dev, stat.ino] == @identity && stat.nlink == 1

          size = stat.size
          file.seek(offset.negative? ? (size + offset).clamp(0, size) : offset)
          text = file.read([bytes, 131_072].min).to_s.dup.force_encoding(Encoding::UTF_8).scrub
          [KeyMask::SHARED.conceal(text).gsub(KeyMask::UNSEEN, ""), size]
        end
      rescue SystemCallError, IOError
        nil
      end

      def tail = page(-8192, 8192)&.first || "(log unavailable)"

      private

      def write(bytes)
        file = @file or raise IOError, "Job log is closed"
        room = LOG_BYTES - @bytes
        kept = bytes.byteslice(0, room).to_s
        unless kept.empty?
          written = file.write(kept)
          raise IOError, "Incomplete write to job log" unless written == kept.bytesize

          @bytes += written
        end
        raise IOError, "Job log size limit reached" if bytes.bytesize > room
      end
    end
  end
end
