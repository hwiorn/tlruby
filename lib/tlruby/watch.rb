# frozen_string_literal: true

module TLRuby
  # What keeps one plugin's mistake its own: it notes what a plugin's code
  # raised, how long it took and what it answered wrongly, switches it off where
  # it was, and says each thing once.
  class Watch
    # A plugin's code that runs over its time this often in a row is skipped.
    STRIKES = 3
    MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    # What the thread itself used: time it waited for a busy machine is not in it.
    PROCESSOR = -> { Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) }
    # A drawing that waits this long hangs, whatever processor time it took.
    HANG = 0.1

    # What a plugin did wrong, as the error log keeps it.
    class Problem < StandardError; end

    # +report+ is given the plugin, what it did, what it raised or nil and what
    # it was given or nil, each once. With +waited+ the watch is of drawings:
    # +clock+ tells the processor time one took, +waited+ the time that passed,
    # which counts only past HANG, and a single late one is not told. A plugin
    # in +spared+ is not timed.
    def initialize(report, clock: MONOTONIC, waited: nil, spared: {})
      @report = report
      @clock = clock
      @waited = waited
      @spared = spared
      @strikes = {} #: Hash[[String, String], Integer]
      @off = {} #: Hash[[String, String], bool]
      @said = {} #: Hash[[String, String, String], bool]
    end

    def now = @clock.call

    # Whether +owner+ is skipped at +point+.
    def off?(owner, point) = @off.key?([owner, point.to_s])

    # Counts one run of +seconds+ against +limit+, nil for no limit. A run
    # within the limit clears the count: a pause now and then, as of the
    # garbage collector, is not a slow plugin.
    def took(owner, point, seconds, limit)
      return if !limit || @spared[owner]

      key = [owner, point.to_s] #: [String, String]
      unless seconds > limit
        @strikes.delete(key)
        return
      end

      late(owner, point, seconds, limit) unless @waited
      count = @strikes[key] = @strikes.fetch(key, 0) + 1
      return if count < STRIKES

      @off[key] = true
      say(owner, point, "off", "#{point} was slow #{STRIKES} times in a row and is skipped")
    end

    # Says once that +owner+ ran over its time at +point+, and returns that.
    def late(owner, point, seconds, limit)
      said = "#{point} took #{(seconds * 1000).round} ms, over #{(limit * 1000).round} ms"
      say(owner, point, "slow", said)
      said
    end

    # Says what went wrong; with +off+ the plugin is skipped at +point+ from
    # now on. +error+ is what was raised and +data+ what the plugin was given,
    # whose text the error log takes out of what it writes.
    def failed(owner, point, problem, off: false, error: nil, data: nil)
      @off[[owner, point.to_s]] = true if off
      say(owner, point, problem, "#{point}: #{problem}", error: error, data: data)
    end

    # Runs the block for +owner+ and returns [true, what it gave], or [false,
    # nil] once it raised, which skips it from then on.
    def run(owner, point, limit, hang: HANG)
      waited = @waited
      from = waited&.call
      began = now
      answer = yield
      spent = now - began
      passed = waited.call - from if waited && from
      took(owner, point, passed && passed > hang ? passed : spent, limit)
      [true, answer]
    rescue StandardError, ScriptError, SystemStackError => error
      failed(owner, point, "#{error.message} (#{error.class})", off: true, error: error)
      [false, nil]
    end

    # A plugin loaded again starts with a clean record.
    def forget(owner)
      [@strikes, @off, @said].each { |record| record.delete_if { |key, _| key.first == owner } }
    end

    private

    def say(owner, point, kind, text, error: nil, data: nil)
      key = [owner, point.to_s, kind] #: [String, String, String]
      return if @said.key?(key)

      @said[key] = true
      @report.call(one_line(owner), one_line(text), error, data)
    end

    def one_line(text) = text.gsub(/[\x00-\x1f\x7f]+/, " ")
  end
end
