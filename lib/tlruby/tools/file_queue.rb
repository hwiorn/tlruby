# frozen_string_literal: true

# Adapted from Pi's file mutation queue
# (packages/coding-agent/src/core/tools/file-mutation-queue.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async/semaphore"

module TLRuby
  module Tools
    # Lets calls that change one file run one after another, in the order they
    # asked, while calls on other files run beside them.
    class FileQueue
      class Entry
        # @dynamic turn, callers, callers=
        attr_reader :turn
        attr_accessor :callers

        def initialize
          @turn = Async::Semaphore.new(1)
          @callers = 0
        end
      end

      # One name for the file +path+ names, however it is spelled: links are
      # followed, and for a file that is not there yet, those of the nearest
      # folder that is.
      def self.key(path)
        absolute = File.absolute_path(path)
        begin
          File.realdirpath(absolute)
        rescue Errno::ENOENT, Errno::ENOTDIR
          parent = File.dirname(absolute)
          parent == absolute ? absolute : File.join(key(parent), File.basename(absolute))
        rescue SystemCallError
          # A loop of links or a closed folder: the tool meets it and says so.
          absolute
        end
      end

      def initialize
        @entries = {}
      end

      # No call is holding or waiting for any file.
      def empty? = @entries.empty?

      def hold(path)
        key = turn_key(path)
        entry = (@entries[key] ||= Entry.new)
        entry.callers += 1
        begin
          entry.turn.acquire { yield }
        ensure
          entry.callers -= 1
          @entries.delete(key) if entry.callers.zero?
        end
      end

      private

      # A finished copy changes inode on each rename, so a file with one
      # name keeps the name as its key. Hard links are written in place.
      def turn_key(path)
        stat = File.stat(path)
        stat.file? && stat.nlink > 1 ? [stat.dev, stat.ino] : path
      rescue SystemCallError
        # A missing file and a path whose lookup will fail use their name.
        path
      end
    end
  end
end
