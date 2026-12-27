# frozen_string_literal: true

require "time"
require_relative "../key_mask"
require_relative "entry"

module TLRuby
  module Session
    # Only the attached conversation owns a clock. A journal entry records
    # each admission as one unit, including the whole overdue batch and count.
    class Timers
      TYPE = "tlruby.timers"
      LIMIT = 20
      Row = Data.define(:number, :task, :started_at, :deadline, :state, :reason)

      # @dynamic count, warning, last_number
      attr_reader :count, :warning, :last_number

      def initialize(store, clock: -> { Time.now.utc })
        @store = store
        @clock = clock
        @rows = {} #: Hash[Integer, Row]
        @last_number = 0
        @sequence = 0
        @count = 0
        @invalid = false
        @warning = nil
        @mutex = Thread::Mutex.new
        restore
      end

      def rows = @mutex.synchronize { @rows.values }
      def pending = rows.select { |row| row.state == :paused }
      def capped? = count >= LIMIT

      def resume
        @mutex.synchronize do
          @rows.transform_values! { |row| row.state == :paused ? row.with(state: :waiting) : row }
        end
      end

      def arm(number, seconds, task)
        @mutex.synchronize do
          raise Error, "Duplicate timer number" if @rows.key?(number) || number <= 0

          start = @clock.call.getutc.freeze
          deadline = (start + seconds).freeze
          raise Error, "Invalid timer seconds" unless deadline.year <= 9999 && deadline - start >= 0.000000001

          text = KeyMask::SHARED.conceal(task).dup.freeze
          raise Error, "Invalid timer task" if text.strip.empty?

          row = Row.new(number, text, start, deadline, :waiting, nil)
          save("arm", { "number" => number, "task" => text, "start" => start.iso8601(9),
                        "deadline" => deadline.iso8601(9) })
          @last_number = number if number > @last_number
          @rows[number] = row
        end
      end

      def cancel(number)
        @mutex.synchronize do
          row = @rows[number] or return :stale
          return :already_ended unless row.state == :waiting || row.state == :paused

          save("cancel", { "number" => number })
          finish(number, :cancelled, "Cancelled")
          :cancelled
        end
      end

      def due
        now = @clock.call
        waiting = rows.select { |row| row.state == :waiting && row.deadline <= now }
        waiting.each_with_index.sort_by { |row, index| [row.deadline, index] }.map(&:first)
      end

      def next_wait
        deadline = rows.filter_map { |row| row.deadline if row.state == :waiting }.min
        (deadline - @clock.call).clamp(0.0, 1.0) if deadline
      end

      def claim(ready, automatic:)
        return if ready.empty? && !automatic

        @mutex.synchronize do
          raise Error, "20 unattended wakes reached. Send a message to continue." if automatic && capped?

          now = @clock.call
          numbers = ready.map(&:number)
          current = ready.all? do |row|
            row.equal?(@rows[row.number]) && row.state == :waiting && row.deadline <= now
          end
          raise Error, "Timer no longer due" unless numbers.uniq == numbers && current

          save("claim", { "numbers" => numbers, "automatic" => automatic })
          @count += 1 if automatic
          numbers.each { |number| finish(number, :completed, "Fired") }
        end
      end

      def submitted
        @mutex.synchronize do
          next if @count.zero?

          save("submitted", {})
          @count = 0
        end
      end

      private

      def save(action, fields)
        raise Error, "Cannot save to a damaged timer journal" if @invalid

        path = @store.path
        raise Error, "Cannot save timer before the conversation is recorded" if path && !File.file?(path)

        data = fields.merge("version" => 1, "store" => @store.id, "sequence" => @sequence + 1, "action" => action)
        @store.append(Entry.custom(TYPE, data), keep: false)
        @sequence += 1
      end

      def finish(number, state, reason)
        @rows[number] = @rows.fetch(number).with(state: state, reason: reason)
      end

      # All branches fence a terminal claim or cancellation, even if a rewind
      # put the conversation back between the arm and the terminal record.
      def restore
        return unless @store.entries.any? { |entry| entry["customType"] == TYPE }

        active = @store.branch.to_h { |entry| [entry["id"], true] }
        inactive = [] #: Array[Integer]
        uncertain = false
        @store.entries.each do |entry|
          uncertain = false if entry["type"] == "message" && entry["message"].is_a?(Hash) && entry["message"]["role"] == "assistant"
          next unless entry["customType"] == TYPE

          data = entry["data"]
          verify(entry["type"] == "custom" && data.is_a?(Hash))
          next if data["store"] != @store.id && @store.header["parentSession"]

          verify(data["store"] == @store.id && 1.eql?(data["version"]))
          verify((@sequence + 1).eql?(data["sequence"]))
          replay(data)
          inactive << data["number"] if data["action"] == "arm" && !active[entry["id"]]
          uncertain = true if data["action"] == "claim" && active[entry["id"]]
          @sequence += 1
        end
        inactive.each { |number| @rows.delete(number) }
        @warning = "Task dispatch was interrupted. Its outcome is uncertain; it will not be retried." if uncertain
      rescue ArgumentError, KeyError
        @rows.clear
        @count = 0
        @invalid = true
        @warning = "Damaged or duplicate timer journal ignored; automatic starts disabled."
      end

      def replay(data)
        number = data["number"]
        case data.fetch("action")
        when "arm"
          verify(number.is_a?(Integer) && number.positive? && !@rows.key?(number))
          verify(data.size == 8)
          @last_number = number if number > @last_number
          @rows[number] = read_arm(data)
        when "cancel"
          verify(data.size == 5 && @rows.fetch(number).state == :paused)
          finish(number, :cancelled, "Cancelled")
        when "claim"
          numbers = data.fetch("numbers")
          automatic = data.fetch("automatic")
          verify((automatic == true || automatic == false) && numbers.is_a?(Array))
          verify(data.size == 6 && (!automatic || !capped?) && (automatic || !numbers.empty?))
          @count += 1 if automatic
          numbers.each do |id|
            verify(@rows.fetch(id).state == :paused)
            finish(id, :completed, "Fired")
          end
        when "submitted"
          verify(data.size == 4 && @count.positive?)
          @count = 0
        else raise ArgumentError
        end
      end

      def read_arm(data)
        task = data.fetch("task")
        verify(task.is_a?(String) && task.match?(/[^[:space:]]/))
        start = Time.iso8601(data.fetch("start").to_s)
        deadline = Time.iso8601(data.fetch("deadline").to_s)
        verify(start.utc? && deadline.utc? && deadline > start && deadline.year <= 9999)
        verify(start.iso8601(9) == data["start"] && deadline.iso8601(9) == data["deadline"])
        Row.new(data.fetch("number"), KeyMask::SHARED.conceal(task).dup.freeze, start.freeze, deadline.freeze, :paused, nil)
      end

      def verify(condition)
        raise ArgumentError unless condition
      end
    end
  end
end
