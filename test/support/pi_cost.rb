# frozen_string_literal: true

# What an event costs, in CPU time, run as a plain child process: without a
# hook against a method call that takes a block, and with one hook for
# comparison. Three rounds, all printed.

require "tlruby"
require "tlruby/pi_hooks"

module Baseline
  def self.fire(name, subject: nil) = nil
end

BATCHES = 40
CALLS = 20_000

def cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond)

# The 95th percentile of the nanoseconds one call takes, over the batches.
def p95(calls)
  times = Array.new(BATCHES) do
    began = cpu
    calls.times { yield }
    (cpu - began).fdiv(calls)
  end
  times.sort.fetch((BATCHES * 0.95).ceil - 1)
end

bare = TLRuby::PiHooks.none

# With "allocations", what 1000 events nothing is hooked to build and allocate.
if ARGV == ["allocations"]
  built = 0
  bare.fire("turn_start") { built += 1 }
  GC.disable
  before = GC.stat(:total_allocated_objects)
  1000.times { bare.fire("message_update") { built += 1 } }
  made = GC.stat(:total_allocated_objects) - before
  puts "built: #{built} allocated: #{made}"
  exit
end

hooked = TLRuby::PiHooks.none
hooked.on("message_update", plugin: "one") { nil }

messages = Array.new(200) { |i| TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new("m#{i} " * 50)]) }
reading = TLRuby::PiHooks.none
reading.on("context", plugin: "one") { nil }

added = (1..3).map do |round|
  base = p95(CALLS) { Baseline.fire("message_update") { {} } }
  none = p95(CALLS) { bare.fire("message_update") { {} } }
  one = p95(200) { hooked.fire("message_update") { {} } }
  context = p95(5) { reading.context(messages) }
  printf("round %d: method call p95 %.1f ns, event without hooks p95 %.1f ns, added %.1f ns; " \
         "one hook p95 %.1f us; context of 200 messages with one hook p95 %.2f ms\n",
         round, base, none, none - base, one / 1000, context / 1_000_000)
  none - base
end
printf("lowest p95 added: %.1f ns\n", added.min)
