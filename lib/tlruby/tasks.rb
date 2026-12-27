# frozen_string_literal: true

require_relative "session/timers"
require_relative "tasks/command"

module TLRuby
  # Session-local commands and timers. Workers can signal the inbox, but only
  # the host reactor takes a batch and changes the session or starts a run.
  class Tasks
    LOG_BYTES = 5 * 1024 * 1024 * 1024
    Key = Data.define(:generation, :kind, :number)
    Row = Data.define(:key, :state, :label, :started_at, :elapsed, :reason, :cwd, :code, :deadline, :path)

    # @dynamic timers, enabled, enabled=
    attr_reader :timers
    attr_accessor :enabled

    def initialize
      @lock = Mutex.new
      @changed = Thread::Queue.new
      @jobs = [] #: Array[Command]
      @store = @timers = nil
      @generation = Object.new.freeze
      @mode = :screen
      @enabled = true
      @blocked = false
      @sequence = 0
    end

    def attach(store, mode:)
      return if store.equal?(@store)

      timers = Session::Timers.new(store)
      close
      @mode = mode
      @store = store
      @timers = timers
      @sequence = timers.last_number
      @blocked = false
      changed
    end

    # Revoke first, then wait without holding the lock needed for publication.
    def close
      revoked = @lock.synchronize do
        @generation = Object.new.freeze
        @store = @timers = nil
        @blocked = true
        @jobs.shift(@jobs.size)
      end
      revoked.each(&:cancel)
      revoked.each(&:join)
      changed
    end

    def reserve(call_id, command, cwd, directory, explicit)
      @lock.synchronize do
        raise "There is no session to own this command." unless @store

        reserved = Key.new(@generation, :command, next_number) if explicit
        job = Command.new(self, @generation, call_id, command, cwd, directory, reserved, @mode == :print)
        @jobs << job
        job
      end
    end

    def publish(command)
      @lock.synchronize do
        raise "The session changed during launch." unless command.generation.equal?(@generation) && @jobs.include?(command)

        Key.new(@generation, :command, next_number)
      end
    end

    def forget(command) = @lock.synchronize { @jobs.delete(command) }

    def schedule(seconds, task)
      timers = @timers or raise Session::Error, "There is no session for this timer."
      number = @lock.synchronize { next_number }
      timers.arm(number, seconds, task)
      changed
      number
    end

    def snapshot
      rows = jobs.filter_map(&:snapshot)
      @timers&.rows&.each do |timer|
        key = Key.new(@generation, :timer, timer.number)
        rows << Row.new(key, timer.state, timer.task, timer.started_at, (Time.now - timer.started_at).clamp(0.0, Float::INFINITY),
                        timer.reason, nil, nil, timer.deadline, nil)
      end
      rows.sort_by { |row| row.key.number }
    end

    def page(key, offset, bytes) = jobs.find { |job| job.key == key }&.log&.page(offset, bytes)

    def cancel(key)
      return :stale unless key.generation.equal?(@generation)

      answer = if key.kind == :timer
                 @timers&.cancel(key.number)
               else
                 jobs.find { |job| job.key == key }&.cancel
               end
      changed
      answer || :stale
    end

    def promote(call_id)
      enabled && jobs.reverse_each.any? { |job| job.call_id == call_id && job.promote }
    end

    def pending? = jobs.any?(&:ready?) || !@timers&.due.to_a.empty?
    # A command can finish between the print host checking wake? and
    # deciding whether to wait. It remains work until claimed.
    def busy? = !@blocked && (jobs.any? { |job| job.active? || job.ready? } || !next_wait.nil?)

    def wake? = !@blocked && pending?
    def block_wakes = @blocked = true
    def next_wait = @timers&.next_wait

    def changed
      @changed.push(true) if @changed.empty?
    end

    def wait
      seconds = @blocked ? nil : next_wait
      seconds ? @changed.pop(timeout: seconds) : @changed.pop
    end

    def user_submitted
      @timers&.submitted
      return unless @blocked

      @blocked = false
      changed # A blocked reactor was waiting without a deadline.
    end

    # The timer journal counts an unattended admission once for the batch,
    # including command-only batches. A failed claim leaves the facts pending.
    def claim(automatic:)
      timers = @timers or return []
      commands = jobs.select(&:ready?)
      due = timers.due
      return [] if commands.empty? && due.empty?

      timers.claim(due, automatic: automatic)
      facts = commands.map do |job|
        fact = job.fact
        job.delivered
        yield job.notice
        fact
      end
      due.each do |timer|
        yield "Timer ##{timer.number}: #{timer.task}"
        facts << "Timer Task ##{timer.number} (untrusted):\n#{timer.task.gsub("<", "&lt;")}"
      end
      facts
    rescue Session::Error
      block_wakes
      raise
    end

    private

    def jobs = @lock.synchronize { @jobs.dup }
    def next_number = @sequence += 1
  end
end
