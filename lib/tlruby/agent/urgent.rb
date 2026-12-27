# frozen_string_literal: true

require "async"

require_relative "../llm/message"
require_relative "cancel"

module TLRuby
  module Agent
    # Judges a message the user sends while a command of the model's runs or it
    # changes a file, and stops the command where the judge is sure the message
    # cannot wait. A file change is never stopped, and the message itself stays
    # in line and goes out at the usual place.
    class Urgent
      STOPPING = %w[stop redirect].freeze

      # +queued+ says whether a message still waits to be sent, and +notice+
      # tells the user why a command was stopped.
      def initialize(judge:, queued:, notice:)
        @judge = judge
        @queued = queued
        @notice = notice
        @commands = [] #: Array[Cancel]
        @changes = 0
        @inbox = nil
      end

      # Judges, while the block runs a turn's tools, what arrives during one of
      # its commands or file changes. Each message is judged on its own, so one
      # slow answer holds back no other. A judgment still on its way when the
      # tools are done is dropped. +signal+ is the run's own.
      def during(signal)
        judge = @judge
        return yield unless judge

        inbox = @inbox = Thread::Queue.new
        watcher = Async do
          task = Async::Task.current
          while (heard = inbox.pop)
            judge_apart(task, judge, heard, signal)
          end
        end
        begin
          yield
        ensure
          watcher.stop
          @inbox = nil
        end
      end

      # Runs a command under a signal a confident verdict trips, on top of the
      # run's +signal+.
      def command(signal)
        halt = Cancel.new
        @commands << halt
        begin
          yield Loop::Deadline.new(signal) { halt.aborted? }
        ensure
          @commands.delete(halt)
        end
      end

      # Runs a change to a file, which no verdict stops.
      def change
        @changes += 1
        begin
          yield
        ensure
          @changes -= 1
        end
      end

      def heard(message)
        @inbox&.push([message, @commands.dup]) unless @commands.empty? && @changes.zero?
      end

      private

      # A method of its own, so that each judgment holds its own message and
      # not the one the watcher heard last.
      def judge_apart(task, judge, heard, signal)
        message, commands = heard
        task.async { consider(judge, message, commands, signal) }
      end

      # Only the commands that ran when the message arrived, and run still.
      def consider(judge, message, commands, signal)
        content = message.content
        text = content.is_a?(String) ? content : content.filter_map { |part| part.text if part.is_a?(LLM::Text) }.join("\n")
        return if text.empty? || !@queued.call(message)

        decision = judge.steering(text)
        return unless STOPPING.include?(decision.verdict)

        live = commands & @commands
        return if live.empty? || signal&.aborted? || !@queued.call(message)

        live.each(&:abort!)
        @notice.call("Stopped the running command for your message: #{decision.reason}")
      end
    end
  end
end
