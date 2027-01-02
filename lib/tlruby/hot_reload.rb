# frozen_string_literal: true

require "digest"

module TLRuby
  # Safe, bounded hot-reloader for plugins and Ruby module files.
  # Guards against infinite reload loops via:
  # - re-entrancy lock
  # - minimum check interval debounce
  # - SHA256 digest deduplication
  # - syntax-check gate before reloading
  # - per-file failure quarantine (until content changes)
  # - per-file sliding-window circuit breaker
  # - global reload-storm cooldown breaker
  class HotReload
    MIN_CHECK_INTERVAL = 1.0
    WINDOW_SECONDS = 10.0
    MAX_RELOADS_PER_WINDOW = 5
    MAX_TOTAL_RELOADS_PER_WINDOW = 12
    COOLDOWN_SECONDS = 30.0

    Result = Data.define(:reloaded, :failed, :quarantined, :paused, :skipped)

    # @dynamic quarantined_files
    attr_reader :quarantined_files

    def initialize(roots: [], on_notify: nil, min_interval: MIN_CHECK_INTERVAL,
                   window_seconds: WINDOW_SECONDS, max_reloads: MAX_RELOADS_PER_WINDOW,
                   max_total_reloads: MAX_TOTAL_RELOADS_PER_WINDOW, cooldown_seconds: COOLDOWN_SECONDS,
                   loader: nil)
      @roots = roots.map { |r| File.expand_path(r) }
      @on_notify = on_notify
      @min_interval = min_interval
      @window_seconds = window_seconds
      @max_reloads = max_reloads
      @max_total_reloads = max_total_reloads
      @cooldown_seconds = cooldown_seconds
      @loader = loader
      @digests = {} #: Hash[String, String]
      @failed_digests = {} #: Hash[String, String]
      @reload_history = Hash.new { |h, k| h[k] = [] } #: Hash[String, Array[Float]]
      @total_history = [] #: Array[Float]
      @quarantined_files = {} #: Hash[String, String]
      @paused_until = nil #: Float?
      @last_check_at = nil #: Float?
      @reloading = false
      @lock = Mutex.new
    end

    def paused?(now: monotonic_now)
      until_at = @paused_until
      !until_at.nil? && now < until_at
    end

    def quarantined?(path)
      @quarantined_files.key?(File.expand_path(path))
    end

    def reset!
      @lock.synchronize do
        @failed_digests.clear
        @reload_history.clear
        @total_history.clear
        @quarantined_files.clear
        @paused_until = nil
        @last_check_at = nil
      end
    end

    # Guards an arbitrary refresh block (such as FilePlugins#refresh) against
    # re-entrancy and reload storms.
    def guard(key, now: monotonic_now)
      return false if @reloading
      return false if paused?(now: now)
      return false if @quarantined_files.key?(key)

      @reloading = true
      changed = yield
      if changed
        record_reload(key, now)
        if tripped_global?(now)
          @paused_until = now + @cooldown_seconds
          notify("Hot reload paused for #{@cooldown_seconds.to_i}s (too many reloads in #{@window_seconds.to_i}s)")
        end
      end
      changed
    ensure
      @reloading = false
    end

    # Scans watched +roots+ for changed .rb files and reloads them safely.
    def check!(now: monotonic_now, force: false)
      return empty_result(skipped: true) if @reloading
      return empty_result(paused: true) if paused?(now: now)
      last = @last_check_at
      return empty_result(skipped: true) if !force && last && (now - last) < @min_interval

      reloaded = [] #: Array[String]
      failed = [] #: Array[String]
      quarantined = [] #: Array[String]
      paused = false

      @lock.synchronize do
        @last_check_at = now
        @reloading = true
        begin
          discover_files.each do |path|
            next if @quarantined_files.key?(path)

            outcome = reload_one(path, now)
            case outcome
            when :reloaded
              reloaded << path
              if tripped_global?(now)
                @paused_until = now + @cooldown_seconds
                paused = true
                notify("Hot reload paused for #{@cooldown_seconds.to_i}s (reload storm detected)")
                break
              end
            when :failed then failed << path
            when :quarantined then quarantined << path
            end
          end
        ensure
          @reloading = false
        end
      end

      Result.new(reloaded: reloaded, failed: failed, quarantined: quarantined, paused: paused, skipped: false)
    end

    private

    def discover_files
      @roots.flat_map do |root|
        next [root] if File.file?(root) && root.end_with?(".rb")
        next [] unless File.directory?(root)

        Dir.glob(File.join(root, "**", "*.rb")).sort
      end.uniq
    end

    def reload_one(path, now)
      return :unchanged unless File.file?(path)

      source = File.read(path)
      digest = Digest::SHA256.hexdigest(source)
      previous = @digests[path]
      if previous.nil?
        @digests[path] = digest
        return :baseline
      end
      return :unchanged if previous == digest
      return :skipped if @failed_digests[path] == digest

      # Syntax-check before loading so a half-written file never crashes the runtime.
      # steep:ignore:start
      RubyVM::InstructionSequence.compile(source, path)
      # steep:ignore:end

      if tripped_file?(path, now)
        @quarantined_files[path] = "exceeded #{@max_reloads} reloads in #{@window_seconds.to_i}s"
        notify("Hot reload quarantined #{File.basename(path)} (possible infinite loop)")
        return :quarantined
      end

      if (loader = @loader)
        loader.call(path, source)
      else
        ::Kernel.load(path)
      end

      @digests[path] = digest
      @failed_digests.delete(path)
      record_reload(path, now)
      notify("Hot reloaded #{File.basename(path)}")
      :reloaded
    rescue SyntaxError, StandardError, ScriptError => error
      @failed_digests[path] = digest if digest
      notify("Hot reload skipped #{File.basename(path)}: #{error.message}")
      :failed
    end

    def record_reload(key, now)
      cutoff = now - @window_seconds
      bucket = @reload_history[key] ||= [] #: Array[Float]
      bucket.reject! { |t| t < cutoff }
      bucket << now
      @total_history.reject! { |t| t < cutoff }
      @total_history << now
    end

    def tripped_file?(key, now)
      cutoff = now - @window_seconds
      bucket = @reload_history[key] ||= [] #: Array[Float]
      bucket.reject! { |t| t < cutoff }
      bucket.size >= @max_reloads
    end

    def tripped_global?(now)
      cutoff = now - @window_seconds
      @total_history.reject! { |t| t < cutoff }
      @total_history.size >= @max_total_reloads
    end

    def empty_result(paused: false, skipped: false)
      Result.new(reloaded: [], failed: [], quarantined: [], paused: paused, skipped: skipped)
    end

    def notify(message)
      @on_notify&.call(message)
    end

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
