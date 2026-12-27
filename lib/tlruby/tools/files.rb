# frozen_string_literal: true

require "securerandom"

module TLRuby
  module Tools
    # File work the built-in tools share.
    module Files
      Publication = Data.define(:path, :stat)

      # Ruby gives a thread that computes 100 ms before the others have a turn,
      # and the screen would stand that long again and again while a large diff
      # is made. Lowered by this a thread is left 12 ms at a time.
      YIELDING = -3

      # Runs the block in its own thread, so a large or slow file does not hold
      # the event loop. Reading in the reactor's thread would also make Ruby
      # warn about IO::Buffer on stderr. A caller that is stopped ends the
      # thread and waits for it, so nothing is still being changed when the next
      # call starts.
      def self.apart
        worker = Thread.new do
          Thread.current.report_on_exception = false
          Thread.current.priority = YIELDING
          yield
        end
        begin
          worker.value
        ensure
          worker.kill.join if worker.alive?
        end
      end

      # How long a wait for droppable work lasts before a cancel is looked for.
      DROP_POLL_SECONDS = 0.01

      # Like +apart+, for work that changes nothing: once +signal+ is aborted
      # the caller goes on, and what the thread still finds is dropped. A step
      # of native code that cannot be interrupted, such as resizing an image,
      # runs on to its end and the thread ends there.
      def self.droppable(signal)
        worker = Thread.new do
          Thread.current.report_on_exception = false
          Thread.current.priority = YIELDING
          yield
        end
        begin
          until worker.join(DROP_POLL_SECONDS)
            raise "Operation aborted" if signal&.aborted?
          end
          worker.value
        ensure
          worker.kill
        end
      end

      # Where the descriptor points, not where a link might point later.
      def self.location(file, path, listing = "/proc/self/fd")
        File.readlink(File.join(listing, file.fileno.to_s))
      rescue SystemCallError
        # There is no such list (macOS): the resolved path counts only while it
        # names the very file that is open.
        target = File.realpath(path)
        named = File.stat(target)
        held = file.stat
        raise Errno::ESTALE, path unless named.dev == held.dev && named.ino == held.ino

        target
      end

      # The name of a failed system call, like "ENOENT".
      def self.code(error) = error.class.name.to_s.split("::").last.to_s

      # Node's wording for a failed file operation, which Pi shows as it is.
      def self.failure(error, operation, path)
        "#{code(error)}: #{SystemCallError.new(nil, error.errno).message}, #{operation} '#{path}'"
      end

      # Puts +content+ into the file +path+ names, following links, and keeps the
      # file what it was to others. A finished copy is renamed over it, so it
      # holds either the old content or the new one, never a part of either.
      # Where a rename would not leave the same file behind, it is written over
      # in place as Pi does; see +overwrite+. A pipe or a device is written to
      # as it is: replacing it would end it. Raises RuntimeError with the
      # failure in words.
      #
      # Not kept by a rename: extended attributes and access control lists.
      # Ruby's standard library cannot tell whether a file has any.
      def self.write(path, content, guard = nil, recheck: nil, signal: nil)
        operation = "open"
        begin
          target = File.realdirpath(path)
          guard = checked(path, target, guard, recheck, signal) if guard || recheck
          stat = File.exist?(target) ? File.stat(target) : nil
          raise Errno::EISDIR if stat&.directory?
          # Renaming would get past a file that was made read-only.
          raise Errno::EACCES if stat && !File.writable?(target)

          if stat && !stat.file?
            operation = "write"
            guard&.call(nil)
            File.binwrite(target, content)
            nil
          else
            made = replace(target, content, stat, guard) { operation = "write" }
            made ||= overwrite(target, content, guard) { operation = "write" }
            Publication.new(target, made)
          end
        rescue SystemCallError => error
          raise failure(error, operation, path)
        end
      end

      def self.checked(path, target, guard, recheck, signal)
        lambda do |held|
          guard&.call(held)
          raise FileHistory::REFUSED unless File.realdirpath(path) == target

          recheck&.call(path)
          raise "Operation aborted" if signal&.aborted?
        end
      end

      # Renames a finished copy over +target+, or returns nil and changes
      # nothing when that would not do: the file has other names, a new file
      # would have another owner or group, or its folder takes no new file.
      # +stat+ is nil for a file that is not there. Yields before writing.
      def self.replace(target, content, stat, guard)
        return if stat && stat.nlink > 1

        mode = stat && (stat.mode & 0o7777)
        copy = File.join(File.dirname(target), ".tlruby-#{SecureRandom.hex(8)}.tmp")
        begin
          file = File.open(copy, File::WRONLY | File::CREAT | File::EXCL, mode || 0o666)
        rescue Errno::EACCES, Errno::EPERM, Errno::EROFS
          return if stat

          raise
        end
        begin
          made = file.stat
          return if stat && (made.uid != stat.uid || made.gid != stat.gid)

          yield
          file.binmode
          file.write(content)
          file.chmod(mode) if mode
          file.close
          guard&.call(nil)
          # An alias added while staging now needs an in-place write.
          raise FileHistory::REFUSED if guard && stat && File.stat(target).nlink > 1

          if guard && !stat
            File.link(copy, target)
          else
            File.rename(copy, target)
          end
          made
        rescue Errno::EEXIST
          raise FileHistory::REFUSED if guard && !stat

          raise
        ensure
          file.close
          # Still there unless the rename happened.
          File.unlink(copy) if File.exist?(copy)
        end
      end

      # Writes over the file itself. It is never emptied first: what reaches
      # past the old end is written before anything old is touched, so a full
      # disk is met while the file can still be put back, and a shorter content
      # is cut to length only once it is written. Stopping the thread waits for
      # the write to finish.
      #
      # Not guaranteed, unlike with a rename: a killed process, a power loss or
      # an I/O error can leave old and new content mixed, and a copy-on-write
      # file system can run out of space while old content is written over.
      def self.overwrite(target, content, guard)
        File.open(target, File::WRONLY) do |file|
          file.binmode
          file.sync = true
          yield
          guard&.call(file)
          Thread.handle_interrupt(Object => :never) { fill(file, content, file.size) }
          file.stat
        end
      end

      def self.fill(file, content, size)
        if content.bytesize <= size
          file.write(content)
          file.truncate(content.bytesize)
          return
        end

        file.seek(size)
        begin
          file.write(content.byteslice(size, content.bytesize - size))
        rescue SystemCallError
          file.truncate(size)
          raise
        end
        file.rewind
        file.write(content.byteslice(0, size))
      end

      private_class_method :checked, :replace, :overwrite, :fill
    end
  end
end
