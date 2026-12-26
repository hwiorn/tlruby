# tlruby 1단계 구현 계획

> **For agentic workers:** REQUIRED SUB-SKILL: Use `subagent-driven-dev` skill (recommended) or the plan skill's EXECUTE mode. Steps use `- [ ]` syntax for tracking.

**Goal:** 매일 쓸 수 있는 기본 에이전트를 만든다. 명령행, 전체 화면, ACP에서 Pi처럼 대화하고 도구를 쓴다.
**Architecture:** 작은 커널에 LLM 연결, 도구, 세션, 화면이 모두 플러그인으로 붙는다. 에이전트 루프는 이벤트만 내보내고 print, JSON, 화면, ACP가 같은 이벤트를 받는다. 동시성은 async 이벤트 루프 하나로 처리한다.
**Tech Stack:** Ruby 4.0, async, ratatui-rb, kramdown, rouge, Net::HTTP, zlib, Minitest, RBS, Steep
**Intent:** docs/interviews/2026-12-24-tlruby-design.md
**Spec:** docs/specs/2026-12-24-tlruby-stage1-spec.md
**Allium:** docs/requirements/2026-12-24-tlruby-stage1.allium, docs/requirements/2026-12-24-tlruby-stage1-types.allium

---

## 완료의 뜻

작업마다 `bin/check`가 통과해야 한다. 이 명령은 전체 시험, `rbs validate`, Steep strict, RBS 실행 중 검사를 모두 돌린다. 하나라도 실패하거나 도구가 없으면 완료가 아니다.

## 재사용과 단순화

- LLM은 ruby_llm 2.3.0, ACP는 acp-sdk 0.16.0에서 필요한 코드만 가져온다. 가져온 코드도 RBS와 Steep을 통과해야 한다.
- 도구, 세션, 입력창은 Pi 소스를 읽고 Ruby답게 다시 쓰며, Pi의 시험 사례를 먼저 옮긴다.
- 저장소는 JSONL 파일만 쓴다. 데이터베이스와 백그라운드 데몬은 없다.
- 플러그인 DSL, mod와 외부 플러그인 적재, MCP, RPC는 2단계다. 요약, 스킬, 프롬프트 템플릿은 Q38로 1단계에 들어왔다. 1단계 커널은 내장 플러그인만 적재한다.
- 화면 요소는 작업 27에서 플러그인이 교체할 수 있는 자리로 옮긴다(Q41). 그 전 작업은 앱이 직접 부르되, 그릴 내용과 그리는 일을 나눠 둔다.

## 순서

위험이 큰 것부터 한다. 작업 2에서 명령, 커널, LLM을 끝까지 연결하고, 작업 3~6에서 도구 실행 경계와 세션 보존을 먼저 굳힌다. 화면(11~18)은 0단계의 gem이 있어야 시작한다. 작업 7과 10은 화면과 상관없이 나란히 할 수 있다.

## 함께 쓰는 시험 도구

- `test/support/fake_llm.rb`: 정한 응답을 스트리밍하고 받은 요청을 돌려주는 로컬 서버. 작업 2.
- `test/support/pty_screen.rb`: 실제 명령을 PTY에서 띄우고 화면 글자를 읽는 도구. 작업 11.
- `script/proof <번호>`: 실제 `exe/tlruby`로 그 작업의 대표 장면을 실행하고 결과를 확인한 뒤 `PROOF OK`를 출력한다. 작업 1에서 만들고 작업마다 장면을 더한다.

## 등록할 때 주의

작업 등록기는 새 코드가 이미 있는 코드에 연결되는지 검사한다. 지금은 코드가 하나도 없으므로, 작업 1의 뼈대를 먼저 커밋한 뒤 나머지를 등록한다.

## 작업

### 작업 1: 뼈대와 타입 검사 관문

- 요구사항: REQ-TYPE-1, REQ-TYPE-2, REQ-TYPE-3
- 먼저 끝나야 하는 작업: 없음
- 파일: `exe/tlruby`, `lib/tlruby/cli.rb`, `lib/tlruby.rb`, `tlruby.gemspec`, `Gemfile`, `Steepfile`, `bin/typecheck`, `bin/check`, `bin/test`, `sig/tlruby/cli.rbs`, `sig/vendor/async.rbs`, `test/typecheck_test.rb`
- 만들 것: `exe/tlruby --version`만 되는 뼈대. `bin/typecheck`는 `rbs validate`, Steep strict, 빠진 서명 찾기를 차례로 돌린다. `bin/check`는 여기에 전체 시험과 RBS 실행 중 검사를 더하고 `CHECK OK`를 출력한다.
- 완료 조건: 서명을 빼거나 타입을 틀리게 하면 실패하고, 고치면 통과한다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_rejects_a_method_without_a_signature
  in_project_copy do
    File.write("lib/tlruby/extra.rb", "module TLRuby; class Extra; def call = 1; end; end\n")
    refute system("bin/typecheck", out: File::NULL), "bin/typecheck accepted an unsigned method"
  end
end
```

- [ ] **2. 실패 확인**: `bin/test test/typecheck_test.rb` → 실패 출력에 `bin/typecheck accepted an unsigned method`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-1/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/typecheck_test.rb`, `bin/check`, `script/proof 1`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 2: 커널 위에서 Anthropic으로 한 번 답한다

- 요구사항: REQ-KERNEL-1, REQ-KERNEL-2, REQ-LLM-1, REQ-LLM-5, REQ-CLI-2, REQ-SESSION-2
- 먼저 끝나야 하는 작업: 1
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/kernel.rb`, `lib/tlruby/plugin.rb`, `lib/tlruby/llm/http.rb`, `lib/tlruby/llm/sse.rb`, `lib/tlruby/llm/anthropic.rb`, `lib/tlruby/modes/print.rb`, `test/support/fake_llm.rb`, `test/kernel_test.rb`, `test/llm/anthropic_test.rb`, `test/llm/http_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: `Kernel#load(plugin)`, `#unload(name)`, `#service(name)`. `Plugin::Context`가 등록한 것의 해제 함수를 모아 역순으로 부른다. `LLM::Anthropic#stream(request) { |event| }`이 Pi 이벤트를 낸다. 가짜 LLM 서버는 이후 모든 작업이 함께 쓴다.
- 완료 조건: 실제 명령이 가짜 서버의 답을 출력하고 ~/.pi는 그대로다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_prints_only_the_answer
  FakeLLM.run(text: "안녕하세요") do |url|
    out, err, status = tlruby("-p", "인사해 줘", anthropic: url)
    assert_equal "안녕하세요\n", out, "expected stdout to be the answer; stderr: #{err}"
    assert status.success?
  end
end
```

- [ ] **2. 실패 확인**: `bin/test test/kernel_test.rb test/llm/anthropic_test.rb test/llm/http_test.rb` → 실패 출력에 `expected stdout to be the answer`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-2/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/kernel_test.rb test/llm/anthropic_test.rb test/llm/http_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 2`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 3: 도구 파이프라인과 에이전트 루프

- 요구사항: REQ-PIPE-1, REQ-LOOP-1, REQ-LOOP-4, REQ-TOOL-1
- 먼저 끝나야 하는 작업: 2
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/agent/loop.rb`, `lib/tlruby/agent/events.rb`, `lib/tlruby/tools/pipeline.rb`, `lib/tlruby/tools/read.rb`, `lib/tlruby/tools/truncate.rb`, `test/agent_loop_test.rb`, `test/tool_pipeline_test.rb`, `test/tools/read_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: `Agent::Loop#run(messages) { |event| }`, `Tools::Pipeline#call(tool_call, signal:)`. 훅은 `:allow`, `[:deny, 이유]`, `[:ask, 질문]`을 돌려준다. 읽기 도구는 최대 네 개까지 동시에 돌린다.
- 완료 조건: 모델이 부른 read의 결과가 다음 요청에 들어간다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_sends_the_tool_result_back
  FakeLLM.run(tool("read", path: "a.txt"), text("끝")) do |url, requests|
    File.write("a.txt", "비밀번호 아님")
    tlruby("-p", "읽어 줘", anthropic: url)
    assert_includes requests.last.to_json, "비밀번호 아님", "file content never reached the model"
  end
end
```

- [ ] **2. 실패 확인**: `bin/test test/agent_loop_test.rb test/tool_pipeline_test.rb test/tools/read_test.rb` → 실패 출력에 `file content never reached the model`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-3/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/agent_loop_test.rb test/tool_pipeline_test.rb test/tools/read_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 3`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 4: 나머지 도구 여섯 개

- 요구사항: REQ-TOOL-2, REQ-TOOL-3, REQ-TOOL-4, REQ-TOOL-5, REQ-KERNEL-3
- 먼저 끝나야 하는 작업: 3
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/tools/bash.rb`, `lib/tlruby/tools/edit.rb`, `lib/tlruby/tools/edit_diff.rb`, `lib/tlruby/tools/write.rb`, `lib/tlruby/tools/grep.rb`, `lib/tlruby/tools/find.rb`, `lib/tlruby/tools/ls.rb`, `lib/tlruby/tools/file_queue.rb`, `test/tools/bash_test.rb`, `test/tools/edit_test.rb`, `test/tools/write_test.rb`, `test/tools/search_test.rb`, `test/kernel_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: Pi의 도구 시험 사례를 먼저 옮긴다. bash는 새 프로세스 그룹에서 돌고, write와 edit은 임시 파일에 쓴 뒤 이름을 바꾼다. rg와 fd가 없으면 Ruby로 찾는다.
- 완료 조건: Pi와 같은 입력에 같은 결과와 오류 문구가 나온다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_leaves_the_file_alone_when_one_edit_fails
  File.write("a.rb", "one\ntwo\n")
  result = edit("a.rb", [{ "oldText" => "one", "newText" => "1" }, { "oldText" => "three", "newText" => "3" }])
  assert result.error?
  assert_equal "one\ntwo\n", File.read("a.rb"), "file changed after a failed edit"
end
```

- [ ] **2. 실패 확인**: `bin/test test/tools/bash_test.rb test/tools/edit_test.rb test/tools/write_test.rb test/tools/search_test.rb test/kernel_test.rb` → 실패 출력에 `file changed after a failed edit`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-4/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tools/bash_test.rb test/tools/edit_test.rb test/tools/write_test.rb test/tools/search_test.rb test/kernel_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 4`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 5: 강제 종료를 견디는 Pi v3 세션

- 요구사항: REQ-SESSION-1, REQ-SESSION-3, REQ-SESSION-4, REQ-SESSION-5, REQ-PIPE-2
- 먼저 끝나야 하는 작업: 4
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/session/store.rb`, `lib/tlruby/session/entry.rb`, `lib/tlruby/session/migrate.rb`, `lib/tlruby/session/lock.rb`, `lib/tlruby/tools/pipeline.rb`, `test/session_test.rb`, `test/durability_test.rb`, `test/e2e/print_mode_test.rb`, `test/e2e/session_interop_test.rb`
- 만들 것: `Session::Store#append(entry)`는 한 줄을 쓰고 디스크에 확정한 뒤 돌아온다. 여는 동안 `flock`으로 잠근다. 도구 호출은 실행 전에 기록하고, 결과 없는 호출은 다시 실행하지 않는다. 300턴 강제 종료 시험을 둔다.
- 완료 조건: 임의 시점에 죽여도 열리고, 원본 Pi와 서로 파일을 연다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_does_not_repeat_a_tool_after_a_crash
  kill_before_result("write", path: "a.txt", content: "x") { |id| @session = id }
  File.delete("a.txt") if File.exist?("a.txt")
  tlruby("-p", "계속", "--session", @session)
  refute File.exist?("a.txt"), "interrupted write ran again"
end
```

- [ ] **2. 실패 확인**: `bin/test test/session_test.rb test/durability_test.rb test/e2e/print_mode_test.rb` → 실패 출력에 `interrupted write ran again`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-5/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/session_test.rb test/durability_test.rb test/e2e/print_mode_test.rb`, `bin/check`, `bin/test test/e2e/session_interop_test.rb`, `script/proof 5`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 6: 루프 판정, 상한, 사용량, 캐시 안정성

- 요구사항: REQ-LOOP-2, REQ-LOOP-5, REQ-LLM-6, REQ-LLM-7
- 먼저 끝나야 하는 작업: 5
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/agent/controller.rb`, `lib/tlruby/agent/repetition.rb`, `lib/tlruby/usage.rb`, `lib/tlruby/llm/prefix_guard.rb`, `test/loop_controller_test.rb`, `test/usage_test.rb`, `test/cache_stability_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: `Agent::Controller#decide(turn) -> Verdict`. `Verdict`는 `:continue`, `:done`, `:blocked`, `:limit`, `:cancelled`와 이유를 담는다. 3단계 루프가 이 판정을 그대로 쓴다.
- 완료 조건: 판정과 이유가 세션에 남고 반복과 상한에서 멈춘다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_stops_when_nothing_changes
  controller = Controller.new(limits: Limits.new(repeats: 3))
  turn = turn_with(call: ["read", { "path" => "a" }], result: "same")
  verdicts = 3.times.map { controller.decide(turn).kind }
  assert_equal :limit, verdicts.last, "same tool call repeated without a stop"
end
```

- [ ] **2. 실패 확인**: `bin/test test/loop_controller_test.rb test/usage_test.rb test/cache_stability_test.rb` → 실패 출력에 `same tool call repeated without a stop`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-6/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/loop_controller_test.rb test/usage_test.rb test/cache_stability_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 6`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 7: OpenAI 두 방식

- 요구사항: REQ-LLM-2, REQ-LLM-3
- 먼저 끝나야 하는 작업: 3
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/llm/openai_completions.rb`, `lib/tlruby/llm/openai_responses.rb`, `lib/tlruby/llm/transform.rb`, `test/llm/openai_completions_test.rb`, `test/llm/openai_responses_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: ruby_llm 2.3.0의 요청 만들기와 응답 해석을 가져와 Pi 이벤트로 바로 내보낸다. Pi의 `openai-*` 시험 사례를 옮긴다.
- 완료 조건: 같은 대화가 세 방식에서 같은 모양의 메시지가 된다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_joins_tool_arguments_across_chunks
  message = stream_completions(['{"pa', 'th":"a', '.txt"}'])
  assert_equal({ "path" => "a.txt" }, message.tool_calls.first.arguments, "tool arguments were not joined")
end
```

- [ ] **2. 실패 확인**: `bin/test test/llm/openai_completions_test.rb test/llm/openai_responses_test.rb` → 실패 출력에 `tool arguments were not joined`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-7/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/llm/openai_completions_test.rb test/llm/openai_responses_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 7`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 8: 재시도와 문맥 초과 판별

- 요구사항: REQ-LLM-4
- 먼저 끝나야 하는 작업: 7
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/llm/retry.rb`, `lib/tlruby/llm/overflow.rb`, `test/llm/retry_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: Pi의 `retry.ts`와 `overflow.ts` 기준을 옮긴다. 기다림은 취소할 수 있고, 내용을 이미 받은 뒤에는 조용히 다시 보내지 않는다.
- 완료 조건: 일시 오류만 정한 횟수 안에서 다시 시도한다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_does_not_retry_a_bad_request
  FakeLLM.run(status: 400) do |url, requests|
    tlruby("-p", "x", anthropic: url)
    assert_equal 1, requests.size, "bad request was retried"
  end
end
```

- [ ] **2. 실패 확인**: `bin/test test/llm/retry_test.rb` → 실패 출력에 `bad request was retried`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-8/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/llm/retry_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 8`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 9: 명령행, 설정, JSON 모드, 프로젝트 지침

- 요구사항: REQ-CLI-1, REQ-CLI-3, REQ-CLI-5, REQ-CLI-6
- 먼저 끝나야 하는 작업: 6, 8
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/cli/args.rb`, `lib/tlruby/config.rb`, `lib/tlruby/system_prompt.rb`, `lib/tlruby/modes/json.rb`, `test/cli/args_test.rb`, `test/cli/config_test.rb`, `test/system_prompt_test.rb`, `test/e2e/json_mode_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: Pi의 `args.test.ts` 사례를 옮긴다. 프로젝트 폴더의 설정은 API 키를 보낼 서버 주소를 바꾸지 못한다.
- 완료 조건: 지원하는 옵션은 Pi와 같은 뜻이고 나머지는 이름을 밝히며 실패한다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_names_an_unsupported_option
  _out, err, status = tlruby("--theme", "dark", "-p", "x")
  refute status.success?, "unsupported option was accepted"
  assert_includes err, "--theme"
end
```

- [ ] **2. 실패 확인**: `bin/test test/cli/args_test.rb test/cli/config_test.rb test/system_prompt_test.rb test/e2e/json_mode_test.rb` → 실패 출력에 `unsupported option was accepted`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-9/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/cli/args_test.rb test/cli/config_test.rb test/system_prompt_test.rb test/e2e/json_mode_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 9`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 10: ACP 기본 연결

- 요구사항: REQ-ACP-1, REQ-ACP-2, REQ-ACP-3, REQ-ACP-4
- 먼저 끝나야 하는 작업: 6, 8
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/acp/connection.rb`, `lib/tlruby/acp/stdio.rb`, `lib/tlruby/acp/messages.rb`, `lib/tlruby/acp/agent.rb`, `test/fixtures/acp/schema-v1.json`, `test/acp_test.rb`
- 만들 것: acp-sdk 0.16.0의 연결, stdio, 취소, 오류 코드를 가져와 async에 맞게 고친다. 나가는 메시지를 모두 공식 스키마로 검사한다. acp-sdk는 시험에서만 상대 앱으로 쓴다.
- 완료 조건: acp-sdk 클라이언트로 대화, 도구, 승인, 중단이 된다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_answers_initialize_with_version_one
  with_acp_client do |client|
    reply = client.connect(protocol_version: 1)
    assert_equal 1, reply.protocol_version, "agent did not answer initialize"
  end
end
```

- [ ] **2. 실패 확인**: `bin/test test/acp_test.rb` → 실패 출력에 `agent did not answer initialize`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-10/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/acp_test.rb`, `bin/check`, `script/proof 10`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 11: 전체 화면 대화와 빠른 중단

- 요구사항: REQ-TUI-1, REQ-TUI-2, REQ-TUI-3, REQ-LOOP-3, REQ-CLI-4
- 먼저 끝나야 하는 작업: 9
- 파일: `lib/tlruby/cli.rb`, `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/input.rb`, `lib/tlruby/tui/transcript.rb`, `lib/tlruby/tui/status_line.rb`, `lib/tlruby/tui/markdown.rb`, `test/support/pty_screen.rb`, `test/tui/app_test.rb`, `test/abort_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 표준 입력을 async로 기다린 뒤 `poll(0)`으로 읽는다. 화면은 필요할 때만 그린다. 크기 변경과 신호를 여기서 처음 확인한다. 0단계의 gem이 필요하다.
- 완료 조건: 답변 중에도 입력이 보이고 100ms 안에 중단되며 셸이 원래대로 돌아온다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_streams_an_answer_and_restores_the_shell
  screen(text: "화면 답변") do |s|
    s.type("질문\r")
    assert s.wait_for("화면 답변"), "answer never appeared on screen"
    s.type("\x04")
    assert s.shell_ready?
  end
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/app_test.rb test/abort_test.rb` → 실패 출력에 `answer never appeared on screen`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-11/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/app_test.rb test/abort_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 11`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 12: 입력창과 단축키 설정

- 요구사항: REQ-TUI-4, REQ-TUI-5
- 먼저 끝나야 하는 작업: 11
- 파일: `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/editor.rb`, `lib/tlruby/tui/keybindings.rb`, `lib/tlruby/tui/history.rb`, `test/tui/editor_test.rb`, `test/tui/keybindings_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: `Editor`는 화면을 모르는 순수한 상태로 만들고 Pi의 동작 이름으로만 움직인다.
- 완료 조건: Pi의 keybindings.json을 그대로 읽고 같은 편집 결과가 나온다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_undoes_a_deleted_korean_word
  editor = Editor.new("안녕 세상")
  editor.perform("tui.editor.deleteWordBackward")
  editor.perform("tui.editor.undo")
  assert_equal "안녕 세상", editor.text, "undo did not restore the word"
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/editor_test.rb test/tui/keybindings_test.rb` → 실패 출력에 `undo did not restore the word`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-12/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/editor_test.rb test/tui/keybindings_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 12`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 13: Esc 순서와 입력 되찾기

- 요구사항: REQ-TUI-6, REQ-TUI-7
- 먼저 끝나야 하는 작업: 12
- 파일: `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/escape.rb`, `test/tui/esc_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: `Escape#next_action(state) -> Symbol` 하나가 순서를 정한다. 상태마다 하나의 동작만 고른다.
- 완료 조건: 여섯 상태에서 정한 동작 하나만 일어나고 지운 글을 되찾는다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_needs_two_presses_to_clear_a_draft
  escape = Escape.new(clock: FakeClock.new)
  assert_equal :hint_clear, escape.next_action(idle(draft: "글")), "one Esc cleared the draft"
  assert_equal :clear_draft, escape.next_action(idle(draft: "글"))
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/esc_test.rb` → 실패 출력에 `one Esc cleared the draft`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-13/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/esc_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 13`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 14: 글과 이미지 붙여넣기

- 요구사항: REQ-TUI-8, REQ-TUI-9
- 먼저 끝나야 하는 작업: 13
- 파일: `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/paste.rb`, `lib/tlruby/clipboard.rb`, `lib/tlruby/image_type.rb`, `test/tui/paste_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 붙여넣은 내용은 글자가 아니라 고유 번호로 연결해, 표식과 똑같이 친 글이 바뀌지 않게 한다. 클립보드 명령은 제한 시간을 두고 async로 돌린다.
- 완료 조건: 표식만 보이고 모델에는 전체 글과 실제 이미지가 간다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_typed_marker_is_not_a_paste
  editor = Editor.new
  editor.insert_paste("줄\n" * 11)
  editor.insert(" [paste #1 +11 lines]")
  assert_equal 1, editor.expanded.scan("[paste #1 +11 lines]").size, "typed text was replaced by the paste"
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/paste_test.rb` → 실패 출력에 `typed text was replaced by the paste`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-14/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/paste_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 14`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 15: 압축 스크롤백과 검색

- 요구사항: REQ-TUI-10, REQ-TUI-11
- 먼저 끝나야 하는 작업: 11
- 파일: `lib/tlruby/tui/transcript.rb`, `lib/tlruby/tui/scrollback.rb`, `lib/tlruby/tui/search.rb`, `test/tui/scrollback_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: `Scrollback#append(lines)`, `#window(top, height)`. 256줄씩 zlib으로 압축하고 최근에 본 묶음만 펼쳐 둔다. 너비가 바뀌면 세션 원본에서 다시 만든다.
- 완료 조건: 새 답변이 와도 보던 자리를 지키고 10만 줄에서 기준을 지킨다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_keeps_the_view_when_new_lines_arrive
  view = filled_scrollback(1_000).tap { |v| v.page_up(20) }
  before = view.visible
  view.append(["새 줄"])
  assert_equal before, view.visible, "view moved when new lines arrived"
  assert view.unseen?
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/scrollback_test.rb` → 실패 출력에 `view moved when new lines arrived`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-15/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/scrollback_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 15`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 16: 세션, 모델, 분기 선택 화면

- 요구사항: REQ-TUI-12
- 먼저 끝나야 하는 작업: 13
- 파일: `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/picker.rb`, `lib/tlruby/tui/commands.rb`, `test/tui/pickers_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 목록 화면 하나를 세션, 모델, 분기가 함께 쓴다.
- 완료 조건: 고른 세션, 모델, 분기로 바뀌고 깨진 파일이 목록을 막지 않는다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_lists_sessions_next_to_a_broken_one
  write_session("좋은 세션")
  File.write(session_path("broken"), "{")
  assert_includes session_picker.items.map(&:title), "좋은 세션", "broken session hid the others"
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/pickers_test.rb` → 실패 출력에 `broken session hid the others`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-16/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/pickers_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 16`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 17: 효과 엔진과 와인색 루비

- 요구사항: REQ-FX-1, REQ-FX-2, REQ-FX-3, REQ-FX-4
- 먼저 끝나야 하는 작업: 11
- 파일: `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/effects.rb`, `lib/tlruby/tui/gem_icon.rb`, `lib/tlruby/tui/motion.rb`, `test/tui/effects_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: `Effects#frame(state, at:)`는 시각만 받는 순수 함수다. `Motion`이 강도, 색 지원, SSH, 움직임 줄이기를 시작할 때 한 번 정한다. 다시 그릴 시각이 없으면 타이머를 만들지 않는다.
- 완료 조건: 쉴 때 다시 그리기가 0회이고, 끄면 정지 표시로 바뀐다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_does_not_redraw_while_idle
  app = app_with_fake_clock.tap(&:finish_turn)
  app.settle
  draws = app.draw_count
  app.advance(5.0)
  assert_equal draws, app.draw_count, "idle screen was redrawn"
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/effects_test.rb` → 실패 출력에 `idle screen was redrawn`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-17/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/effects_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 17`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 18: 고른 스트리밍과 터미널 진행 표시

- 요구사항: REQ-FX-5, REQ-FX-6
- 먼저 끝나야 하는 작업: 17
- 파일: `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/stream_pacer.rb`, `lib/tlruby/tui/terminal_status.rb`, `test/tui/effects_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: `StreamPacer#push(line, at:)`, `#take(at:)`. 8줄이나 120ms를 넘으면 한꺼번에 내보낸다.
- 완료 조건: 글이 빠지거나 순서가 바뀌지 않고 끝난 뒤 300ms 안에 모두 보인다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_catches_up_without_losing_lines
  pacer = StreamPacer.new
  lines = Array.new(50) { |i| "줄 #{i}" }
  lines.each { |line| pacer.push(line, at: 0.0) }
  assert_equal lines, pacer.take(at: 0.05), "lines were lost while catching up"
end
```

- [ ] **2. 실패 확인**: `bin/test test/tui/effects_test.rb` → 실패 출력에 `lines were lost while catching up`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-18/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/tui/effects_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 18`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 19: 문서와 1단계 마무리 확인

- 요구사항: REQ-DOC-1
- 먼저 끝나야 하는 작업: 10, 14, 15, 16, 18
- 파일: `lib/tlruby/cli.rb`, `README.md`, `NOTICE`, `LICENSE`, `tlruby.gemspec`, `script/record-demo`, `test/release_test.rb`
- 만들 것: 출처 고지, 설명서, 화면 녹화. 실제 모델로 작은 수정 작업을 한 번 하고, 실제 Happier에 Custom ACP로 등록해 본다. 두 가지는 그때 사용자에게 제공자, 키, Happier 설치를 묻는다.
- 완료 조건: 설치한 gem에 고지와 한계 설명이 있고 네 가지 완료 기준이 기록된다

- [ ] **1. 실패하는 시험 작성**

```ruby
def test_ships_the_required_notices
  notice = packaged_file("NOTICE")
  %w[pi ruby_llm acp-sdk].each { |name| assert_includes notice, name, "NOTICE is missing #{name}" }
end
```

- [ ] **2. 실패 확인**: `bin/test test/release_test.rb` → 실패 출력에 `NOTICE is missing`가 있어야 한다. 출력을 `handoff/evidence/tlruby-stage1-19/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bin/test test/release_test.rb`, `bin/check`, `script/proof 19`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

## 1단계 완료 기준

1. 가짜 LLM 시험과 가상 터미널 시험이 모두 통과한다.
2. 원본 Pi와 tlruby가 서로의 세션을 연다.
3. 실제 모델로 작은 수정 작업을 한 번 마친다. 비용이 들므로 사용자에게 먼저 묻는다.
4. 화면 녹화를 사용자가 보고 움직임을 확인한다.
5. 실제 Happier의 Custom ACP로 대화, 도구 실행, 중단을 확인한다.

### 작업 20: 큰 이미지를 Pi처럼 줄여서 보낸다

- 요구사항: REQ-IMG-1 (2026-12-25 추가)
- 순서: ratatui-rb 작업 7 다음, 작업 14(이미지 붙여넣기) 전
- 파일: `lib/tlruby/image.rb`, `lib/tlruby/tools/read.rb`, `test/image_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: `TLRuby::Image.prepare(bytes, mime_type)`이 `Ratatui::ImageData.fit`으로 줄이고 Pi와 같은 안내 문구를 만든다. read, 도구 결과, 첨부, 붙여넣기가 모두 이것을 쓴다. 이벤트 루프를 막지 않도록 스레드에서 돌린다.
- 완료 조건: 한도를 넘는 이미지는 줄여서, 한도 안의 이미지는 그대로 모델에 전달된다
- 먼저 실패할 시험의 문구: `image was sent at its original size`
- 검증: `bin/test test/image_test.rb`, `bin/check`, `bin/test test/e2e/print_mode_test.rb`, `script/proof 20`

### 작업 21: 시작 배너와 배경에 맞는 색

- 요구사항: REQ-LOGO-2 (2026-12-25 추가)
- 먼저 끝나야 하는 작업: 17
- 파일: `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/logo.rb`, `lib/tlruby/tui/gem_art.rb`, `test/tui/logo_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: `Logo`와 `GemArt`를 대화의 첫 항목으로 연결한다. 시작할 때 제한 시간을 두고 터미널 배경색을 묻고, 모르면 와인·장미색 안에서 양쪽 배경에 읽히는 색을 쓴다. 밝은 배경에서 내 메시지가 읽히게 한다.
- 완료 조건: 새 대화에 큰 루비가 나오고 빛이 지나가며, 배경색을 알면 와인색 계열만 쓴다
- 먼저 실패할 시험의 문구: `banner is missing`
- 검증: `bin/test test/tui/logo_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 21`

### 작업 22: 다른 도구의 지침 파일

- 요구사항: REQ-CTX-1 (2026-12-25 추가)
- 먼저 끝나야 하는 작업: 9
- 파일: `lib/tlruby/instructions.rb`, `lib/tlruby/system_prompt.rb`, `lib/tlruby/config.rb`, `lib/tlruby/cli/choice.rb`, `lib/tlruby/tui/app.rb`, `test/instructions_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: `Instructions`를 따로 떼어 확장한다. 프로젝트 밖의 비밀 파일을 가리키는 링크는 이름과 상관없이 읽지 않는다.
- 완료 조건: GEMINI.md와 비슷한 파일을 정한 순서로 읽고 읽은 파일을 화면에 보여 준다
- 먼저 실패할 시험의 문구: `GEMINI.md was not read`
- 검증: `bin/test test/instructions_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 22`

### 작업 23: 명령 목록과 퍼지 검색 창

- 요구사항: REQ-CMD-1, REQ-CMD-2, REQ-CMD-3, REQ-CMD-4, REQ-FUZZY-1 (2026-12-25 추가)
- 먼저 끝나야 하는 작업: 16
- 파일: `lib/tlruby/fuzzy.rb`, `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/commands.rb`, `lib/tlruby/tui/picker.rb`, `test/tui/commands_test.rb`, `test/tui/fuzzy_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 명령을 등록하는 곳 하나를 두고 내장 명령, 스킬, 템플릿, 나중의 mod가 같이 쓴다. 목록 화면은 작업 16의 것을 쓴다.
- 완료 조건: /로 명령을 고르고 Ctrl+R로 이전 입력을 띄엄띄엄 쳐서 찾는다. /usage와 /status가 쓴 양과 상태를 보여 주고 /rewind가 이전 메시지 입력으로 되돌린다
- 먼저 실패할 시험의 문구: `the command list did not open`
- 검증: `bin/test test/tui/commands_test.rb test/tui/fuzzy_test.rb test/tui/rewind_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 23`

### 작업 24: 스킬, 프롬프트 템플릿, 프로젝트 신뢰

- 요구사항: REQ-SKILL-3, REQ-SKILL-4, REQ-TRUST-1, REQ-SKILL-5, REQ-SKILL-6 (2026-12-25 추가)
- 먼저 끝나야 하는 작업: 23
- 파일: `lib/tlruby/skills.rb`, `lib/tlruby/prompt_templates.rb`, `lib/tlruby/project_trust.rb`, `lib/tlruby/resource_files.rb`, `lib/tlruby/cli/choice.rb`, `lib/tlruby/tui/app.rb`, `test/skills_test.rb`, `test/prompt_templates_test.rb`, `test/project_trust_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 신뢰를 묻는 창에는 실제로 읽을 폴더를 보여 준다. print와 JSON, ACP에서는 묻지 않고 쓰지 않는다.
- 완료 조건: Pi 형식의 스킬과 템플릿이 목록에 나오고, 프로젝트의 것은 신뢰한 뒤에만 쓴다
- 먼저 실패할 시험의 문구: `the skill was not offered`
- 검증: `bin/test test/skills_test.rb test/prompt_templates_test.rb test/project_trust_test.rb test/tui/skills_window_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 24`
- 2026-12-25 추가: 신뢰한 프로젝트의 .claude/skills는 저절로, ~/.claude/skills는 설정에서 켰을 때 인식한다. 더하는 파일: `lib/tlruby/config.rb`
- 2026-12-25 추가: /skills로 스킬을 보고, 파일을 그대로 둔 채 Claude Code처럼 네 상태로 바꾸고, tlruby 폴더의 것만 휴지통으로 지운다. 더하는 파일: `lib/tlruby/skill_manager.rb`, `lib/tlruby/tui/skills_window.rb`, `lib/tlruby/tui/builtin_commands.rb`, `lib/tlruby/tui/menus.rb`, `test/tui/skills_window_test.rb`

### 작업 25: 대화 요약과 이어 가기

- 요구사항: REQ-COMPACT-4, REQ-COMPACT-5 (2026-12-25 추가)
- 먼저 끝나야 하는 작업: 23
- 파일: `lib/tlruby/compaction.rb`, `lib/tlruby/agent/loop.rb`, `lib/tlruby/config.rb`, `lib/tlruby/tui/app.rb`, `test/compaction_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 요약해도 기준을 계속 넘으면 되풀이하지 않고 알린다. 요약 뒤에는 캐시 검사 기준을 새로 잡는다.
- 완료 조건: /compact와 자동 요약이 동작하고, 할 일이 남았으면 이어 간다
- 먼저 실패할 시험의 문구: `the conversation was not compacted`
- 검증: `bin/test test/compaction_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 25`

### 작업 26: 오류 기록과 멈춤 감지

- 요구사항: REQ-LOG-1, REQ-LOG-2 (2026-12-25 추가)
- 먼저 끝나야 하는 작업: 17
- 파일: `lib/tlruby/error_log.rb`, `lib/tlruby/kernel.rb`, `lib/tlruby/tui/app.rb`, `lib/tlruby/cli.rb`, `test/error_log_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 감시 스레드가 5초 넘게 멈춘 화면의 호출 경로를 남긴다. 키와 대화 내용은 기록하지 않는다.
- 완료 조건: 오류의 호출 경로가 파일에 남고 화면에는 이유와 위치가 영어로 나온다
- 먼저 실패할 시험의 문구: `the error was not written to the log`
- 검증: `bin/test test/error_log_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 26`

### 작업 27: 화면 자리와 효과의 교체 구조

- 요구사항: REQ-SLOT-1, REQ-SLOT-2, REQ-HOOK-1, REQ-HOOK-2 (2026-12-25 추가)
- 먼저 끝나야 하는 작업: 21, 23
- 파일: `lib/tlruby/plugin.rb`, `lib/tlruby/kernel.rb`, `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/slots.rb`, `lib/tlruby/tui/effects.rb`, `test/tui/slots_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 내장 입력창, 대화, 상태 줄, 효과도 같은 방법으로 등록한다. 교체한 것과 상관없이 Esc 중단과 Ctrl+C 두 번 종료가 동작한다. mod 파일 읽기는 2단계다.
- 완료 조건: 플러그인이 자리, 내장 화면, 효과, 루비를 바꾸고 내리면 원래대로 돌아온다
- 먼저 실패할 시험의 문구: `the slot was not drawn`
- 검증: `bin/test test/tui/slots_test.rb test/pi_hooks_test.rb test/tui/hooks_window_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 27`
- 2026-12-25 추가: 플러그인 훅이 Pi의 이벤트 이름과 값을 따른다. 더하는 파일: `lib/tlruby/hooks.rb`, `lib/tlruby/registrations.rb`, `lib/tlruby/agent/loop.rb`, `test/pi_hooks_test.rb`, `test/e2e/print_mode_test.rb` (연결 검증에서 함께 돌린다)
- 2026-12-25 추가: /hooks로 걸려 있는 훅과 정의한 곳, 최근 오류를 본다. 더하는 파일: `lib/tlruby/tui/hooks_window.rb`, `lib/tlruby/tui/builtin_commands.rb`, `lib/tlruby/tui/menus.rb`, `test/tui/hooks_window_test.rb`

### 작업 28: 셸 명령과 줄바꿈 잇기

- 요구사항: REQ-SH-1, REQ-SH-2 (2026-12-25 추가)
- 파일: `lib/tlruby/shell_line.rb`, `lib/tlruby/tui/unwrap.rb`, `lib/tlruby/tui/editor.rb`, `lib/tlruby/agent/loop.rb`, `lib/tlruby/config.rb`, `lib/tlruby/tui/app.rb`, `test/shell_line_test.rb`, `test/tui/unwrap_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 14의 붙여넣기 뒤에 연결한다. 결과는 실행 중인 턴이 끝난 뒤 대화에 합친다.
- 완료 조건: !로 시작한 입력이 셸에서 실행되고, 잘린 줄은 이어 붙으며, 입력창 색이 셸 상태를 보여 준다
- 먼저 실패할 시험의 문구: `the shell line was sent to the model`
- 검증: `bin/test test/shell_line_test.rb test/tui/unwrap_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 28`

### 작업 29: 마우스와 복사 버튼

- 요구사항: REQ-MOUSE-1, REQ-MOUSE-2 (2026-12-25 추가)
- 파일: `lib/tlruby/tui/mouse.rb`, `lib/tlruby/tui/selection.rb`, `lib/tlruby/tui/buttons.rb`, `lib/tlruby/tui/wheel.rb`, `lib/tlruby/tui/screen.rb`, `lib/tlruby/config.rb`, `lib/tlruby/tui/app.rb`, `test/tui/mouse_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 15의 스크롤백 위에 연결한다. ratatui-rb 0.4.0의 `terminal.enable_mouse`가 필요하다.
- 완료 조건: copy 버튼과 드래그 선택으로 복사하고 휠로 스크롤하며, 끝나면 터미널의 마우스가 원래대로 돌아온다
- 먼저 실패할 시험의 문구: `the copy button is missing`
- 검증: `bin/test test/tui/mouse_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 29`

### 작업 30: 모델 목록

- 요구사항: REQ-TUI-12 (2026-12-25 추가)
- 파일: `lib/tlruby/models.rb`, `lib/tlruby/models/model.rb`, `lib/tlruby/models/custom.rb`, `lib/tlruby/config.rb`, `lib/tlruby/cli.rb`, `lib/tlruby/cli/choice.rb`, `lib/tlruby/agent/loop.rb`, `tlruby.gemspec`, `test/models_test.rb`, `test/models_custom_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 16 앞에 한다. 목록에 없는 모델은 지금의 이름 규칙으로 생각 방식을 정한다.
- 완료 조건: 모델마다 문맥 크기, 출력 한도, 생각 수준, 가격을 알고 실행 중에 모델을 바꿀 수 있다
- 먼저 실패할 시험의 문구: `Models`
- 검증: `bin/test test/models_test.rb test/models_custom_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 30`

### 작업 31: 할 일 목록

- 요구사항: REQ-TODO-1, REQ-TODO-2, REQ-TODO-3 (2026-12-25 추가)
- 파일: `lib/tlruby/todo.rb`, `lib/tlruby/tools/todo.rb`, `lib/tlruby/agent/todo_guard.rb`, `lib/tlruby/agent/loop.rb`, `lib/tlruby/session/store.rb`, `lib/tlruby/config.rb`, `lib/tlruby/tui/app.rb`, `test/todo_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 25의 요약과 함께 연결한다. 프로젝트에 파일을 만들지 않는다.
- 완료 조건: 모델과 사용자가 목록을 관리하고, 할 일이 남으면 이어 가며, 진전이 없으면 멈춘다
- 먼저 실패할 시험의 문구: `the to-do list is missing`
- 검증: `bin/test test/todo_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 31`

### 작업 32: 세션을 지정해 다시 열기

- 요구사항: REQ-CLI-7 (2026-12-25 추가)
- 파일: `lib/tlruby/cli/args.rb`, `lib/tlruby/cli.rb`, `lib/tlruby/session/list.rb`, `lib/tlruby/tui/app.rb`, `test/cli_resume_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 16의 세션 목록과 함께 연결한다. 찾는 규칙은 --session과 같다.
- 완료 조건: --resume, -r, /resume에 id나 파일을 주면 그 세션이 열리고, 화면을 끝내면 다시 여는 명령이 보인다
- 먼저 실패할 시험의 문구: `--resume`
- 검증: `bin/test test/cli_resume_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 32`

### 작업 33: 재시도와 사용 한도

- 요구사항: REQ-LLM-4, REQ-LIMIT-1, REQ-LIMIT-2 (2026-12-25 추가)
- 파일: `lib/tlruby/llm/retry.rb`, `lib/tlruby/llm/limit.rb`, `lib/tlruby/llm/http.rb`, `lib/tlruby/agent/loop.rb`, `lib/tlruby/session/paused.rb`, `lib/tlruby/session/store.rb`, `lib/tlruby/config.rb`, `lib/tlruby/modes/print.rb`, `lib/tlruby/modes/json.rb`, `lib/tlruby/acp/agent.rb`, `lib/tlruby/tui/app.rb`, `test/llm/retry_test.rb`, `test/agent_limit_test.rb`, `test/session_paused_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 32 뒤, 작업 25 앞에 한다. 서버가 알려 준 대기 시간과 풀리는 시각이 오류와 함께 루프까지 전달되게 한다.
- 완료 조건: 일시적인 오류는 약 10분까지 다시 시도하고, 사용 한도는 풀리는 시각에 스스로 이어 가며, 닫았다 열면 확인받고 이어 간다
- 먼저 실패할 시험의 문구: `usage limit`
- 검증: `bin/test test/agent_limit_test.rb test/session_paused_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 33`

### 작업 34: Pi에서 가져오기와 Windows 단축키

- 요구사항: REQ-PI-1, REQ-PI-2, REQ-PI-3, REQ-TUI-13 (2026-12-25 추가)
- 파일: `lib/tlruby/pi_import.rb`, `lib/tlruby/config.rb`, `lib/tlruby/cli.rb`, `lib/tlruby/cli/args.rb`, `lib/tlruby/cli/first_run.rb`, `lib/tlruby/tui/menus.rb`, `lib/tlruby/tui/keybindings.rb`, `test/pi_import_test.rb`, `test/tui/keybindings_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 24 뒤에 한다. Pi 폴더를 여는 코드는 가져오기 한 곳에만 두고, Pi 폴더에 쓰는 코드는 두지 않는다.
- 완료 조건: 첫 실행이나 --import-pi로 Pi의 설정, 스킬, 세션, API 키를 골라 한 번 가져오고 그 뒤로는 Pi의 폴더를 읽지 않으며, Windows에서는 Pi의 Windows 키로 동작한다
- 먼저 실패할 시험의 문구: `nothing was imported from Pi`
- 검증: `bin/test test/pi_import_test.rb test/tui/keybindings_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 34`

### 작업 35: 프로파일

- 요구사항: REQ-PROFILE-1, REQ-PROFILE-2 (2026-12-25 추가)
- 파일: `lib/tlruby/profile.rb`, `lib/tlruby/config.rb`, `lib/tlruby/cli.rb`, `lib/tlruby/cli/args.rb`, `lib/tlruby/cli/first_run.rb`, `lib/tlruby/pi_import.rb`, `lib/tlruby/session/store.rb`, `lib/tlruby/session/list.rb`, `lib/tlruby/system_prompt.rb`, `lib/tlruby/instructions.rb`, `lib/tlruby/tui/status_line.rb`, `lib/tlruby/tui/builtin_commands.rb`, `lib/tlruby/tui/menus.rb`, `test/profile_test.rb`, `test/e2e/tui_test.rb`, `test/e2e/print_mode_test.rb`
- 만들 것: 작업 34의 가져오기를 함께 쓴다. ~/.tlruby/agent를 직접 적은 곳을 모두 프로파일의 폴더 하나로 모은다.
- 완료 조건: --profile이나 TLRUBY_PROFILE로 고른 프로파일의 설정과 세션만 쓰고, 새 프로파일은 빈 채로 만들거나 기본 프로파일이나 Pi에서 한 번 가져온다
- 먼저 실패할 시험의 문구: `the profile was not used`
- 검증: `bin/test test/profile_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb test/e2e/print_mode_test.rb`, `script/proof 35`

### 작업 36: 하단 상태 표시 (내장 mod)

- 요구사항: REQ-STATUS-1, REQ-STATUS-2 (2026-12-25 추가)
- 파일: `lib/tlruby/mods/status_area.rb`, `lib/tlruby/tui/status_line.rb`, `lib/tlruby/git_state.rb`, `lib/tlruby/usage.rb`, `lib/tlruby/llm/limit.rb`, `lib/tlruby/config.rb`, `lib/tlruby/tui/app.rb`, `test/mods/status_area_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 27 뒤에 한다. 내장 mod로 만들어 플러그인에 공개된 방법만 쓰고 App을 직접 부르지 않는다. 모자란 자리나 값은 작업 27의 구조에 더한다. git은 따로 돌리고 시간 제한을 둔다. 서브에이전트와 백그라운드 작업 줄은 3단계에서 같은 mod에 더한다.
- 완료 조건: 입력창 아래에 모델, 브랜치, 문맥 막대, 캐시, 비용, 한도를 보여 주는 내장 mod가 있고, 끄면 기본 한 줄로 돌아온다
- 먼저 실패할 시험의 문구: `the branch is missing from the status area`
- 검증: `bin/test test/mods/status_area_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 36`

### 작업 37: 세션 상세와 전체 기록

- 요구사항: REQ-TUI-14 (2026-12-25 추가)
- 파일: `lib/tlruby/tui/session_details.rb`, `lib/tlruby/tui/pickers.rb`, `lib/tlruby/tui/picker.rb`, `lib/tlruby/tui/menus.rb`, `lib/tlruby/session/list.rb`, `lib/tlruby/tui/conversation.rb`, `test/tui/session_details_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 35 뒤에 한다. 전체 기록은 작업 15의 스크롤백과 검색을 그대로 쓰고 지금 대화의 것과 섞이지 않게 따로 둔다.
- 완료 조건: /resume 목록에서 세션을 펼쳐 정보와 마지막 대화를 보고, 전체 기록을 스크롤하고 검색한 뒤 열지 정한다
- 먼저 실패할 시험의 문구: `the session's details were not shown`
- 검증: `bin/test test/tui/session_details_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 37`

### 작업 38: 밝은, 어두운, 시스템 테마

- 요구사항: REQ-THEME-1, REQ-THEME-2 (2026-12-25 추가)
- 파일: `lib/tlruby/tui/theme.rb`, `lib/tlruby/tui/background_query.rb`, `lib/tlruby/tui/screen.rb`, `lib/tlruby/tui/transcript.rb`, `lib/tlruby/tui/effects.rb`, `lib/tlruby/tui/markdown.rb`, `lib/tlruby/tui/app.rb`, `lib/tlruby/config.rb`, `lib/tlruby/cli/args.rb`, `test/tui/theme_test.rb`, `test/e2e/tui_test.rb`
- 만들 것: 작업 36 뒤, 작업 19 앞에 한다. 화면 파일마다 흩어진 색을 이름 붙은 색 한 벌로 모으고 mod도 그 이름으로 색을 쓴다. 어두운 테마의 색은 지금 보이는 것을 그대로 둔다.
- 완료 조건: theme 설정과 --use-theme으로 system, light, dark를 고르고, system은 쓰는 도중의 변화도 따라가며, 모든 색이 함께 바뀐다
- 먼저 실패할 시험의 문구: `the theme did not follow the terminal`
- 검증: `bin/test test/tui/theme_test.rb`, `bin/check`, `bin/test test/e2e/tui_test.rb`, `script/proof 38`
- 함께: /theme로 화면을 보면서 테마를 골라 저장하고 Esc로 되돌린다. 더하는 파일: `lib/tlruby/tui/builtin_commands.rb`, `lib/tlruby/tui/menus.rb`, `lib/tlruby/settings_edit.rb`

### Task 39: 대화 내보내기

- 요구사항: REQ-EXPORT-1 (2026-12-26 추가)
- /export와 --export가 지금 갈래를 HTML이나 JSONL 파일로 내 컴퓨터에만 저장한다
- 아는 키를 가리고, HTML은 대화 내용을 실행하지 않으며, 있는 파일을 덮어쓰지 않는다
- 파일: `lib/tlruby/session/export.rb`, `lib/tlruby/session/export/page.rb`, `lib/tlruby/tui/builtin_commands.rb`, `lib/tlruby/tui/menus.rb`, `lib/tlruby/cli/args.rb`, `lib/tlruby/cli.rb`, `docs/guide/sessions.md`, `docs/guide/usage.md`, `test/export_test.rb`, `test/e2e/export_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 39`로 끝낸다.

### Task 40: 일하는 방식과 도중의 메시지

- 요구사항: REQ-PROMPT-1, REQ-STEER-1, REQ-STEER-2 (2026-12-26 추가)
- 기본 시스템 프롬프트가 일하는 방식을 알려 준다
- 일하는 도중의 메시지를 할 일에 넣고 이어 가며, 멈춤과 방향 바꿈을 따른다
- 쌓인 메시지가 다음 요청에 순서대로 모두 들어간다
- 파일: `lib/tlruby/system_prompt.rb`, `lib/tlruby/system_prompt/working.rb`, `lib/tlruby/todo.rb`, `lib/tlruby/tools/todo.rb`, `lib/tlruby/agent/todo_guard.rb`, `lib/tlruby/agent/loop.rb`, `lib/tlruby/tui/todos.rb`, `lib/tlruby/tui/todo_panel.rb`, `test/system_prompt_test.rb`, `test/steering_test.rb`, `test/e2e/steering_test.rb`, `test/e2e/print_mode_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 40`으로 끝낸다.

### Task 41: 빌트인 스킬

- 요구사항: REQ-SKILL-7 (2026-12-26 추가)
- /review, /init, /commit이 들어 있고 부를 때만 프롬프트에 들어간다
- 사용자의 같은 이름 스킬이 먼저이고 /skills에서 끌 수 있다
- 파일: `lib/tlruby/skills/review/SKILL.md`, `lib/tlruby/skills/init/SKILL.md`, `lib/tlruby/skills/commit/SKILL.md`, `lib/tlruby/skills.rb`, `lib/tlruby/resource_files.rb`, `lib/tlruby/skill_manager.rb`, `lib/tlruby/tui/skills_window.rb`, `tlruby.gemspec`, `NOTICE`, `docs/guide/instructions-and-skills.md`, `test/builtin_skills_test.rb`, `test/e2e/builtin_skills_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 41`로 끝낸다.

### Task 42: diff 표시

- 요구사항: REQ-TUI-15 (2026-12-26 추가)
- edit과 write의 결과가 줄 번호와 색이 있는 diff로 보인다
- 명령 출력과 답 안의 diff에 색이 있다
- 색이 없는 터미널, 좁은 창, 다시 연 대화에서도 읽힌다
- 파일: `lib/tlruby/tui/diff_view.rb`, `lib/tlruby/tui/transcript.rb`, `lib/tlruby/tui/markdown.rb`, `lib/tlruby/tui/theme.rb`, `lib/tlruby/tools/line_diff.rb`, `lib/tlruby/tools/edit_diff.rb`, `lib/tlruby/tools/write.rb`, `lib/tlruby/session/export/page.rb`, `sig/tlruby/tui/diff_view.rbs`, `docs/guide/screen.md`, `test/tui/diff_view_test.rb`, `test/e2e/diff_view_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 42`로 끝낸다.

### Task 43: 명령 이름

- 요구사항: REQ-SKILL-8, REQ-TUI-16 (2026-12-26 추가)
- 고른 명령과 스킬의 전체 설명, 종류, 파일이 함께 나온다
- 더한 파일: `lib/tlruby/tui/picker.rb`, `lib/tlruby/tui/builtin_commands.rb`, `lib/tlruby/tui/skills_window.rb`, `test/tui/explanations_test.rb`
- 겹친 이름은 정한 순서로 하나가 갖고 /skill:이름과 /prompt:이름은 늘 된다
- 겹친 것은 목록에 긴 이름과 출처가 함께 나온다
- 파일: `lib/tlruby/prompt_templates.rb`, `lib/tlruby/skills.rb`, `lib/tlruby/cli/resources.rb`, `lib/tlruby/tui/commands.rb`, `lib/tlruby/tui/skills_screen.rb`, `lib/tlruby/tui/completion.rb`, `docs/guide/instructions-and-skills.md`, `test/command_names_test.rb`, `test/e2e/command_names_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 43`으로 끝낸다.

### Task 44: npm 설치

- 요구사항: REQ-DIST-1 (2026-12-26 추가)
- npx와 npm으로 설치한 tlruby가 설치된 Ruby 3.3 이상으로 실행된다
- 맞는 Ruby가 없으면 설치 방법을 알려 준다
- 파일: `npm/package.json`, `npm/bin/tlruby.js`, `npm/README.md`, `script/npm_package`, `docs/guide/install.md`, `README.md`, `test/npm_package_test.rb`, `test/e2e/npm_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 44`로 끝낸다. 올리는 것은 사용자가 그때마다 정한다.

### Task 45: 팝업

- 요구사항: REQ-TUI-17 (2026-12-26 추가)
- 자세한 내용과 확인 질문이 가운데 팝업으로 열린다
- 팝업에서 스크롤과 검색이 되고 닫으면 보던 자리로 돌아간다
- 파일: `lib/tlruby/tui/popup.rb`, `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/session_details.rb`, `lib/tlruby/tui/skills_window.rb`, `lib/tlruby/tui/hooks_window.rb`, `lib/tlruby/tui/menus.rb`, `lib/tlruby/tui/builtin_commands.rb`, `lib/tlruby/tui/skills_screen.rb`, `sig/tlruby/tui/popup.rbs`, `docs/guide/screen.md`, `test/tui/popup_test.rb`, `test/e2e/popup_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 45`로 끝낸다.

### Task 46: 세션 검색

- 요구사항: REQ-SESSION-6 (2026-12-26 추가)
- 대화 내용, 폴더, ID로 세션을 찾는다
- 따옴표로 묶은 구절을 그대로 찾는다
- 파일: `lib/tlruby/session/search.rb`, `lib/tlruby/session/list.rb`, `lib/tlruby/tui/session_details.rb`, `sig/tlruby/session/search.rbs`, `docs/guide/sessions.md`, `test/session_search_test.rb`, `test/e2e/session_search_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 46`로 끝낸다.

### Task 47: GitHub 배포

- 요구사항: REQ-DIST-2 (2026-12-26 추가)
- main과 풀 리퀘스트에서 시험이 돈다
- 버전 태그에서 시험을 통과하면 gem과 npm 꾸러미가 릴리스에 붙는다
- 릴리스 주소로 npx가 된다
- 파일: `.github/workflows/ci.yml`, `.github/workflows/release.yml`, `script/release_files`, `README.md`, `docs/guide/install.md`, `npm/README.md`, `npm/package.json`, `tlruby.gemspec`, `test/release_test.rb`, `test/e2e/release_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 47`로 끝낸다. 태그는 사용자가 올린다.

### Task 48: 배너 끄기

- 요구사항: REQ-CLI-8 (2026-12-26 추가)
- --no-banner면 배너와 그 움직임이 없다
- 옵션이 없으면 지금과 같다
- 파일: `lib/tlruby/cli/args.rb`, `lib/tlruby/cli.rb`, `lib/tlruby/tui/app.rb`, `lib/tlruby/tui/effect_slots.rb`, `lib/tlruby/tui/transcript.rb`, `docs/guide/usage.md`, `docs/guide/screen.md`, `test/tui/no_banner_test.rb`, `test/cli/args_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 48`로 끝낸다.

### Task 49: 맨 아래로

- 요구사항: REQ-TUI-18 (2026-12-26 추가)
- 위로 올라가 있으면 맨 아래로 가는 표시가 늘 나온다
- 누르거나 키로 맨 아래로 간다
- 파일: `lib/tlruby/tui/conversation.rb`, `lib/tlruby/tui/scrollback.rb`, `lib/tlruby/tui/mouse.rb`, `lib/tlruby/tui/menus.rb`, `lib/tlruby/tui/keybindings.rb`, `docs/guide/screen.md`, `test/tui/to_bottom_test.rb`, `test/tui/scrollback_test.rb`
- 실패하는 시험을 먼저 쓰고 `script/proof 49`로 끝낸다.

## 정식 등록에 대하여

14~16, 18, 19, 23~49번은 기능을 만든 뒤에 정식으로 등록했다(2026-12-26). 만들기 전에 실패한 시험은 그때 돌려 `handoff/evidence/<작업>/red.txt`에 남겼고, 등록할 때의 준비 확인은 그 기록이 있는지를 본다. 기능이 이미 있으므로 같은 시험을 다시 실패시키지는 않았다. 그 밖의 네 가지 검증은 완성된 코드에서 실제로 돌린다.
