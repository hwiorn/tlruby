# frozen_string_literal: true

require_relative "error_log"

module TLRuby
  # Takes an error to the error log and says the log's line where the user reads
  # it. Who knows where that is sets #say.
  class Reporter
    # @dynamic log
    attr_reader :log
    # @dynamic say=
    attr_writer :say

    def initialize(log, say = ->(_line) {})
      @log = log
      @say = say
    end

    # Writes +error+ down and says its line the first time it happens.
    def report(where, error, handled:, plugin: nil, data: {})
      entry = record(where, error, handled: handled, plugin: plugin, data: data)
      @say.call(entry.notice) if entry.first?
      entry
    end

    # Writes +error+ down, for a caller that shows its own line.
    def record(where, error, handled:, plugin: nil, data: {})
      @log.record(where, error, handled: handled, plugin: plugin, data: data)
    end

    # Says a line of the log itself, as when it cannot be written.
    def tell(line) = @say.call(line)

    # Runs the block and returns what it would have said, to be said after what
    # matters more.
    def holding
      say = @say
      held = [] #: Array[String]
      @say = ->(line) { held << line }
      begin
        yield
      ensure
        @say = say
      end
      held
    end
  end
end
