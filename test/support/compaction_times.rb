# frozen_string_literal: true

# Times where a summary would cut a conversation of 2,000 messages, with the
# provider's token counts and without them, and prints the milliseconds of
# processor time as JSON. It is a process of its own, so that no runtime type
# check is measured with the cut.

require "json"
require "tlruby/compaction"
require "tlruby/session/store"

LLM = TLRuby::LLM
FILLER = "압축할 대화를 요약합니다. 파일 경로와 함수 이름을 그대로 둡니다. " * 8
CODE = "def total(items) = items.sum { |item| item.price * item.count }\n" * 4

def said(content, input:, output:, stop: "stop")
  reply = LLM::AssistantMessage.new(model: "claude-opus-5-5", content: content, provider: "anthropic",
                                    api: "anthropic-messages", stop_reason: stop)
  reply.usage.input = input
  reply.usage.output = output
  reply
end

def session(counted:)
  store = TLRuby::Session::Store.memory(cwd: "/work")
  (1..500).each do |number|
    call = LLM::ToolCall.new(id: "c#{number}", name: "read", arguments: { "path" => "a.rb" })
    [LLM::UserMessage.new(content: "#{number} #{FILLER}"),
     said([call], input: counted ? 1_000 : 0, output: counted ? 10 : 0, stop: "toolUse"),
     LLM::ToolResultMessage.new(tool_call_id: "c#{number}", tool_name: "read", content: [LLM::Text.new(CODE)],
                                is_error: false),
     said([LLM::Text.new(FILLER)], input: counted ? 2_000 : 0, output: counted ? 200 : 0)]
      .each { |message| store.append(TLRuby::Session::Entry.message(message)) }
  end
  store
end

times = [true, false].map do |counted|
  branch = session(counted: counted).branch
  abort "the conversation is not 2,000 messages" unless branch.size == 2_000

  GC.start
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  made = TLRuby::Compaction.plan(branch, window: 200_000)
  taken = (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
  abort "no place to cut was found" unless made

  taken
end
puts JSON.generate(times: times)
