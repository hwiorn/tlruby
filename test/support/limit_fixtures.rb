# frozen_string_literal: true

require "test_helper"
require "async"
require "json"
require "tlruby/llm/anthropic"
require "tlruby/llm/limit"
require "tlruby/agent/loop"
require "tlruby/tools/pipeline"
require_relative "fake_llm"

# A loop against the fake server whose clocks move only when something waits.
module LimitFixtures
  NoTools = Struct.new(:tools) do
    def hooks(_event) = []
  end

  # A wall clock and a steady one. A block given to #during runs at every wait.
  class Clock
    START = Time.utc(2026, 12, 25, 12, 0, 0)
    # How much one poll of a limit wait moves the clock, unless a test says.
    POLL = 600

    attr_reader :steady, :polls
    attr_accessor :slept

    def initialize
      @steady = 0.0
      @slept = 0.0
      @polls = 0
      @during = nil
    end

    def now = START + @steady + @slept

    def during(&block)
      @during = block
    end

    def advance(seconds) = @steady += seconds

    def poll(_seconds)
      @polls += 1
      @during&.call(@polls)
      advance(POLL)
    end
  end

  # Runs the block where the local time is UTC, so that what is told of a time
  # of the fixed clock is the same in every zone.
  def in_utc
    before = ENV.fetch("TZ", nil)
    ENV["TZ"] = "UTC"
    yield
  ensure
    ENV["TZ"] = before
  end

  # What a run did.
  Ran = Struct.new(:agent, :server, :events, :kept, :clock, keyword_init: true) do
    def requests = server.requests.size

    def of(type) = events.select { |event| event.type == type }

    def verdict = agent.verdict

    def sent(number) = server.requests.fetch(number).json.fetch("messages")
  end

  def refused(status, error, headers: {})
    FakeLLM.raw(JSON.generate({ type: "error", error: error }), status: status, headers: headers)
  end

  def rate_limited(headers = {}) = refused(429, { type: "rate_limit_error", message: "slow down" }, headers: headers)

  # The ChatGPT subscription's error, with the time it lifts.
  def used_up(resets_at, message: "The usage limit has been reached")
    refused(429, { type: "usage_limit_reached", plan_type: "plus", resets_at: resets_at.to_i, message: message })
  end

  def answer(text = "done") = FakeLLM.reply(FakeLLM.text_events(text))

  def anthropic(url) = TLRuby::LLM::Anthropic.new(api_key: "test-key", http: TLRuby::LLM::HTTP.new, base_url: url)

  def pipeline = TLRuby::Tools::Pipeline.new(NoTools.new([]))

  def user(text) = TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new(text)])

  def retries(clock, **settings)
    TLRuby::LLM::Retry.new(TLRuby::LLM::Retry::Settings.new(**settings), clock: -> { clock.steady },
                                                                       pause: ->(seconds) { clock.advance(seconds) },
                                                                       random: -> { 0.0 }, now: -> { clock.now })
  end

  def gate(clock)
    TLRuby::LLM::Limit::Gate.new(now: -> { clock.now }, pause: ->(seconds) { clock.poll(seconds) })
  end

  def loop_for(url, clock, waits: true, settings: {}, **options)
    TLRuby::Agent::Loop.new(client: anthropic(url), pipeline: pipeline, model: "claude-opus-5-5",
                            retries: retries(clock, **settings), clock: -> { clock.steady },
                            gate: (gate(clock) if waits), **options)
  end

  # Runs one prompt against +replies+. The block sees the loop, the clock and the
  # server before the run, to act during a wait.
  def run_limited(*replies, signal: nil, **options)
    clock = Clock.new
    FakeLLM.run(*replies) do |url, server|
      kept = []
      agent = loop_for(url, clock, keep_pause: ->(pause) { kept << pause }, **options)
      yield agent, clock, server, url if block_given?
      events = []
      agent.run([user("go")], signal: signal) { |event| events << event }
      Ran.new(agent: agent, server: server, events: events, kept: kept, clock: clock)
    end
  end
end
