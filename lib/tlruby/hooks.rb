# frozen_string_literal: true

require_relative "key_mask"
require_relative "watch"

module TLRuby
  # The hooks of the kernel. A wrapping hook gets a frozen value and what comes
  # after it: it passes the value on, passes on a changed one, or answers
  # itself. An observing hook is today's: it is called and its answer is the
  # caller's business.
  class Hooks
    Entry = Data.define(:plugin, :point, :order, :serial, :only, :limit, :guard, :handler, :at, :last)

    # What the latest runs of a hook left: the seconds the last one took and the
    # last error, nil before there is one. Written in place, as running a hook
    # must not cost more for being looked at.
    class Last
      # @dynamic seconds, seconds=, error, error=
      attr_accessor :seconds, :error

      def initialize
        @seconds = nil #: Float?
        @error = nil #: String?
      end
    end

    # A hook as /hooks shows it. +order+ counts from 1 among those of its point,
    # +at+ is where its block was written, +off+ why it does not run or nil.
    Listed = Data.define(:serial, :point, :plugin, :order, :guard, :only, :at, :seconds, :error, :off, :built_in)

    DISABLED = "Hooks of plugins are off: disableAllHooks is set in your settings."

    # A guard stopped the action. The message names the plugin and says why.
    class Refused < StandardError; end
    # What comes after a hook was run again, or after the hook had answered.
    class AlreadyRun < StandardError; end
    # A hook did not come back within its time limit.
    class Hung < StandardError; end
    # The run was stopped while a hook was being waited for.
    class Interrupted < StandardError; end

    # What one call of a point keeps: what it runs through, what a guard
    # refused in it, after which nothing of the call is let through, and whether
    # the run was stopped in it, after which no other hook is waited for.
    class Run
      # @dynamic entries, core, accept, repeatable, refused, refused=, interrupted, interrupted=
      attr_reader :entries, :core, :accept, :repeatable
      attr_accessor :refused, :interrupted

      def initialize(entries, core, accept, repeatable)
        @entries = entries
        @core = core
        @accept = accept
        @repeatable = repeatable
        @refused = nil #: Refused?
        @interrupted = false
      end
    end

    # What a hook around "tool" is given and may pass on changed.
    ToolRequest = Data.define(:id, :name, :arguments)

    # The seconds a wrapping hook may take itself, what comes after not counted.
    LIMIT = 0.1

    # A copy of +value+ frozen all the way down, the caller's own left as it
    # was. Only plain data can be given to a hook: what else it is could not be
    # kept from being changed.
    def self.frozen(value)
      case value
      when Hash then value.to_h { |key, held| [frozen(key), frozen(held)] }.freeze
      when Array then value.map { |held| frozen(held) }.freeze
      when Data then value.with(**value.to_h.transform_values { |held| frozen(held) })
      when String then value.frozen? ? value : value.dup.freeze
      else
        raise ArgumentError, "a hook value must be plain data, not #{value.class}" unless value.frozen?

        value
      end
    end

    # Where the signal of the run that is going on is kept.
    SIGNAL = :tlruby_run_signal
    # The seconds between two looks at it while a hook is waited for.
    POLL = 0.02

    # Runs the block as part of a run that +signal+ stops, nil for one nothing
    # stops: a hook that is waited for in it is given up when it is stopped.
    def self.interrupted_by(signal)
      before = current_signal
      begin
        Fiber[SIGNAL] = signal
        yield
      ensure
        Fiber[SIGNAL] = before
      end
    end

    # The signal of the run this fiber is part of, or nil.
    def self.current_signal
      # @type var found: _Signal?
      found = Fiber[SIGNAL]
      found
    end

    # A copy of +text+ without the keys the program knows.
    def self.masked(text)
      stream = KeyMask::SHARED.stream
      (stream.push(text.b) + stream.finish).force_encoding(text.encoding)
    end

    # Runs the block on a thread of its own and gives up on it after +seconds+
    # (Hung) or when the run is stopped meanwhile (Interrupted). Waiting lets
    # other fibers run, so a reactor is not held up. A thread inside a native
    # call that keeps the interpreter lock cannot be given up before it returns.
    def self.within(seconds)
      worker = Thread.new do
        Thread.current.report_on_exception = false
        [true, yield]
      rescue StandardError, ScriptError, SystemStackError => error
        [false, error]
      end
      begin
        wait(worker, seconds)
        finished, value = worker.value
        raise value unless finished

        value
      ensure
        worker.kill
      end
    end

    # A run that was stopped before the hook began is one the hook is told of,
    # so only a stop that comes during the wait ends it.
    def self.wait(worker, seconds)
      signal = current_signal
      signal = nil if signal&.aborted?
      ends = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      loop do
        left = ends - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if worker.join(left.clamp(0.0, POLL))
        raise Interrupted, "the run was stopped" if signal&.aborted?
        raise Hung, "did not finish within #{seconds} s" if left <= 0
      end
    end
    private_class_method :wait

    def initialize(watch)
      @watch = watch
      @around = {} #: Hash[String, Array[Entry]]
      @observers = {} #: Hash[String, Array[Entry]]
      @serial = 0
      @disabled = false
      @built_in = {} #: Hash[String, bool]
    end

    # Marks +plugins+ as tlruby's own, which disabling the hooks leaves alone.
    def built_in(*plugins) = plugins.each { |plugin| @built_in[plugin] = true }

    # Takes the mark of #built_in back, as when the plugin is unloaded.
    def unmark(plugin) = @built_in.delete(plugin)

    # Turns off every hook of every other plugin, blocking ones included. They
    # stay listed.
    def disable
      @disabled = true
    end

    # Puts +handler+ around +point+, asked only for the subjects in +only+.
    # Lower +order+ runs further out. Returns what takes it away again.
    #
    # Without +guard+, a hook that raises, answers what cannot be used or is
    # slow is passed over and the action goes on. That is right for a hook that
    # adds or adjusts: logging, changing a text, adding context.
    #
    # With +guard+, the action is refused instead (Refused, naming the plugin
    # and why), and the hook is never skipped for being slow. Ask for it when
    # the hook exists to stop something: a permission check, a sandbox, the
    # removal of secrets from what comes back.
    def around(point, plugin:, order: 0, only: nil, limit: LIMIT, guard: false, at: nil, &handler)
      entry = Entry.new(plugin: plugin, point: point, order: order, serial: @serial += 1,
                        only: only && [only].flatten.freeze, limit: limit, guard: guard, handler: handler,
                        at: place(at || handler.source_location), last: Last.new)
      @around[point] = [*list_of(point), entry].sort_by { |held| [held.order, held.serial] }.freeze
      -> { @around[point] = list_of(point).reject { |held| held.equal?(entry) }.freeze }
    end

    # Runs +point+ for +value+: the wrapping hooks in order, then the block,
    # which is the core's own action. +accept+ says which answers can be used.
    # What comes after a hook runs at most once, unless the point is
    # +repeatable+, as a request that may be sent again is.
    def call(point, value, subject: nil, accept: nil, repeatable: false, &core)
      entries = list_of(point).select { |entry| runs?(entry) && (!entry.only || entry.only.include?(subject)) }
      return core.call(value) if entries.empty?

      run = Run.new(entries, core, accept, repeatable)
      begin
        answer = step(run, 0, Hooks.frozen(value))
      rescue StandardError, ScriptError, SystemStackError => error
        raise run.refused || error
      end
      refused = run.refused
      raise refused if refused

      answer
    end

    # Whether any hook wraps +point+. It allocates nothing.
    def hooked?(point)
      return false unless @around.key?(point)

      entries = @around.fetch(point)
      @disabled ? entries.any? { |entry| runs?(entry) } : !entries.empty?
    end

    # Today's hook: called with the payload, in the order registered. +blocks+
    # says that what calls it takes its failure or its answer to stop the action.
    def observe(event, handler, plugin: "unknown", at: nil, blocks: false)
      last = Last.new
      entry = Entry.new(plugin: plugin, point: event, order: 0, serial: @serial += 1, only: nil, limit: nil,
                        guard: blocks, handler: timed(handler, last), at: place(at || handler.source_location),
                        last: last)
      @observers[event] = [*watching(event), entry].freeze
      -> { @observers[event] = watching(event).reject { |held| held.equal?(entry) }.freeze }
    end

    def observers(event) = watching(event).filter_map { |entry| entry.handler if runs?(entry) }

    # As today: every observer in order, and what one raises comes out.
    def emit(event, payload)
      observers(event).each { |handler| handler.call(payload) }
    end

    # Every wrapping hook as [point, plugin, order], in the order it runs.
    def list = @around.values.flat_map { |entries| entries.map { |e| [e.point, e.plugin, e.order] } }

    def disabled? = @disabled

    # Every hook of both kinds, those of a point together and in the order they
    # run. It changes nothing.
    def catalog
      (@observers.values + @around.values).flat_map do |entries|
        entries.map.with_index(1) { |entry, order| listed(entry, order) }
      end
    end

    private

    def list_of(point) = @around.fetch(point) { [] }

    def watching(event) = @observers.fetch(event) { [] }

    def runs?(entry) = !@disabled || @built_in.key?(entry.plugin)

    def place(location) = location ? "#{location[0]}:#{location[1]}" : "unknown"

    # +handler+ with what it takes and what it raises written down.
    def timed(handler, last)
      lambda do |payload|
        began = @watch.now
        begin
          handler.call(payload)
        rescue StandardError, ScriptError, SystemStackError => error
          last.error = Hooks.masked("#{error.message} (#{error.class})")
          raise
        ensure
          last.seconds = @watch.now - began
        end
      end
    end

    def listed(entry, order)
      off = if !runs?(entry) then "off: disableAllHooks"
            elsif !entry.guard && @watch.off?(entry.plugin, entry.point) then "off after errors"
            end
      Listed.new(serial: entry.serial, point: entry.point, plugin: entry.plugin, order: order, guard: entry.guard,
                 only: entry.only, at: entry.at, seconds: entry.last.seconds, error: entry.last.error, off: off,
                 built_in: @built_in.key?(entry.plugin))
    end

    def step(run, index, value)
      entry = run.entries[index]
      return run.core.call(value) unless entry
      return step(run, index + 1, value) if !entry.guard && (run.interrupted || @watch.off?(entry.plugin, entry.point))

      refuse(run, entry, "the run was stopped", ran: false) if run.interrupted
      ask(run, index, entry, value)
    end

    # Asks the hook of +entry+, giving it +value+ and what comes after.
    def ask(run, index, entry, value)
      began = 0.0
      inner = 0.0
      open = true
      called = false
      passed = nil #: [untyped]? # whatever the point carries
      below = nil #: Exception?
      following = lambda do |changed = value|
        raise AlreadyRun, "the hook has answered; what comes after cannot be run any more" unless open

        refused = run.refused
        raise refused if refused
        if called && !run.repeatable
          raise AlreadyRun, "what comes after was already run; calling it again would repeat the action"
        end

        given = Hooks.frozen(changed)
        entered = @watch.now
        own = entered - began - inner
        refuse(run, entry, late(entry, own), ran: called) if entry.guard && over?(entry, own)
        called = true
        passed = below = nil
        begin
          result = step(run, index + 1, given)
          passed = [result]
          result
        rescue StandardError, ScriptError, SystemStackError => error
          below = error
          raise
        ensure
          inner += @watch.now - entered
        end
      end

      answer = nil #: untyped # whatever the hook answers, which +accept+ checks
      began = @watch.now
      begin
        answer = entry.handler.call(value, following)
      rescue Interrupted
        # The user stopped the run: the plugin did nothing wrong.
        run.interrupted = true
        refuse(run, entry, "the run was stopped", ran: called) if entry.guard
        return without(run, index, value, passed, below)
      rescue StandardError, ScriptError, SystemStackError => error
        # What failed further in, or was refused there, is not this hook's doing.
        raise if error.equal?(below) || error.equal?(run.refused)

        problem = Hooks.masked("#{error.message} (#{error.class})")
        entry.last.seconds = @watch.now - began - inner
        entry.last.error = problem
        refuse(run, entry, failure(entry, problem, error, value), ran: called) if entry.guard
        # One that hung is not waited for again.
        @watch.failed(entry.plugin, entry.point, problem, off: error.is_a?(Hung), error: error, data: value)
        return without(run, index, value, passed, below)
      ensure
        open = false
      end

      own = @watch.now - began - inner
      entry.last.seconds = own
      if entry.guard
        refuse(run, entry, late(entry, own), ran: called) if over?(entry, own)
      else
        @watch.took(entry.plugin, entry.point, own, entry.limit)
      end
      accept = run.accept
      return answer if !accept || accept.call(answer)

      problem = "answered #{answer.class}, which is not expected"
      entry.last.error = problem
      refuse(run, entry, failure(entry, problem, nil, value), ran: called) if entry.guard
      @watch.failed(entry.plugin, entry.point, problem, data: value)
      without(run, index, value, passed, below)
    end

    # Goes on without a hook whose own work failed. What came after it is not
    # run again: what it gave, or what it raised, stands.
    def without(run, index, value, passed, below)
      return passed.first if passed
      raise below if below

      step(run, index + 1, value)
    end

    def over?(entry, seconds)
      limit = entry.limit
      limit ? seconds > limit : false
    end

    def late(entry, seconds) = @watch.late(entry.plugin, entry.point, seconds, entry.limit || 0.0)

    def failure(entry, problem, error, value)
      @watch.failed(entry.plugin, entry.point, problem, error: error, data: value)
      "#{entry.point}: #{problem}"
    end

    # Refuses the whole call for the guard of +entry+. With +ran+ the action had
    # already run, and only what it gave can be held back.
    def refuse(run, entry, reason, ran:)
      reason = "#{reason}, after the action ran; its result is withheld" if ran
      said = Hooks.masked("Refused by plugin #{entry.plugin}: #{reason}".gsub(/[\x00-\x1f\x7f]+/, " "))
      refused = run.refused ||= Refused.new(said)
      raise refused
    end
  end
end
