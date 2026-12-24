# tlruby 1단계: 매일 쓰는 기본 에이전트 스펙

- 원장: `docs/requirements/2026-12-24-tlruby-stage1.ledger.json` (이 문서와 다르면 원장이 맞다)
- 결정: `docs/interviews/2026-12-24-tlruby-design.md`
- 요구사항 59개

## REQ-KERNEL-1 플러그인이 도구, 훅, 서비스를 등록한다

- 상황: 커널이 비어 있다
- 동작: 도구와 훅을 등록하는 플러그인을 적재한다
- 결과: 등록한 도구가 목록에 나오고 훅이 불린다
- 입력: 이름이 빈 플러그인, 같은 이름의 도구 두 개, 없는 서비스를 inject (`test/kernel_test.rb`)
- 순서: 서로 의존하는 플러그인 두 개는 거부 (`test/kernel_test.rb`)
- 의존 실패: apply 도중 예외가 나면 이미 등록한 것도 되돌림 (`test/kernel_test.rb`)
- 관찰: 실패한 플러그인 이름과 원인을 알림 (`test/kernel_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-KERNEL-2 플러그인을 내리면 등록한 것이 모두 사라진다

- 상황: 플러그인이 도구와 훅을 등록했다
- 동작: 플러그인을 내린다
- 결과: 그 도구와 훅이 사라지고 다른 플러그인의 등록은 남는다
- 순서: 두 번 내림, 의존하는 플러그인이 남은 상태에서 내림, 내린 뒤 다시 적재 (`test/kernel_test.rb`)
- 의존 실패: 해제 콜백 하나가 예외를 내도 나머지를 해제 (`test/kernel_test.rb`)
- 관찰: 해제 실패를 기록하고 알림 (`test/kernel_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 입력(내릴 대상이 이름 하나뿐이라 입력 종류가 없다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-KERNEL-3 내장 기능도 같은 플러그인 API로 등록된다

- 상황: 기본 설정이다
- 동작: tlruby를 시작한다
- 결과: 도구 7개, LLM 연결, 세션이 모두 커널의 플러그인 목록에 있다
- 비용: 시작부터 첫 요청까지 500ms 이하 (`test/kernel_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 입력(받는 입력이 없는 구조 조건이다), 순서(시작할 때 한 번만 일어난다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-LOOP-1 도구 호출이 끝날 때까지 턴을 반복한다

- 상황: 모델이 도구 호출을 돌려준다
- 동작: 사용자가 프롬프트를 보낸다
- 결과: 도구 결과를 붙여 다시 요청하고, 도구 호출이 없는 응답에서 멈춘다
- 입력: 도구 호출이 없는 응답, 도구 호출 세 개, 없는 도구 이름, 스키마에 맞지 않는 인자 (`test/agent_loop_test.rb`)
- 순서: 실행 중에 들어온 steer 메시지, 끝난 뒤 처리할 follow-up 메시지 (`test/agent_loop_test.rb`)
- 의존 실패: 응답이 중간에 끊김 (`test/agent_loop_test.rb`)
- 신뢰 경계: 모델이 보낸 인자가 객체가 아님 (`test/agent_loop_test.rb`)
- 비용: 200턴 실행에서 메모리가 대화 크기에 비례 (`test/agent_loop_test.rb`)
- 관찰: Pi와 같은 순서의 이벤트 (`test/agent_loop_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)

## REQ-LOOP-2 턴마다 계속 여부와 이유를 기록한다

- 상황: 에이전트가 실행 중이다
- 동작: 턴이 끝난다
- 결과: 계속, 완료, 막힘, 상한 도달, 취소 중 하나와 이유가 세션의 custom 항목에 남는다
- 입력: 다섯 판정 각각 (`test/loop_controller_test.rb`)
- 순서: 취소와 완료가 동시에 일어나면 취소로 기록 (`test/loop_controller_test.rb`)
- 의존 실패: 기록에 실패하면 완료로 처리하지 않음 (`test/loop_controller_test.rb`)
- 관찰: 판정과 이유가 세션 파일에 있음 (`test/loop_controller_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-LOOP-3 취소하면 스트림과 도구가 곧바로 멈춘다

- 상황: 응답을 받거나 bash가 실행 중이다
- 동작: 사용자가 취소한다
- 결과: 100ms 안에 멈추고 받은 내용은 남으며 자식 프로세스 그룹이 종료된다
- 순서: 취소를 두 번 누름, 도구 호출 인자를 받는 중, 도구 네 개가 동시에 실행 중 (`test/abort_test.rb`)
- 의존 실패: SIGTERM을 무시하는 자식 프로세스 (`test/abort_test.rb`)
- 비용: 취소까지 100ms 이하 (`test/abort_test.rb`)
- 관찰: stopReason이 aborted인 메시지 (`test/abort_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 입력(취소 동작은 인자를 받지 않아 입력 종류가 없다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-LOOP-4 여러 도구를 동시에 실행하고 순서를 지킨다

- 상황: 모델이 읽기 도구 네 개를 한 번에 부른다
- 동작: 도구를 실행한다
- 결과: 동시에 실행되고 결과는 모델이 부른 순서로 붙으며, 같은 파일의 수정은 하나씩 처리된다
- 입력: 도구 하나, 도구 네 개 (`test/agent_loop_test.rb`)
- 순서: 같은 파일을 두 번 edit, 먼저 끝난 도구가 나중 순서 (`test/agent_loop_test.rb`)
- 의존 실패: 하나가 실패해도 나머지 결과는 전달 (`test/agent_loop_test.rb`)
- 비용: 200ms 도구 네 개가 400ms 안에 끝남 (`test/agent_loop_test.rb`)
- 관찰: 도구마다 시작과 끝 이벤트 (`test/agent_loop_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-LOOP-5 상한과 반복을 감지해 멈춘다

- 상황: 토큰 또는 시간 상한이 설정되어 있다
- 동작: 상한을 넘거나 같은 도구 호출과 결과가 연속으로 반복된다
- 결과: 상한 도달 판정으로 멈추고 이유를 보여 준다
- 입력: 상한 0, 상한 미설정, 음수 상한 (`test/loop_controller_test.rb`)
- 순서: 같은 호출이라도 결과가 달라지면 반복이 아님 (`test/loop_controller_test.rb`)
- 관찰: 사용량과 상한을 함께 표시 (`test/loop_controller_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-PIPE-1 도구 실행 앞뒤에 끼어들 수 있다

- 상황: before_tool 훅이 등록되어 있다
- 동작: 모델이 도구를 부른다
- 결과: 검사, 실행, 결과 가공 순서로 진행되고 거부되면 이유가 모델에 전달된다
- 입력: 허용, 거부, 질문, 인자를 바꾸는 훅 (`test/tool_pipeline_test.rb`)
- 순서: 훅 두 개 중 하나가 거부 (`test/tool_pipeline_test.rb`)
- 의존 실패: 훅에서 예외가 나면 실행하지 않음 (`test/tool_pipeline_test.rb`)
- 신뢰 경계: 물을 화면이 없을 때 질문은 거부 (`test/tool_pipeline_test.rb`)
- 관찰: 거부 이유가 도구 결과에 있음 (`test/tool_pipeline_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-PIPE-2 도구 호출을 실행 전에 기록한다

- 상황: 모델이 write를 불렀다
- 동작: 실행 직전에 프로세스가 강제 종료된다
- 결과: 다시 열면 그 호출이 결과 없는 상태로 보이고 자동으로 다시 실행되지 않는다
- 순서: 실행 전 종료, 실행 후 결과 기록 전 종료 (`test/durability_test.rb`)
- 의존 실패: 디스크가 가득 차 기록에 실패하면 실행하지 않음 (`test/durability_test.rb`)
- 비용: 기록 한 번이 5ms 이하 (`test/durability_test.rb`)
- 관찰: 끝나지 않은 호출이라는 표시 (`test/durability_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/durability_test.rb`)
- 해당 없음: 입력(기록 시점에 대한 조건이라 입력 종류가 없다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-LLM-1 Anthropic Messages로 대화한다

- 상황: Anthropic Messages 형식의 서버와 API 키가 있다
- 동작: 글, 생각, 도구 호출이 섞인 응답을 스트리밍으로 받는다
- 결과: Pi와 같은 이벤트와 메시지가 만들어지고 다음 요청에 필요한 서명과 호출 id가 보존된다
- 입력: 글만 있는 응답, 도구 인자가 여러 조각으로 옴, 이미지가 든 입력, 빈 응답 (`test/llm/anthropic_test.rb`)
- 순서: 결과가 없는 도구 호출이 대화에 남아 있음 (`test/llm/anthropic_test.rb`)
- 의존 실패: 스트림이 중간에 끊김, HTTP 401, 스트림 안의 오류 이벤트 (`test/llm/anthropic_test.rb`)
- 신뢰 경계: 깨진 JSON 조각, 조각 경계에서 잘린 한글 (`test/llm/anthropic_test.rb`)
- 비용: 조각 2만 개 처리가 1초 이하 (`test/llm/anthropic_test.rb`)
- 관찰: 서버가 보낸 오류 문구를 보여 줌 (`test/llm/anthropic_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)

## REQ-LLM-2 OpenAI Chat Completions로 대화한다

- 상황: OpenAI Chat Completions 형식의 서버와 API 키가 있다
- 동작: 글, 생각, 도구 호출이 섞인 응답을 스트리밍으로 받는다
- 결과: Pi와 같은 이벤트와 메시지가 만들어지고 다음 요청에 필요한 서명과 호출 id가 보존된다
- 입력: 글만 있는 응답, 도구 인자가 여러 조각으로 옴, 이미지가 든 입력, 빈 응답 (`test/llm/openai_completions_test.rb`)
- 순서: 결과가 없는 도구 호출이 대화에 남아 있음 (`test/llm/openai_completions_test.rb`)
- 의존 실패: 스트림이 중간에 끊김, HTTP 401, 스트림 안의 오류 이벤트 (`test/llm/openai_completions_test.rb`)
- 신뢰 경계: 깨진 JSON 조각, 조각 경계에서 잘린 한글 (`test/llm/openai_completions_test.rb`)
- 비용: 조각 2만 개 처리가 1초 이하 (`test/llm/openai_completions_test.rb`)
- 관찰: 서버가 보낸 오류 문구를 보여 줌 (`test/llm/openai_completions_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)

## REQ-LLM-3 OpenAI Responses로 대화한다

- 상황: OpenAI Responses 형식의 서버와 API 키가 있다
- 동작: 글, 생각, 도구 호출이 섞인 응답을 스트리밍으로 받는다
- 결과: Pi와 같은 이벤트와 메시지가 만들어지고 다음 요청에 필요한 서명과 호출 id가 보존된다
- 입력: 글만 있는 응답, 도구 인자가 여러 조각으로 옴, 이미지가 든 입력, 빈 응답 (`test/llm/openai_responses_test.rb`)
- 순서: 결과가 없는 도구 호출이 대화에 남아 있음 (`test/llm/openai_responses_test.rb`)
- 의존 실패: 스트림이 중간에 끊김, HTTP 401, 스트림 안의 오류 이벤트 (`test/llm/openai_responses_test.rb`)
- 신뢰 경계: 깨진 JSON 조각, 조각 경계에서 잘린 한글 (`test/llm/openai_responses_test.rb`)
- 비용: 조각 2만 개 처리가 1초 이하 (`test/llm/openai_responses_test.rb`)
- 관찰: 서버가 보낸 오류 문구를 보여 줌 (`test/llm/openai_responses_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)

## REQ-LLM-4 일시적인 오류는 기다렸다 다시 시도한다

- 상황: 서버가 429나 5xx를 돌려준다
- 동작: 요청을 보낸다
- 결과: Pi와 같은 기준으로 다시 시도하고, 고칠 수 없는 오류는 바로 알린다
- 입력: 429와 Retry-After, 503, 400, 문맥 초과 오류 (`test/llm/retry_test.rb`)
- 순서: 기다리는 중에 취소, 내용을 이미 받은 뒤 끊김 (`test/llm/retry_test.rb`)
- 의존 실패: 연결 거부, 응답 없는 서버 (`test/llm/retry_test.rb`)
- 신뢰 경계: 아주 큰 Retry-After 값 (`test/llm/retry_test.rb`)
- 비용: 최대 시도 횟수를 넘지 않음 (`test/llm/retry_test.rb`)
- 관찰: 재시도 횟수와 남은 시간을 표시 (`test/llm/retry_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)

## REQ-LLM-5 연결을 열어 두고 다시 쓴다

- 상황: 같은 서버에 요청을 보냈다
- 동작: 이어서 다음 요청을 보낸다
- 결과: 같은 연결을 쓰고, 끊겼으면 새로 연결해 한 번만 보낸다
- 순서: 쉬는 동안 서버가 연결을 닫음, 취소한 연결은 다시 쓰지 않음 (`test/llm/http_test.rb`)
- 의존 실패: TLS 인증서 오류는 숨기지 않음 (`test/llm/http_test.rb`)
- 비용: 두 번째 요청에 새 TLS 연결이 없음 (`test/llm/http_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 입력(연결 관리 조건이라 사용자 입력이 없다), 신뢰 경계(기존 TLS 검증을 그대로 쓰고 새 경계를 만들지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-LLM-6 실제 사용량으로 토큰을 센다

- 상황: 응답에 사용량이 들어 있다
- 동작: 턴이 끝난다
- 결과: 입력, 출력, 캐시 토큰이 합산되고, 사용량이 없을 때만 한중일 문자를 따로 센 추정치를 쓴다
- 입력: 사용량이 없는 응답, 한글만 있는 글, 영어만 있는 글 (`test/usage_test.rb`)
- 관찰: 추정치에는 추정 표시 (`test/usage_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 순서(턴마다 더하는 단순 합산이다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(서버 응답은 LLM 연결 요구사항에서 검사한다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-LLM-7 시스템 프롬프트와 도구 목록이 세션 중에 바뀌지 않는다

- 상황: 세션이 진행 중이다
- 동작: 여러 턴 동안 요청을 보낸다
- 결과: 모든 요청의 앞부분이 바이트까지 같고, 캐시가 깨지면 화면에 알린다
- 순서: 날짜가 바뀐 뒤의 요청, 모델을 바꾼 뒤의 첫 요청 (`test/cache_stability_test.rb`)
- 비용: 두 번째 요청부터 앞부분 재사용 (`test/cache_stability_test.rb`)
- 관찰: 캐시가 깨진 이유를 표시 (`test/cache_stability_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 입력(요청 모양에 대한 조건이라 입력 종류가 없다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-TOOL-1 read가 파일과 이미지를 읽는다

- 상황: 프로젝트에 파일이 있다
- 동작: read에 path와 offset, limit을 준다
- 결과: Pi와 같은 형식의 내용이 나오고 2,000줄이나 50KB를 넘으면 이어 읽을 offset을 알려 준다
- 입력: 빈 파일, 2,001줄 파일, PNG 이미지, 범위를 넘은 offset (`test/tools/read_test.rb`)
- 의존 실패: 없는 파일, 읽기 권한이 없는 파일 (`test/tools/read_test.rb`)
- 신뢰 경계: UTF-8이 아닌 파일 (`test/tools/read_test.rb`)
- 비용: 1GB 파일을 통째로 메모리에 올리지 않음 (`test/tools/read_test.rb`)
- 관찰: 잘렸다는 안내 문구 (`test/tools/read_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 순서(호출 하나로 끝나고 이어지는 상태가 없다)

## REQ-TOOL-2 bash가 명령을 실행하고 출력을 돌려준다

- 상황: 작업 폴더가 있다
- 동작: bash에 command와 timeout을 준다
- 결과: 출력과 종료 코드가 나오고, 넘치는 출력은 끝부분만 전달하며 전체는 임시 파일에 남는다
- 입력: 출력이 없는 명령, 0이 아닌 종료 코드, timeout 1초 (`test/tools/bash_test.rb`)
- 순서: 취소하면 자식 프로세스 그룹까지 종료 (`test/tools/bash_test.rb`)
- 의존 실패: 임시 파일을 만들 수 없음 (`test/tools/bash_test.rb`)
- 신뢰 경계: 제어 문자가 섞인 출력 (`test/tools/bash_test.rb`)
- 비용: 100MB 출력에도 메모리는 일정 (`test/tools/bash_test.rb`)
- 관찰: 실행 중 출력이 실시간으로 보임 (`test/tools/bash_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)

## REQ-TOOL-3 edit이 정확히 한 곳을 바꾼다

- 상황: 파일에 바꿀 글이 있다
- 동작: edit에 path와 edits를 준다
- 결과: Pi와 같은 규칙으로 바꾸고 변경 비교를 보여 준다
- 입력: 찾는 글이 없음, 두 곳에서 발견, 서로 겹치는 수정, CRLF 파일 (`test/tools/edit_test.rb`)
- 순서: 여러 수정 중 하나가 실패하면 파일을 그대로 둠 (`test/tools/edit_test.rb`)
- 의존 실패: 쓰기 권한 없음 (`test/tools/edit_test.rb`)
- 신뢰 경계: 문자열로 잘못 온 edits (`test/tools/edit_test.rb`)
- 관찰: 실패 이유와 고칠 방법 (`test/tools/edit_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-TOOL-4 write가 파일을 만든다

- 상황: 작업 폴더가 있다
- 동작: write에 path와 content를 준다
- 결과: 필요한 폴더를 만들고 파일을 쓴다
- 입력: 빈 내용, 없는 상위 폴더, 폴더인 경로 (`test/tools/write_test.rb`)
- 순서: 쓰는 도중 중단돼도 기존 파일이 깨지지 않음 (`test/tools/write_test.rb`)
- 의존 실패: 디스크 가득 참 (`test/tools/write_test.rb`)
- 신뢰 경계: 물결표로 시작하는 경로 (`test/tools/write_test.rb`)
- 관찰: 쓴 바이트 수 (`test/tools/write_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-TOOL-5 grep, find, ls가 Pi와 같은 결과를 낸다

- 상황: gitignore가 있는 프로젝트가 있다
- 동작: 세 도구를 각각 부른다
- 결과: 무시된 파일을 빼고 결과를 내며 개수 상한을 넘으면 알려 준다
- 입력: 결과 없음, 잘못된 정규식, 상한을 넘는 결과, 빈 폴더 (`test/tools/search_test.rb`)
- 의존 실패: rg나 fd가 설치되어 있지 않음 (`test/tools/search_test.rb`)
- 신뢰 경계: 하이픈으로 시작하는 검색어 (`test/tools/search_test.rb`)
- 비용: 파일 1만 개에서 2초 이하 (`test/tools/search_test.rb`)
- 관찰: 상한에 걸렸다는 안내 (`test/tools/search_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 순서(호출 하나로 끝나고 이어지는 상태가 없다)

## REQ-SESSION-1 세션을 Pi v3 형식으로 저장하고 다시 연다

- 상황: 대화를 마쳤다
- 동작: 세션을 다시 연다
- 결과: 대화가 그대로 이어지고, 원본 Pi와 tlruby가 서로의 파일을 연다
- 입력: 빈 세션, 이미지가 든 메시지, 모르는 종류의 항목, v1과 v2 파일 (`test/session_test.rb`)
- 순서: 분기가 있는 대화 (`test/session_test.rb`)
- 의존 실패: 읽기 전용 폴더 (`test/session_test.rb`)
- 신뢰 경계: JSON이 아닌 줄 (`test/session_test.rb`)
- 비용: 1만 항목 세션을 1초 안에 엶 (`test/session_test.rb`)
- 관찰: 저장하지 못하면 화면에 알림 (`test/session_test.rb`)
- 실제 경로: 원본 Pi 1.11.0과 실제 exe/tlruby, 임시 HOME (`test/e2e/session_interop_test.rb`)

## REQ-SESSION-2 원본 Pi의 데이터를 건드리지 않는다

- 상황: ~/.pi/agent가 있다
- 동작: tlruby를 여러 모드로 실행한다
- 결과: ~/.pi/agent는 바이트까지 그대로이고 모든 데이터는 ~/.tlruby에 있다
- 순서: pi라는 이름의 링크로 실행 (`test/e2e/print_mode_test.rb`)
- 신뢰 경계: PI_CODING_AGENT_DIR 환경 변수가 설정됨 (`test/e2e/print_mode_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 입력(경로가 고정된 조건이라 입력 종류가 없다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-SESSION-3 강제 종료 뒤에도 세션이 열린다

- 상황: 세션을 쓰는 중이다
- 동작: 프로세스가 강제 종료된다
- 결과: 마지막에 잘린 줄만 버리고 나머지 대화가 열린다
- 입력: 마지막 줄이 반만 쓰임, 빈 파일 (`test/durability_test.rb`)
- 순서: 수백 턴 중 임의 시점에 종료, 종료와 재개를 반복 (`test/durability_test.rb`)
- 의존 실패: 쓰기 중 디스크 가득 참 (`test/durability_test.rb`)
- 비용: 300턴 시험이 60초 이하 (`test/durability_test.rb`)
- 관찰: 버린 줄이 있다고 알림 (`test/durability_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/durability_test.rb`)
- 해당 없음: 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-SESSION-4 같은 세션을 두 곳에서 동시에 쓰지 못한다 (사용자 확인 필요)

- 상황: 한 터미널에서 세션이 열려 있다
- 동작: 다른 터미널에서 같은 세션을 연다
- 결과: 두 번째 실행은 사용 중이라고 알리고 파일을 바꾸지 않는다
- 순서: 동시에 두 프로세스가 시작, 먼저 연 프로세스가 강제 종료된 뒤 다시 엶 (`test/session_test.rb`)
- 의존 실패: 잠금을 지원하지 않는 파일 시스템 (`test/session_test.rb`)
- 관찰: 사용 중인 프로세스 번호를 표시 (`test/session_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 입력(세션 하나에 대한 조건이라 입력 종류가 없다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-SESSION-5 세션과 설정 파일은 본인만 읽을 수 있다 (사용자 확인 필요)

- 상황: umask가 022인 컴퓨터다
- 동작: tlruby가 세션과 설정을 만든다
- 결과: 파일 권한은 0600, 폴더는 0700이다
- 신뢰 경계: 같은 컴퓨터의 다른 사용자가 읽기를 시도 (`test/session_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 입력(만드는 파일의 권한 조건이라 입력 종류가 없다), 순서(만들 때 한 번 정해진다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-CLI-1 Pi와 같은 뜻의 옵션을 받는다

- 상황: Pi 사용자가 있다
- 동작: -p, -c, -r, --mode, --model, --tools, --thinking, --session, --no-session, @파일을 쓴다
- 결과: Pi와 같은 뜻으로 동작하고 지원하지 않는 옵션은 이름을 밝히며 오류로 끝난다
- 입력: 옵션 없음, 모르는 긴 옵션, 모르는 짧은 옵션, 값이 빠진 옵션, 두 줄표 뒤의 글 (`test/cli/args_test.rb`)
- 순서: 서로 충돌하는 옵션 (`test/cli/args_test.rb`)
- 의존 실패: 없는 @파일 (`test/cli/args_test.rb`)
- 신뢰 경계: pi라는 링크 이름으로 실행 (`test/cli/args_test.rb`)
- 비용: --help가 300ms 이하 (`test/cli/args_test.rb`)
- 관찰: 오류는 stderr, 종료 코드 1 (`test/cli/args_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)

## REQ-CLI-2 print 모드가 답만 출력한다

- 상황: 가짜 LLM 서버가 있다
- 동작: tlruby -p 로 질문한다
- 결과: 마지막 답이 stdout에 나오고 제어 문자가 없으며 실패하면 종료 코드가 0이 아니다
- 입력: 표준 입력으로 받은 글, 빈 프롬프트 (`test/e2e/print_mode_test.rb`)
- 순서: Ctrl+C로 중단 (`test/e2e/print_mode_test.rb`)
- 의존 실패: 서버 오류 (`test/e2e/print_mode_test.rb`)
- 신뢰 경계: 출력이 파이프로 연결됨 (`test/e2e/print_mode_test.rb`)
- 관찰: 오류 원인이 stderr에 있음 (`test/e2e/print_mode_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-CLI-3 JSON 모드가 Pi와 같은 이벤트를 낸다

- 상황: 가짜 LLM 서버가 있다
- 동작: tlruby --mode json 으로 질문한다
- 결과: 한 줄에 JSON 하나씩 Pi와 같은 이름과 순서의 이벤트가 나온다
- 입력: 도구를 쓰는 대화, 줄바꿈이 든 글 (`test/e2e/json_mode_test.rb`)
- 순서: 중간에 취소 (`test/e2e/json_mode_test.rb`)
- 의존 실패: 서버 오류도 이벤트로 나옴 (`test/e2e/json_mode_test.rb`)
- 신뢰 경계: 읽는 쪽이 파이프를 먼저 닫음 (`test/e2e/json_mode_test.rb`)
- 비용: 조각 2만 개를 2초 안에 출력 (`test/e2e/json_mode_test.rb`)
- 관찰: stdout에 JSON이 아닌 줄이 없음 (`test/e2e/json_mode_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/json_mode_test.rb`)

## REQ-CLI-4 첫 실행 때 묻지 않고 실행한다는 점을 알린다

- 상황: tlruby를 처음 실행한다
- 동작: 화면이 열린다
- 결과: 승인 없이 도구가 실행된다는 안내가 한 번 나오고 다음부터는 나오지 않는다
- 순서: 두 번째 실행 (`test/e2e/tui_test.rb`)
- 의존 실패: 표시 여부를 저장하지 못함 (`test/e2e/tui_test.rb`)
- 관찰: print 모드에서는 stderr에 한 줄 (`test/e2e/tui_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 입력(조건이 첫 실행 하나뿐이다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-CLI-5 API 키를 환경 변수와 설정에서 읽고 드러내지 않는다 (사용자 확인 필요)

- 상황: API 키가 없거나 있다
- 동작: tlruby를 실행한다
- 결과: 키가 없으면 설정 방법을 알리고, 있으면 화면과 세션과 로그 어디에도 나오지 않는다
- 입력: 키 없음, 빈 키, --api-key 옵션, 환경 변수와 설정이 모두 있음 (`test/cli/config_test.rb`)
- 의존 실패: 깨진 설정 파일 (`test/cli/config_test.rb`)
- 신뢰 경계: 서버 오류 문구에 키가 섞여 돌아옴, 프로젝트 폴더 설정이 서버 주소를 바꾸려 함 (`test/cli/config_test.rb`)
- 관찰: 어느 곳의 키를 썼는지 이름만 표시 (`test/cli/config_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 순서(호출 하나로 끝나고 이어지는 상태가 없다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-CLI-6 시스템 프롬프트에 프로젝트 지침을 넣는다

- 상황: 폴더에 AGENTS.md나 CLAUDE.md가 있다
- 동작: 대화를 시작한다
- 결과: Pi와 같은 순서와 형식으로 지침이 들어가고 -nc로 뺄 수 있다
- 입력: 지침 파일 없음, 상위 폴더의 지침, 빈 지침 파일 (`test/system_prompt_test.rb`)
- 의존 실패: 읽을 수 없는 지침 파일 (`test/system_prompt_test.rb`)
- 신뢰 경계: 지침 안에 닫는 태그가 들어 있음 (`test/system_prompt_test.rb`)
- 관찰: 읽은 파일 목록을 시작 화면에 표시 (`test/system_prompt_test.rb`)
- 실제 경로: 가짜 LLM 서버와 임시 HOME에서 실제 exe/tlruby 실행 (`test/e2e/print_mode_test.rb`)
- 해당 없음: 순서(시작할 때 한 번 만들고 바꾸지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-TUI-1 전체 화면에서 대화한다

- 상황: 터미널에서 tlruby를 실행한다
- 동작: 질문을 보낸다
- 결과: 대화, 입력창, 상태 줄이 Pi와 비슷하게 보이고 답이 스트리밍된다
- 입력: 80x24 화면, 20x5의 아주 작은 화면, 한글과 이모지 (`test/tui/app_test.rb`)
- 순서: 실행 중 크기 변경 (`test/tui/app_test.rb`)
- 의존 실패: 터미널이 아닌 곳에서 실행 (`test/tui/app_test.rb`)
- 신뢰 경계: 모델 출력에 든 터미널 제어 문자 (`test/tui/app_test.rb`)
- 비용: 프레임당 8ms 이하 (`test/tui/app_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-TUI-2 어떻게 끝나도 터미널이 원래대로 돌아온다

- 상황: 전체 화면이 열려 있다
- 동작: 정상 종료, 예외, SIGTERM, 잠시 멈춤이 일어난다
- 결과: 커서와 입력 모드가 돌아오고 셸을 바로 쓸 수 있다
- 순서: Ctrl+Z로 멈춘 뒤 fg, 외부 편집기에서 돌아옴, 예외로 종료 (`test/tui/app_test.rb`)
- 의존 실패: 편집기를 실행할 수 없음 (`test/tui/app_test.rb`)
- 관찰: 예외 내용이 화면 복구 뒤에 보임 (`test/tui/app_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 입력(종료 방식에 대한 조건이라 입력 종류가 없다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-TUI-3 답변이 나오는 동안에도 입력이 밀리지 않는다

- 상황: 긴 답변이 스트리밍되고 있다
- 동작: 사용자가 글을 입력한다
- 결과: 글자가 50ms 안에 화면에 나온다
- 입력: 빠른 연속 입력 (`test/tui/app_test.rb`)
- 순서: 스트리밍과 도구 출력이 동시에 진행 (`test/tui/app_test.rb`)
- 의존 실패: 느린 서버 (`test/tui/app_test.rb`)
- 비용: 입력에서 화면까지 50ms 이하 (`test/tui/app_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-TUI-4 입력창이 Pi의 편집 키를 지원한다

- 상황: 입력창에 글이 있다
- 동작: 이동, 단어 삭제, 되돌리기, 이전 입력, Shift+Enter를 쓴다
- 결과: Pi와 같은 결과가 나오고 Ctrl+R로 이전 입력을 찾는다
- 입력: 빈 입력창, 한글 단어, 여러 줄 글, 화면보다 긴 줄 (`test/tui/editor_test.rb`)
- 순서: 되돌리기 뒤에 새로 입력, Ctrl+7로 들어온 되돌리기 (`test/tui/editor_test.rb`)
- 비용: 1만 줄 입력에서 키당 10ms 이하 (`test/tui/editor_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-TUI-5 keybindings.json으로 단축키를 바꾼다

- 상황: Pi의 keybindings.json을 복사했다
- 동작: tlruby를 시작한다
- 결과: 같은 동작 이름으로 키가 바뀌고, 빈 입력에서 ?를 누르면 현재 단축키가 보인다
- 입력: 빈 목록으로 끄기, 모르는 동작 이름, 잘못된 키 이름, 키 여러 개 (`test/tui/keybindings_test.rb`)
- 의존 실패: 깨진 JSON이면 기본값을 쓰고 알림 (`test/tui/keybindings_test.rb`)
- 신뢰 경계: 배열이 아닌 값 (`test/tui/keybindings_test.rb`)
- 관찰: 무시한 항목을 알림 (`test/tui/keybindings_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 순서(시작할 때 읽고 실행 중에는 바뀌지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-TUI-6 Esc가 한 번에 한 단계씩 동작한다

- 상황: 메뉴, 재시도, 실행 중, 입력 있음, 입력 없음 중 한 상태다
- 동작: Esc를 누른다
- 결과: 정한 순서에서 해당하는 한 가지만 일어난다
- 순서: 메뉴가 열린 채 실행 중, 재시도 대기 중, 입력이 있을 때 한 번, 입력이 있을 때 두 번, 빈 입력에서 두 번, 중단 직후 이어 누름 (`test/tui/esc_test.rb`)
- 관찰: 다음에 무엇이 일어나는지 안내 문구 (`test/tui/esc_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 입력(키 하나에 대한 조건이라 입력 종류가 없다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-TUI-7 중단하거나 지운 글을 되찾는다

- 상황: 예약한 메시지나 지운 글이 있다
- 동작: 중단하거나 입력을 지운다
- 결과: 예약한 메시지는 입력창으로 돌아오고 지운 글은 위 방향키로 복구된다
- 입력: 예약 메시지 두 개, 이미지가 붙은 글 (`test/tui/esc_test.rb`)
- 순서: Ctrl+C 한 번은 지우기, 500ms 안에 두 번은 종료 (`test/tui/esc_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-TUI-8 긴 글을 접어서 붙여넣는다

- 상황: 입력창이 열려 있다
- 동작: 11줄 또는 1,001자 글을 붙여넣고 보낸다
- 결과: 입력창에는 표식만 보이고 모델에는 전체 글이 간다
- 입력: 10줄, 11줄, 1,000자, 1,001자 (`test/tui/paste_test.rb`)
- 순서: 표식을 지운 뒤 되돌리기, 붙여넣기 두 번 (`test/tui/paste_test.rb`)
- 의존 실패: 클립보드 명령이 없음 (`test/tui/paste_test.rb`)
- 신뢰 경계: 제어 문자가 든 글, 표식과 똑같이 생긴 글을 직접 입력 (`test/tui/paste_test.rb`)
- 비용: 1MB 붙여넣기가 화면을 100ms 넘게 멈추지 않음 (`test/tui/paste_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-TUI-9 이미지를 붙여넣어 첨부한다

- 상황: 클립보드에 이미지가 있다
- 동작: Ctrl+V를 누르고 보낸다
- 결과: [이미지 #1]이 보이고 이미지가 실제로 전송되며 세션에 저장된다
- 입력: PNG, JPEG, 지원하지 않는 형식, 이미지 두 장 (`test/tui/paste_test.rb`)
- 순서: 표식을 지우면 첨부도 빠짐 (`test/tui/paste_test.rb`)
- 의존 실패: wl-paste가 응답하지 않음, 클립보드가 비어 있음 (`test/tui/paste_test.rb`)
- 신뢰 경계: 확장자와 내용이 다른 파일 (`test/tui/paste_test.rb`)
- 비용: 읽는 동안 화면이 멈추지 않음 (`test/tui/paste_test.rb`)
- 관찰: 이미지를 못 읽는 모델이면 보내기 전에 알림 (`test/tui/paste_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)

## REQ-TUI-10 PageUp으로 지난 대화를 본다

- 상황: 대화가 화면보다 길다
- 동작: PageUp, PageDown, Ctrl+Home, Ctrl+End를 누른다
- 결과: 해당 위치가 보이고, 새 내용이 와도 자리를 지키며 새 내용 표시만 나온다
- 입력: 화면보다 짧은 대화, 맨 위에서 PageUp (`test/tui/scrollback_test.rb`)
- 순서: 보는 중에 새 답변 도착, 보는 중에 화면 너비 변경 (`test/tui/scrollback_test.rb`)
- 비용: 10만 줄에서 메모리 증가가 20MB 이하, 한 화면 이동이 16ms 이하 (`test/tui/scrollback_test.rb`)
- 관찰: 새 내용 표시 (`test/tui/scrollback_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-TUI-11 대화 내용을 검색한다

- 상황: 긴 대화가 있다
- 동작: Ctrl+Shift+F로 글을 찾는다
- 결과: 일치하는 곳으로 이동하고 Enter와 Shift+Enter로 앞뒤를 오간다
- 입력: 결과 없음, 빈 검색어, 한글 검색어 (`test/tui/scrollback_test.rb`)
- 비용: 10만 줄 검색이 500ms 이하 (`test/tui/scrollback_test.rb`)
- 관찰: 몇 번째 결과인지 표시 (`test/tui/scrollback_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 순서(검색은 화면 위치만 바꾸고 대화를 바꾸지 않는다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-TUI-12 세션과 모델을 화면에서 고른다

- 상황: 세션과 모델이 여러 개다
- 동작: /resume, /new, /model, Ctrl+L, Ctrl+P, 빈 입력의 Esc 두 번을 쓴다
- 결과: 목록에서 고른 세션, 모델, 분기 지점으로 바뀐다
- 입력: 목록이 비어 있음, 검색어로 거르기 (`test/tui/pickers_test.rb`)
- 순서: 실행 중에 모델 변경 (`test/tui/pickers_test.rb`)
- 의존 실패: 깨진 세션 파일이 섞여 있음 (`test/tui/pickers_test.rb`)
- 비용: 세션 1,000개 목록이 500ms 이하 (`test/tui/pickers_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-FX-1 네 가지 효과가 상태를 알려 준다

- 상황: 기본 강도 subtle이다
- 동작: 생각 중, 스트리밍, 도구 실행, 상태 전환이 일어난다
- 결과: 가짜 시계의 각 시각에서 정한 화면이 나온다
- 입력: 시각 0, 주기의 절반, 주기의 끝 (`test/tui/effects_test.rb`)
- 순서: 프레임을 건너뛰어도 같은 시각이면 같은 화면, 효과 도중 상태가 바뀜 (`test/tui/effects_test.rb`)
- 비용: 효과 계산이 프레임당 1ms 이하 (`test/tui/effects_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-FX-2 쉴 때는 다시 그리지 않는다

- 상황: 작업이 끝났고 입력이 없다
- 동작: 5초 동안 기다린다
- 결과: 다시 그리기가 0회다
- 순서: 턴이 끝난 직후, 도구가 실패로 끝난 직후 (`test/tui/effects_test.rb`)
- 비용: 쉬는 동안 CPU 사용률 1% 이하 (`test/tui/effects_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 입력(입력이 없는 상태를 재는 조건이다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(그리기 횟수를 세는 시험이 관찰을 맡는다)

## REQ-FX-3 움직임을 줄이거나 끌 수 있다

- 상황: off로 설정했거나 시스템이 움직임 줄이기를 요청하거나 트루컬러가 없다
- 동작: 작업을 실행한다
- 결과: off와 줄이기에서는 정지 표시로, 색이 제한되면 굵기와 ⬥ 글자로 바뀐다
- 입력: subtle, full, off, 모르는 설정값 (`test/tui/effects_test.rb`)
- 의존 실패: 시스템 설정을 읽을 수 없음 (`test/tui/effects_test.rb`)
- 비용: SSH에서는 초당 15프레임 이하 (`test/tui/effects_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 순서(시작할 때 한 번 정한다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-FX-4 와인색 루비로 상태를 보여 준다

- 상황: 트루컬러 터미널이다
- 동작: 작업이 진행, 성공, 실패, 대기 상태가 된다
- 결과: 다섯 칸 보석이 정한 색으로 보이고 실패에는 Failed 글자가 함께 나온다
- 입력: 네 상태 각각 (`test/tui/effects_test.rb`)
- 관찰: 색 없이도 글자로 상태를 구분 (`test/tui/effects_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 순서(상태마다 정해진 그림 하나를 보여 준다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-FX-5 답변을 고르게 내보내고 밀리면 따라잡는다

- 상황: 답변이 빠르게 도착한다
- 동작: 대기열이 8줄이나 120ms를 넘는다
- 결과: 한꺼번에 따라잡고 글이 빠지거나 순서가 바뀌지 않는다
- 입력: 한 줄, 1만 줄이 한 번에 도착 (`test/tui/effects_test.rb`)
- 순서: 따라잡는 중에 답변이 끝남, 중간에 취소 (`test/tui/effects_test.rb`)
- 비용: 답변이 끝난 뒤 300ms 안에 모두 표시 (`test/tui/effects_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-FX-6 터미널 제목과 진행 표시를 갱신한다

- 상황: OSC 9;4를 지원하는 터미널이다
- 동작: 작업이 시작되고 끝난다
- 결과: 진행 표시가 켜졌다가 끝나면 지워진다
- 순서: 실행 중 강제 종료 신호를 받아도 표시를 지움 (`test/tui/effects_test.rb`)
- 의존 실패: 지원하지 않는 터미널에는 보내지 않음 (`test/tui/effects_test.rb`)
- 신뢰 경계: 제목에 든 제어 문자를 제거 (`test/tui/effects_test.rb`)
- 실제 경로: 가짜 LLM 서버와 PTY에서 실제 exe/tlruby 실행 (`test/e2e/tui_test.rb`)
- 해당 없음: 입력(표시 상태가 켜짐과 꺼짐 둘뿐이다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-ACP-1 ACP 앱과 연결하고 버전을 맞춘다

- 상황: ACP v1 앱이 있다
- 동작: tlruby --acp를 실행하고 initialize를 보낸다
- 결과: 버전 1과 실제로 구현한 기능만 알린다
- 입력: 버전 1, 모르는 높은 버전 (`test/acp_test.rb`)
- 순서: initialize 전에 온 session/new는 거부 (`test/acp_test.rb`)
- 의존 실패: 앱이 연결을 끊으면 종료 (`test/acp_test.rb`)
- 신뢰 경계: JSON이 아닌 줄, 모르는 메서드 (`test/acp_test.rb`)
- 관찰: stdout에는 규격 메시지만, 로그는 stderr (`test/acp_test.rb`)
- 실제 경로: acp-sdk 0.16.0 클라이언트가 실제 exe/tlruby를 실행 (`test/acp_test.rb`)
- 해당 없음: 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-ACP-2 ACP로 대화하고 진행 상황을 보낸다

- 상황: 세션을 만들었다
- 동작: 글이나 resource_link로 session/prompt를 보낸다
- 결과: 글, 생각, 도구 진행이 session/update로 나오고 끝난 이유가 돌아오며 메시지가 공식 스키마를 통과한다
- 입력: 글, resource_link, 빈 프롬프트, 알리지 않은 이미지 입력 (`test/acp_test.rb`)
- 순서: 세션 두 개가 동시에 대화, 진행 중인 세션에 두 번째 프롬프트 (`test/acp_test.rb`)
- 의존 실패: LLM 서버 오류 (`test/acp_test.rb`)
- 신뢰 경계: 상대 경로 cwd, 없는 세션 id (`test/acp_test.rb`)
- 비용: 업데이트 300개가 빠짐없이 순서대로 도착 (`test/acp_test.rb`)
- 관찰: 실패 원인을 오류로 돌려줌 (`test/acp_test.rb`)
- 실제 경로: acp-sdk 0.16.0 클라이언트가 실제 exe/tlruby를 실행 (`test/acp_test.rb`)

## REQ-ACP-3 ACP로 중단한다

- 상황: 프롬프트가 진행 중이다
- 동작: session/cancel을 보낸다
- 결과: 100ms 안에 멈추고 이유가 cancelled로 돌아온다
- 순서: 진행 중이 아닐 때 취소, 승인 요청을 기다리는 중에 취소 (`test/acp_test.rb`)
- 비용: 취소까지 100ms 이하 (`test/acp_test.rb`)
- 실제 경로: acp-sdk 0.16.0 클라이언트가 실제 exe/tlruby를 실행 (`test/acp_test.rb`)
- 해당 없음: 입력(세션 id 하나만 받으며 앞 요구사항에서 검사한다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(세션 id 검사는 대화 요구사항에서 맡는다), 관찰(화면이나 반환값으로 결과가 바로 드러난다)

## REQ-ACP-4 플러그인의 질문을 앱의 승인 창으로 보낸다

- 상황: 플러그인이 질문을 선택했다
- 동작: 모델이 그 도구를 부른다
- 결과: 앱에 승인을 요청하고 답대로 실행하거나 거부한다
- 입력: 허용, 거부, 모르는 선택지 (`test/acp_test.rb`)
- 순서: 답하기 전에 취소 (`test/acp_test.rb`)
- 의존 실패: 앱이 승인 요청을 지원하지 않으면 거부 (`test/acp_test.rb`)
- 신뢰 경계: 요청하지 않은 승인 답 (`test/acp_test.rb`)
- 관찰: 거부 이유가 도구 결과에 있음 (`test/acp_test.rb`)
- 실제 경로: acp-sdk 0.16.0 클라이언트가 실제 exe/tlruby를 실행 (`test/acp_test.rb`)
- 해당 없음: 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-DOC-1 출처와 사용법을 문서로 제공한다

- 상황: gem을 만들었다
- 동작: 설치해서 문서를 본다
- 결과: NOTICE에 Pi, ruby_llm, acp-sdk 고지가 있고 README에 승인 없는 실행, pi 링크 만들기, ACP의 현재 한계가 적혀 있다
- 관찰: 옮겨 온 파일마다 출처 표시 (`test/release_test.rb`)
- 실제 경로: entrypoint (`test/release_test.rb`)
- 해당 없음: 입력(문서와 묶음의 내용 조건이라 입력 종류가 없다), 순서(릴리스마다 한 번 만드는 결과물이다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(호출당 고정된 작은 작업이라 규모에 따른 비용이 없다)

## REQ-TYPE-1 모든 코드에 RBS 서명이 있다

- 상황: lib에 클래스와 메서드가 있다
- 동작: bin/typecheck를 실행한다
- 결과: 서명이 없는 클래스, 모듈, 메서드가 하나라도 있으면 이름을 알리며 실패한다
- 입력: 서명이 없는 새 메서드, untyped로 적은 서명은 이유 주석이 없으면 실패 (`test/typecheck_test.rb`)
- 의존 실패: Steep이 설치되지 않으면 통과가 아니라 실패 (`test/typecheck_test.rb`)
- 비용: 전체 검사 120초 이하 (`test/typecheck_test.rb`)
- 관찰: 파일과 줄 번호를 표시 (`test/typecheck_test.rb`)
- 실제 경로: 실제 bin/typecheck와 Steep, 임시 복사본 (`test/typecheck_test.rb`)
- 해당 없음: 순서(소스 상태만 읽는 검사라 순서가 없다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다)

## REQ-TYPE-2 타입 검사기가 오류 없이 통과한다

- 상황: 서명과 코드가 있다
- 동작: rbs validate와 Steep strict 검사를 실행한다
- 결과: 오류가 0개이고, 일부러 타입을 틀리게 고치면 실패한다
- 입력: 반환 타입이 틀린 메서드, nil일 수 있는 값을 그대로 사용 (`test/typecheck_test.rb`)
- 의존 실패: 외부 gem의 서명이 없음 (`test/typecheck_test.rb`)
- 관찰: 진단 이름과 위치를 표시 (`test/typecheck_test.rb`)
- 실제 경로: 실제 bin/typecheck와 Steep, 임시 복사본 (`test/typecheck_test.rb`)
- 해당 없음: 순서(소스 상태만 읽는 검사라 순서가 없다), 신뢰 경계(프로세스 안의 값만 다루고 외부 입력을 받지 않는다), 비용(검사 시간은 서명 요구사항에서 함께 잰다)

## REQ-TYPE-3 서명이 실제 실행 값과 맞는다

- 상황: 단위 시험이 있다
- 동작: RBS 실행 중 검사를 켜고 시험을 돌린다
- 결과: 서명과 다른 값이 오가면 시험이 실패한다
- 입력: 서명과 다른 반환값, 서명과 다른 인자 (`test/typecheck_test.rb`)
- 신뢰 경계: 외부 서버가 보낸 값의 타입이 다름 (`test/typecheck_test.rb`)
- 비용: 검사를 켠 단위 시험이 5분 이하 (`test/typecheck_test.rb`)
- 관찰: 메서드 이름과 기대 타입을 표시 (`test/typecheck_test.rb`)
- 실제 경로: RBS 실행 중 검사를 켠 실제 시험 실행 (`test/typecheck_test.rb`)
- 해당 없음: 순서(시험마다 따로 검사해 이어지는 상태가 없다), 의존 실패(로컬 파일과 메모리만 쓰고 외부 서비스에 기대지 않는다)
