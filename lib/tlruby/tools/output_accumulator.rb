# frozen_string_literal: true

# Adapted from Pi's bash output accumulator
# (packages/coding-agent/src/core/tools/output-accumulator.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "securerandom"
require_relative "../key_mask"
require_relative "files"
require_relative "truncate"

module TLRuby
  module Tools
    # Keeps the end of a command's output, however long it is, and puts the
    # whole of it in a file once it no longer fits.
    class OutputAccumulator
      # How much of the end is kept: enough to cut the shown part from.
      ROLLING_BYTES = Truncate::MAX_BYTES * 2

      # @dynamic head
      attr_reader :head

      # @dynamic path, error, last_line_bytes
      attr_reader :path, :error, :last_line_bytes

      def initialize(dir:, prefix:, mask: KeyMask::SHARED, threshold: nil)
        @threshold = threshold
        @head = "".b if threshold
        @dir = dir
        @prefix = prefix
        @mask = mask.stream
        @pending = "".b
        # The end of the text, in two halves that take turns being filled.
        @older = +""
        @recent = +""
        @older_starts_a_line = true
        @raw_bytes = @bytes = @newlines = @last_line_bytes = 0
        # The bytes read so far, until it is known whether they need a file.
        @held = [] #: Array[String]
      end

      # +bytes+ may be a buffer the caller reads into again, so what is kept is
      # copied. Nothing is allocated for a whole, valid read once the output is
      # in its file: left to the garbage collector, 100MB piles up to as much.
      # The values of known keys are taken out before anything is kept.
      def append(bytes) = take(@mask.push(bytes))

      def finish
        take(@mask.finish)
        decode(@pending)
        @pending = "".b
        open_file if long? && !@path && !@error
        close
      end

      def inline(limit)
        retained if @raw_bytes <= limit && @bytes <= limit && limit <= ROLLING_BYTES
      end

      # A model result has a smaller budget than the interactive shell.
      def spill(threshold)
        return if @path || @error || (@raw_bytes <= threshold && @bytes <= threshold)

        open_file
        close
      end

      # A late child instruction can share the capture already journaled for
      # this call. Recheck the opened file, not merely the name in metadata.
      def append_notes(text)
        path = @path
        return unless path && available?

        File.open(path, File::WRONLY | File::APPEND | File::NOFOLLOW | File::NONBLOCK) do |file|
          stat = file.stat
          return unless [stat.dev, stat.ino] == @identity && available?

          @file = file
          append(text.b)
          finish
        end
      rescue SystemCallError => error
        give_up(error, "append")
      ensure
        @file = nil
      end

      def available?
        stat = owned
        !!(stat && stat.size == @raw_bytes && (stat.mode & 0o777) == 0o600)
      end

      # Only the command reader calls this, between chunks. Hand over the
      # mask too: a key may have started in the last foreground read.
      def release_spool
        open_file unless @path || @error
        file = @file
        path = @path
        unless file && path && available? && file.stat.nlink == 1 &&
               file.flock(File::LOCK_SH | File::LOCK_NB)
          raise IOError, @error || "Cannot transfer a private command log"
        end

        @file = @path = nil
        [file, path, @mask]
      end

      def discard
        close
        File.unlink(@path.to_s) if owned
      rescue SystemCallError => error
        @error = Files.failure(error, "unlink", @path.to_s)
      ensure
        @path = nil
      end

      def total_lines = @newlines + (@last_line_bytes.positive? ? 1 : 0)

      # The end of the output within the limits, described as part of the whole.
      def snapshot
        cut = Truncate.tail(retained)
        over = total_lines > Truncate::MAX_LINES || @bytes > Truncate::MAX_BYTES
        truncated_by = over ? cut.truncated_by || (@bytes > Truncate::MAX_BYTES ? "bytes" : "lines") : nil
        open_file if over && !@path && !@error
        cut.of(truncated_by: truncated_by, total_lines: total_lines, total_bytes: @bytes)
      end

      private

      def owned
        path = @path
        return unless path

        stat = File.lstat(path)
        stat if stat.file? && stat.uid == Process.euid && [stat.dev, stat.ino] == @identity
      rescue SystemCallError
        nil
      end

      def take(bytes)
        head = @head
        if head && head.bytesize < @threshold.to_i
          head << bytes.byteslice(0, @threshold.to_i - head.bytesize).to_s
        end
        @raw_bytes += bytes.bytesize
        read = @pending.empty? ? bytes : @pending + bytes
        cut = whole_length(read)
        if cut < read.bytesize
          # A character split between two reads waits for its rest.
          @pending = read.byteslice(cut, read.bytesize - cut).to_s
          decode(read.byteslice(0, cut).to_s)
        else
          @pending = "".b
          decode(read)
        end
        save(bytes)
      end

      def long?
        limit = @threshold
        return @raw_bytes > limit || @bytes > limit if limit

        @raw_bytes > Truncate::MAX_BYTES || @bytes > Truncate::MAX_BYTES || total_lines > Truncate::MAX_LINES
      end

      # Adds +bytes+ as UTF-8 text, with U+FFFD for what is not.
      def decode(bytes)
        bytes.force_encoding(Encoding::UTF_8)
        add(bytes.valid_encoding? ? bytes : bytes.scrub("\uFFFD"))
        bytes.force_encoding(Encoding::BINARY)
      end

      # The length of +bytes+ without a character cut off at the end.
      def whole_length(bytes)
        (1..[3, bytes.bytesize].min.to_i).each do |back|
          byte = bytes.getbyte(-back).to_i
          next if byte & 0xC0 == 0x80

          length = if byte >= 0xF0 then 4
                   elsif byte >= 0xE0 then 3
                   elsif byte >= 0xC0 then 2
                   else 1
                   end
          return length > back ? bytes.bytesize - back : bytes.bytesize
        end
        bytes.bytesize
      end

      def add(text)
        text = text.delete_prefix("\uFEFF") if @bytes.zero?
        return if text.empty?

        @bytes += text.bytesize
        newline = text.byterindex("\n")
        if newline
          @newlines += text.count("\n")
          @last_line_bytes = text.bytesize - newline - 1
        else
          @last_line_bytes += text.bytesize
        end
        @recent << text
        turn_over if @recent.bytesize >= ROLLING_BYTES
      end

      # The full half becomes the older one, and what was older is given up.
      # Emptying a string and filling it again allocates less than cutting the
      # front off one.
      def turn_over
        @older_starts_a_line = @older.end_with?("\n") unless @older.empty?
        @older, @recent = @recent, @older
        @recent.clear
      end

      # The last ROLLING_BYTES without the first, partial line, unless nothing
      # would be left.
      def retained
        tail = @older + @recent
        starts_a_line = @older_starts_a_line
        start = tail.bytesize - ROLLING_BYTES
        if start.positive?
          start += 1 while tail.getbyte(start).to_i & 0xC0 == 0x80
          starts_a_line = tail.getbyte(start - 1) == 10
          tail = tail.byteslice(start, tail.bytesize - start).to_s
        end
        return tail if starts_a_line

        newline = tail.index("\n")
        rest = newline ? tail[(newline + 1)..].to_s : ""
        rest.strip.empty? ? tail : rest
      end

      def save(bytes)
        if @file
          write(bytes)
        elsif !@path && !@error
          @held << bytes.dup
          open_file if long?
        end
      end

      def open_file
        path = File.join(@dir, "#{@prefix}-#{SecureRandom.hex(8)}.log")
        begin
          file = File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600)
        rescue SystemCallError => error
          @error = Files.failure(error, "open", path)
          @held.clear
          return
        end
        file.binmode
        @file = file
        @path = path
        stat = file.stat
        @identity = [stat.dev, stat.ino]
        held = @held
        @held = []
        held.each { |bytes| write(bytes) }
      end

      # syswrite, which unlike write leaves the caller's buffer its own, so the
      # next read into it allocates nothing.
      def write(bytes)
        file = @file
        return unless file

        written = file.syswrite(bytes)
        written += file.syswrite(bytes.byteslice(written, bytes.bytesize - written)) while written < bytes.bytesize
      rescue SystemCallError => error
        give_up(error, "write")
      end

      def close
        @file&.close
        @file = nil
      rescue SystemCallError => error
        give_up(error, "close")
      end

      # Part of the output would pass for all of it, so none of it is left.
      def give_up(error, operation)
        path = @path.to_s
        @error = Files.failure(error, operation, path)
        file = @file
        @file = nil
        begin
          file&.close unless file&.closed?
        rescue SystemCallError => problem
          @error = Files.failure(problem, "close", path)
        ensure
          discard
        end
      end
    end
  end
end
