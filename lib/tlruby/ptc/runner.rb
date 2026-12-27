# frozen_string_literal: true

require "io/wait"
require "json"
require "rbconfig"
require_relative "../agent/budget"

module TLRuby
  module PTC
    # Runs a bounded Ruby program in a dedicated subprocess using framed JSON
    # over private pipes and brokers every tool call through the parent.
    class Runner
      WORKER_PATH = File.expand_path("worker.rb", __dir__)
      FORBIDDEN_TOOLS = %w[ptc].freeze
      STRIPPED_ENV = %w[ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY OPENROUTER_API_KEY DEEPSEEK_API_KEY MISTRAL_API_KEY XAI_API_KEY TLRUBY_API_KEY].freeze

      Result = Data.define(:success, :value, :error) do
        # @implements Result
        def success? = success
      end

      def initialize(budget:, broker:, timeout: 30.0)
        @budget = budget
        @broker = broker
        @timeout = timeout
      end

      def run(code, signal: nil)
        return Result.new(success: false, value: nil, error: "PTC aborted") if signal&.aborted?
        return Result.new(success: false, value: nil, error: "PTC budget exhausted") if @budget.limit_met?

        parent_r, child_w = IO.pipe
        child_r, parent_w = IO.pipe
        pid = nil #: Integer?
        begin
          stripped_keys = (STRIPPED_ENV + ENV.keys.select { |k| k.end_with?("_API_KEY") }).uniq
          clean_env = stripped_keys.to_h { |k| [k, nil] } #: Hash[String, String?]
          pid = ::Kernel.spawn(
            clean_env,
            RbConfig.ruby, WORKER_PATH,
            pgroup: true,
            in: child_r,
            out: child_w,
            err: File::NULL,
            close_others: true
          )
          child_r.close
          child_w.close

          parent_w.puts(JSON.generate({ "code" => code }))
          parent_w.flush

          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
          loop do
            if signal&.aborted?
              return Result.new(success: false, value: nil, error: "PTC aborted")
            end

            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if remaining <= 0.0
              return Result.new(success: false, value: nil, error: "PTC timed out after #{@timeout}s")
            end

            wait_slice = remaining < 0.05 ? remaining : 0.05
            ready = parent_r.wait_readable(wait_slice)
            next unless ready

            line = parent_r.gets
            return Result.new(success: false, value: nil, error: "PTC worker exited unexpectedly") unless line

            msg = JSON.parse(line)
            return Result.new(success: false, value: nil, error: "Invalid PTC message") unless msg.is_a?(Hash)

            if msg["type"] == "tool_call"
              tool_name = msg["name"].to_s
              raw_args = msg["arguments"]
              empty = {} #: Hash[String, LLM::json]
              args = raw_args.is_a?(Hash) ? raw_args : empty
              if FORBIDDEN_TOOLS.include?(tool_name)
                parent_w.puts(JSON.generate({ "error" => "Recursive tool '#{tool_name}' is forbidden inside PTC" }))
                parent_w.flush
              else
                begin
                  out = @broker.call(tool_name, args)
                  parent_w.puts(JSON.generate({ "result" => out }))
                  parent_w.flush
                rescue StandardError => error
                  parent_w.puts(JSON.generate({ "error" => error.message }))
                  parent_w.flush
                end
              end
            elsif msg["type"] == "result"
              ok = msg["ok"] == true
              return Result.new(success: ok, value: msg["value"], error: msg["error"]&.to_s)
            end
          end
        ensure
          parent_r.close unless parent_r.closed?
          parent_w.close unless parent_w.closed?
          child_r.close unless child_r.closed?
          child_w.close unless child_w.closed?
          reap(pid)
        end
      end

      private

      def reap(pid)
        return unless pid

        begin
          Process.kill("TERM", -pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.2
        loop do
          waited = Process.waitpid(pid, Process::WNOHANG)
          return if waited

          break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.01
        end
        begin
          Process.kill("KILL", -pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        begin
          Process.waitpid(pid)
        rescue Errno::ECHILD
          nil
        end
      rescue Errno::ECHILD
        nil
      end
    end
  end
end
