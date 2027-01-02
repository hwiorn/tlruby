# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "tlruby"
require "tlruby/llm/anthropic"
require "tlruby/llm/openai_completions"
require "tlruby/llm/openai_responses"
require "tlruby/agent/judge"
require "tlruby/compaction"

class LaunchSessionHeaderTest < Minitest::Test
  def test_all_provider_adapters_send_configured_proxy_session_header_to_loopback_proxy
    prev = ENV["TLRUBY_PROXY_SESSION_HEADER"]
    ENV["TLRUBY_PROXY_SESSION_HEADER"] = "x-custom-session"
    req = TLRuby::LLM::Request.new(model: "deepseek-v4.1-flash-1214", messages: [], prompt_cache_key: "sess-all-1")
    http = TLRuby::LLM::HTTP.allocate
    adapters = [
      TLRuby::LLM::Anthropic.new(api_key: "k", http: http, base_url: "http://127.0.0.1:41125", provider: "anthropic"),
      TLRuby::LLM::OpenAICompletions.new(api_key: "k", http: http, base_url: "http://127.0.0.1:41125/v1", provider: "greenpt"),
      TLRuby::LLM::OpenAICompletions.new(api_key: "k", http: http, base_url: "http://localhost:41125/v1", provider: "openrouter"),
      TLRuby::LLM::OpenAIResponses.new(api_key: "k", http: http, base_url: "http://[::1]:41125/v1", provider: "openai")
    ]
    adapters.each do |adapter|
      headers = adapter.send(:headers, req)
      assert_equal "sess-all-1", headers["x-custom-session"],
                   "expected x-custom-session for #{adapter.class} (#{adapter.provider})"
    end

    remote = [
      TLRuby::LLM::Anthropic.new(api_key: "k", http: http, base_url: "https://api.anthropic.com", provider: "anthropic"),
      TLRuby::LLM::OpenAICompletions.new(api_key: "k", http: http, base_url: "https://api.greenpt.ai/v1", provider: "greenpt"),
      TLRuby::LLM::OpenAIResponses.new(api_key: "k", http: http, base_url: "https://api.openai.com/v1", provider: "openai")
    ]
    remote.each do |adapter|
      refute adapter.send(:headers, req).key?("x-custom-session"),
             "did not expect x-custom-session for remote #{adapter.class}"
    end
  ensure
    prev ? ENV["TLRUBY_PROXY_SESSION_HEADER"] = prev : ENV.delete("TLRUBY_PROXY_SESSION_HEADER")
  end

  def test_all_provider_adapters_send_configured_proxy_headers_to_loopback_proxy
    prev = ENV["TLRUBY_PROXY_HEADERS"]
    ENV["TLRUBY_PROXY_HEADERS"] = JSON.generate({ "X-Proxy-Model" => "deepseek-v4.1-flash-1214", "bad\nkey" => "x" })
    req = TLRuby::LLM::Request.new(model: "deepseek-v4.1-flash-1214", messages: [])
    http = TLRuby::LLM::HTTP.allocate
    adapters = [
      TLRuby::LLM::Anthropic.new(api_key: "k", http: http, base_url: "http://127.0.0.1:41125", provider: "anthropic"),
      TLRuby::LLM::OpenAICompletions.new(api_key: "k", http: http, base_url: "http://127.0.0.1:41125/v1", provider: "greenpt"),
      TLRuby::LLM::OpenAIResponses.new(api_key: "k", http: http, base_url: "http://localhost:41125/v1", provider: "openai")
    ]
    adapters.each do |adapter|
      headers = adapter.send(:headers, req)
      assert_equal "deepseek-v4.1-flash-1214", headers["x-proxy-model"]
      refute headers.key?("bad\nkey")
    end

    remote = TLRuby::LLM::OpenAICompletions.new(api_key: "k", http: http, base_url: "https://api.greenpt.ai/v1", provider: "greenpt")
    refute remote.send(:headers, req).key?("x-proxy-model")
  ensure
    prev ? ENV["TLRUBY_PROXY_HEADERS"] = prev : ENV.delete("TLRUBY_PROXY_HEADERS")
  end

  def test_judge_request_includes_session_prompt_cache_key
    session = Struct.new(:id).new("sess-judge-1")
    judge = TLRuby::Agent::Judge.allocate
    judge.instance_variable_set(:@session, session)

    req = judge.send(:request_for, TLRuby::Agent::Judge::ACTIONS, { "tool" => "bash" },
                     "deepseek-v4.1-flash-1214", nil, TLRuby::Agent::Cancel.new)

    assert_equal "sess-judge-1", req.prompt_cache_key
  end

  def test_compaction_transcript_request_includes_prompt_cache_key_for_any_model
    seen = []
    client = TLRuby::LLM::Anthropic.allocate
    client.define_singleton_method(:stream) do |request, &emit|
      seen << request.prompt_cache_key
      msg = TLRuby::LLM::AssistantMessage.new(
        content: [TLRuby::LLM::Text.new("ok")],
        model: request.model,
        provider: "anthropic",
        stop_reason: "stop"
      )
      emit&.call(TLRuby::LLM::Event.new(type: "done", message: msg))
      msg
    end
    branch = [
      { "type" => "message", "id" => "m1", "parentId" => nil,
        "message" => { "role" => "user", "content" => [{ "type" => "text", "text" => "hello " * 20 }] } },
      { "type" => "message", "id" => "m2", "parentId" => "m1",
        "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "world " * 20 }] } },
      { "type" => "message", "id" => "m3", "parentId" => "m2",
        "message" => { "role" => "user", "content" => [{ "type" => "text", "text" => "last" }] } }
    ]
    settings = TLRuby::Compaction::Settings.new(keep_recent_tokens: 10, reserve_tokens: 10)
    plan = TLRuby::Compaction.plan(branch, window: 200, settings: settings)
    %w[claude-sonnet-4-6 gpt-5.4 deepseek-v4.1-flash-1214].each do |model|
      result = TLRuby::Compaction.run(plan, provider: client, model: model,
                                            prefix: nil, prompt_cache_key: "sess-#{model}")
      assert_equal :compacted, result.status, result.error
    end

    assert_equal %w[sess-claude-sonnet-4-6 sess-gpt-5.4 sess-deepseek-v4.1-flash-1214], seen
  end
end
