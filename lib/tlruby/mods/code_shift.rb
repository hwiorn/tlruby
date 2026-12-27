# frozen_string_literal: true

require "digest"
require "pathname"

module TLRuby
  module Mods
    # Tracks files read in the current session and notifies when an external
    # process or sibling subagent modifies or deletes a tracked file.
    class CodeShift
      NAME = "code-shift"
      MAX_TRACKED = 256

      class Entry
        # @dynamic mtime, size, digest
        attr_reader :mtime, :size, :digest

        def initialize(mtime, size, digest)
          @mtime = mtime
          @size = size
          @digest = digest
        end
      end

      # @dynamic cwd
      attr_reader :cwd

      def initialize(cwd: Dir.pwd, enabled: true, max_tracked: MAX_TRACKED)
        @cwd = File.expand_path(cwd)
        @enabled = enabled
        @max_tracked = max_tracked
        @tracked = {} #: Hash[String, Entry]
      end

      def name = NAME

      def enabled? = @enabled

      def tracked_count = @tracked.size

      def clear!
        @tracked.clear
      end

      def apply(context)
        return unless @enabled

        context.service("code_shift", self)
        context.hook("tool_result") { |payload| observe_tool_result(payload) }
        context.on_dispose { clear! }
      end

      def observe_tool_result(payload)
        return unless payload.is_a?(Hash)
        return if payload[:is_error] || payload["is_error"]

        tool = (payload[:tool_name] || payload["tool_name"] || payload[:name] || payload["name"]).to_s
        path = payload[:path] || payload["path"] || payload[:touched] || payload["touched"]
        return if path.nil? || path.to_s.empty?

        case tool
        when "read"
          record(path.to_s)
        when "edit", "write"
          refresh(path.to_s)
        end
      end

      def record(path)
        full = resolve_in_workspace(path)
        return false unless full

        entry = fingerprint(full)
        return false unless entry

        @tracked.delete(full)
        @tracked[full] = entry
        @tracked.shift while @tracked.size > @max_tracked
        true
      end

      def refresh(path)
        full = resolve_in_workspace(path)
        return false unless full && @tracked.key?(full)

        entry = fingerprint(full)
        if entry
          @tracked[full] = entry
          true
        else
          @tracked.delete(full)
          false
        end
      end

      # Returns an Array of [relative_path, :modified | :deleted] for files
      # that changed since they were last read or written by this agent.
      # Each shift is reported once until the file changes again.
      def drain_shifts
        shifts = [] #: Array[[String, Symbol]]
        @tracked.keys.each do |full|
          prev = @tracked[full]
          next unless prev

          rel = relative_path(full)
          unless File.file?(full)
            @tracked.delete(full)
            shifts << [rel, :deleted]
            next
          end

          stat = safe_stat(full)
          next unless stat
          next if stat.mtime == prev.mtime && stat.size == prev.size

          digest = safe_digest(full)
          next unless digest

          if digest != prev.digest
            @tracked[full] = Entry.new(stat.mtime, stat.size, digest)
            shifts << [rel, :modified]
          else
            @tracked[full] = Entry.new(stat.mtime, stat.size, prev.digest)
          end
        end
        shifts
      end

      def pending_notice
        shifts = drain_shifts
        return nil if shifts.empty?

        summary = shifts.map { |rel, kind| "#{rel} (#{kind})" }.join(", ")
        "Code shift detected — previously read files changed externally: #{summary}. Re-read before editing."
      end

      private

      def resolve_in_workspace(path)
        full = File.expand_path(path, @cwd)
        return nil unless full == @cwd || full.start_with?("#{@cwd}/")

        full
      end

      def relative_path(full)
        Pathname.new(full).relative_path_from(Pathname.new(@cwd)).to_s
      rescue ArgumentError
        full
      end

      def fingerprint(full)
        stat = safe_stat(full)
        return nil unless stat

        digest = safe_digest(full)
        return nil unless digest

        Entry.new(stat.mtime, stat.size, digest)
      end

      def safe_stat(full)
        File.stat(full)
      rescue SystemCallError
        nil
      end

      def safe_digest(full)
        Digest::SHA256.file(full).hexdigest
      rescue SystemCallError
        nil
      end
    end
  end
end
