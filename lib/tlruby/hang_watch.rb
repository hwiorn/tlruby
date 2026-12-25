# frozen_string_literal: true

require_relative "error_log"

module TLRuby
  # A thread that notices when the event loop stops running and writes down what
  # the watched thread was doing then.
  #
  # The event loop calls #beat from a task of its own, every BEAT_SECONDS. Waits
  # that let other tasks run (a tool's process, the model's answer) keep the
  # beats coming and are no hang. Work that holds the thread on purpose (an
  # external editor, Ctrl+Z) is wrapped in #pause.
  #
  # What cannot be seen: a native call that keeps the interpreter lock stops the
  # watching thread too. When it returns, the watch or #beat finds the gap, and
  # if the process was busy meanwhile it is written, then without the call path
  # if #beat came first. A call that keeps the lock and uses no processor time
  # looks like a stopped process and is left out; one that never returns is only
  # known to the next start, as a run that ended without closing.
  class HangWatch
    LIMIT_SECONDS = 5.0
    BEAT_SECONDS = 0.5
    TICK_SECONDS = 1.0
    # A look of the watch later than this is not the watched thread's doing.
    LATE_SECONDS = 1.0
    SOONEST_SECONDS = 0.02

    class Hang < StandardError
    end

    # The clocks of the system, each in seconds.
    class Clocks
      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      def cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)

      # Goes on while the computer sleeps, which Linux's monotonic clock does not.
      def boottime
        Process.clock_gettime(defined?(Process::CLOCK_BOOTTIME) ? Process::CLOCK_BOOTTIME : Process::CLOCK_MONOTONIC)
      end
    end

    def initialize(log, thread: Thread.main, limit: LIMIT_SECONDS, beat: BEAT_SECONDS, tick: TICK_SECONDS,
                   clocks: Clocks.new)
      @log = log
      @watched = thread
      @limit = limit
      @every = beat
      @tick = tick
      @wait = tick
      @clocks = clocks
      @lock = Thread::Mutex.new
      @stop = Thread::Queue.new
      @thread = nil
      @beaten = nil
      @beaten_cpu = 0.0
      @paused = 0
      @reported = false
      looked
    end

    def start
      @lock.synchronize { looked }
      thread = Thread.new { run }
      thread.name = "tlruby-hang-watch"
      @thread = thread
      self
    end

    def stop
      thread = @thread
      return unless thread

      @thread = nil
      @stop << true
      thread.join
    end

    # Called by the event loop. The length in seconds when it has just answered
    # after a hang, else nil. The watching starts with the first call.
    def beat
      now = @clocks.monotonic
      cpu = @clocks.cpu
      seconds, seen = @lock.synchronize do
        before = @beaten
        busy = cpu - @beaten_cpu
        @beaten = now
        @beaten_cpu = cpu
        next unless before

        gap = now - before
        if @reported
          @reported = false
          next [gap, true]
        end
        # Over the limit and not yet reported: the watch had no turn, or not yet.
        # After a stop it has had none either, but then nothing was busy.
        next unless @paused.zero? && gap >= @limit + @every
        next unless now - @ticked < 2 * @tick || busy >= gap * 0.5

        [gap, false]
      end
      ended(seconds, seen == true) if seconds
    end

    def pause
      @lock.synchronize { @paused += 1 }
      begin
        yield
      ensure
        @lock.synchronize do
          @paused -= 1
          restart(@clocks.monotonic, @clocks.cpu) if @paused.zero? && !@reported
        end
      end
    end

    # One look of the watching thread.
    def check
      seconds = @lock.synchronize { stuck }
      report(seconds) if seconds
      @log.flush(older_than: ErrorLog::REPEAT_SECONDS)
    end

    private

    def run
      check while @stop.pop(timeout: rest).nil?
    rescue StandardError => error
      # A thread that dies would print over the screen.
      @log.record("hang_watch", error, handled: "stopped watching for hangs")
    end

    # Until the next look: the moment a hang would begin, a tick at the most.
    def rest
      @lock.synchronize do
        beaten = @beaten
        due = beaten && !@reported && @paused.zero? ? beaten + @limit + @every - @clocks.monotonic : @tick
        @wait = due.clamp(SOONEST_SECONDS, @tick)
      end
    end

    def looked
      @ticked = @clocks.monotonic
      @ticked_cpu = @clocks.cpu
      @asleep = @clocks.boottime - @ticked
    end

    def restart(now, cpu)
      return unless @beaten

      @beaten = now
      @beaten_cpu = cpu
    end

    # The seconds of a hang that has just begun, else nil.
    def stuck
      ticked = @ticked
      ticked_cpu = @ticked_cpu
      asleep = @asleep
      looked
      late = @ticked - ticked - @wait
      stopped = late > LATE_SECONDS && @ticked_cpu - ticked_cpu < late * 0.5
      if stopped || @asleep - asleep > LATE_SECONDS
        # Time the process did not have is no time the loop was stuck.
        if !@reported
          restart(@ticked, @ticked_cpu)
        elsif stopped && (beaten = @beaten)
          @beaten = beaten + late
        end
      end
      beaten = @beaten
      return unless beaten && @paused.zero? && !@reported && @ticked - beaten >= @limit + @every

      @reported = true
      @ticked - beaten
    end

    def report(seconds)
      error = Hang.new("the event loop has not run for #{format("%.1f", seconds)} s")
      error.set_backtrace(@watched.backtrace || [])
      @log.record("hang", error, handled: "kept waiting and wrote down what was running", grouped: false)
    end

    def ended(seconds, seen)
      length = format("%.1f", seconds)
      @log.note("hang", seen ? "the event loop answered again after #{length} s" :
                        "the event loop did not run for #{length} s; no call path, the watch did not see it")
      seconds
    end
  end
end
