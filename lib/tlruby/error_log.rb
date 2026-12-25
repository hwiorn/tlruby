# frozen_string_literal: true

require "json"
require "monitor"
require "securerandom"
require "time"

require_relative "error_log/redactor"
require_relative "error_log/run_marker"
require_relative "error_log/sink"

module TLRuby
  # The errors of tlruby and of what is loaded into it, one JSON object a line in
  # <agent folder>/logs/errors.jsonl, for reading afterwards what went wrong.
  #
  # #record never raises. It takes no free text about the situation: whatever
  # the error was about goes in +data:+, of which only the name, class and size
  # are written and whose text is taken out of the messages.
  #
  #   log.record("tool.execute", error, handled: "returned the error to the model",
  #              data: { arguments: call.arguments })
  #
  # An error of the same class at the same place is counted: the first is written
  # at once, the count when it doubles, after REPEAT_SECONDS and at #close.
  class ErrorLog
    MAX_BYTES = 1_048_576
    FILE_NAME = "errors.jsonl"
    REPEAT_SECONDS = 5.0
    TALLIES = 200
    CAUSES = 5
    FRAMES = 100
    CAUSE_FRAMES = 30
    REASON_CHARS = 160

    Report = Data.define(:notice, :count, :written) do
      # @implements Report
      def first? = count == 1
    end

    # What is known of an error that has been written.
    class Tally
      # @dynamic id, line, reason, plugin, count, count=, saved, saved=, saved_at, saved_at=
      attr_reader :id, :line, :reason, :plugin
      attr_accessor :count, :saved, :saved_at

      def initialize(line, reason, now)
        @id = line[:id]
        @line = line
        @reason = reason
        @plugin = line.dig(:plugin, :name)
        @count = 1
        @saved = 1
        @saved_at = now
      end
    end

    # Set in Fiber storage by who runs one of several conversations at a time;
    # an error there is logged under it and not under #session_id.
    SESSION = :tlruby_session

    # @dynamic folder, path, failure, session_id, session_id=
    attr_reader :folder, :path, :failure
    attr_accessor :session_id

    # +agent_dir+ is nil when there is no home folder. +mask+ holds the keys the
    # program knows, those learned later too. With +later:+ the folder is not
    # known yet, and nothing is written until #place_under.
    def initialize(agent_dir, home: nil, env: ENV, mask: KeyMask::SHARED, max_bytes: MAX_BYTES, terminal_size: nil,
                   notify: nil, later: false)
      @max_bytes = max_bytes
      settle_in(agent_dir)
      @later = later
      @home = home
      @redactor = Redactor.new(env, mask)
      @terminal = { TERM: env["TERM"], TERM_PROGRAM: env["TERM_PROGRAM"] }
      @terminal_size = terminal_size
      @notify = notify
      @lock = Monitor.new
      @tallies = {}
      @session_id = nil
      @failure = nil
    end

    # Where a log made with +later:+ goes, once the profile is chosen.
    def place_under(agent_dir)
      @lock.synchronize do
        settle_in(agent_dir)
        @later = false
      end
    end

    # +where+ is a short name of the place, +handled+ a constant English phrase
    # for what tlruby did about it. With +grouped:+ false every call is written.
    def record(where, error, handled:, plugin: nil, data: {}, grouped: true)
      @lock.synchronize do
        key = [where, error.class.to_s, plugin && name_of(plugin), error.backtrace&.first] if grouped
        known = key && @tallies[key]
        next repeated(known) if known

        line = entry(where, error, handled, plugin, data)
        written = write(line)
        reason = reason_of(line)
        remember(key, Tally.new(line, reason, now)) if key && written
        report(line.dig(:plugin, :name), reason, 1, written)
      end
    rescue StandardError, SystemStackError => failure
      # Whatever goes wrong in here must not become a second error of the caller.
      fail_with(failure)
      report(nil, error.class.to_s, 1, false)
    end

    # A line that is not an error, such as the end of a hang.
    def note(where, text)
      @lock.synchronize do
        write(stamp.merge(where: @redactor.plain(where), event: @redactor.plain(text)))
      end
    end

    # Writes the counts that are older than +older_than+ seconds.
    def flush(older_than: 0.0)
      @lock.synchronize do
        @tallies.each_value { |tally| save_count(tally) if now - tally.saved_at >= older_than }
      end
    end

    def close = flush

    def shown_path
      path = @path
      return "the error log" unless path

      home = @home
      home && !home.empty? && path.start_with?("#{home}/") ? "~#{path.delete_prefix(home)}" : path
    end

    # Says once that the log cannot be written.
    def fail_with(error)
      return false if @failure

      at = " at #{shown_path}" if @path
      message = "cannot write the error log#{at}: #{@redactor.plain(error.message)}"
      @failure = message
      begin
        @notify&.call(message)
      rescue StandardError
        # A screen that cannot show it must not stop the program either; the
        # message stays in #failure.
      end
      false
    end

    private

    def settle_in(agent_dir)
      folder = agent_dir && File.join(agent_dir, "logs")
      @folder = folder
      @path = folder && File.join(folder, FILE_NAME)
      @sink = folder && Sink.new(folder, FILE_NAME, @max_bytes)
    end

    def entry(where, error, handled, plugin, data)
      content = @redactor.content(data.values)
      line = stamp.merge(
        ruby: RUBY_VERSION, platform: RUBY_PLATFORM, terminal: terminal, pid: Process.pid,
        id: SecureRandom.hex(4), where: @redactor.plain(where), error: described(error, content, FRAMES),
        handled: @redactor.plain(handled), count: 1
      )
      line[:plugin] = named(plugin) if plugin
      causes = causes_of(error, content)
      line[:causes] = causes unless causes.empty?
      line[:data] = @redactor.summary(data) unless data.empty?
      line
    end

    def described(error, content, limit)
      frames = (error.backtrace || []).map { |frame| @redactor.frame(frame) }
      # The start says where it broke, the end how it got there.
      if frames.length > limit
        tail = limit / 5
        frames = frames.first(limit - tail) + ["[... #{frames.length - limit} frames cut]"] + frames.last(tail)
      end
      { class: error.class.to_s, message: @redactor.message(error, content), backtrace: frames }
    end

    def causes_of(error, content)
      # A cause is written like the error, as a line of JSON.
      causes = [] #: Array[Hash[Symbol, untyped]]
      # @type var cause: Exception?
      cause = error.cause
      while cause && causes.length < CAUSES
        causes << described(cause, content, CAUSE_FRAMES)
        cause = cause.cause
      end
      causes
    end

    def name_of(plugin)
      case plugin
      when String then plugin
      else plugin.name
      end
    end

    def named(plugin)
      found = { name: @redactor.plain(name_of(plugin)) }
      found[:version] = @redactor.plain(plugin.public_send(:version).to_s) if plugin.respond_to?(:version)
      found
    end

    def stamp
      session = Fiber[SESSION] || @session_id
      { time: Time.now.iso8601(3), tlruby: VERSION, session: session && @redactor.plain(session) }
    end

    def terminal
      columns, rows = @terminal_size&.call
      @terminal.merge(columns:, rows:)
    rescue StandardError
      # A terminal that is gone has no size, and the error is worth more than it.
      @terminal
    end

    def remember(key, tally)
      if @tallies.size >= TALLIES && (oldest = @tallies.shift)
        save_count(oldest.last)
      end
      @tallies[key] = tally
    end

    def repeated(tally)
      tally.count += 1
      # Powers of two, so that a crash loses at most half of a fast count.
      due = tally.count.nobits?(tally.count - 1) || now - tally.saved_at >= REPEAT_SECONDS
      written = due ? save_count(tally) : true
      report(tally.plugin, tally.reason, tally.count, written)
    end

    def save_count(tally)
      return true if tally.count == tally.saved

      line = stamp.merge(repeat_of: tally.id, where: tally.line[:where], class: tally.line.dig(:error, :class),
                         count: tally.count)
      return false unless write(line)

      tally.saved = tally.count
      tally.saved_at = now
      true
    end

    def write(line)
      return false if @later

      sink = @sink
      return fail_with(IOError.new("there is no home folder")) unless sink

      sink.write("#{JSON.generate(line)}\n")
      true
    rescue StandardError => error
      fail_with(error)
    end

    def reason_of(line)
      first = @redactor.plain(line.dig(:error, :message).to_s.lines.first.to_s.chomp)
      return line.dig(:error, :class).to_s if first.empty?

      first.length > REASON_CHARS ? "#{first[0, REASON_CHARS]}..." : first
    end

    def report(plugin, reason, count, written)
      subject = plugin ? "Plugin #{plugin} failed" : "Error"
      tail = written ? "details in #{shown_path}" : "the error log could not be written"
      Report.new(notice: "#{subject}: #{reason} (#{tail})", count:, written:)
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
