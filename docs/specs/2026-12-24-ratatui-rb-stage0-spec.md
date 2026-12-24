# ratatui-rb 입력과 화면 기능 스펙

- 원장: `docs/requirements/2026-12-24-ratatui-rb-stage0.ledger.json` (이 문서와 다르면 원장이 맞다)
- 결정: `docs/interviews/2026-12-24-tlruby-design.md`
- 요구사항 8개

## REQ-RTUI-1 붙여넣기를 하나의 이벤트로 받는다

- 상황: bracketed paste를 켠 터미널이 있다
- 동작: 사용자가 여러 줄 글을 붙여넣는다
- 결과: Events.read가 type이 paste이고 text에 전체 글이 든 해시 하나를 돌려준다
- 입력: 빈 붙여넣기, 한글과 이모지가 섞인 글, 줄바꿈이 든 글, 1MB 글 (`spec/terminal_input_spec.rb`)
- 순서: 붙여넣기 바로 뒤에 키를 누름 (`spec/terminal_input_spec.rb`)
- 신뢰 경계: 붙여넣은 글 안에 ESC 문자가 들어 있음 (`spec/terminal_input_spec.rb`)
- 비용: 1MB 붙여넣기가 1초 안에 도착 (`spec/terminal_input_spec.rb`)
- 실제 경로: 실제 확장 라이브러리를 PTY에서 실행 (`spec/terminal_input_spec.rb`)
- 해당 없음: 의존 실패(외부 서비스나 네트워크를 쓰지 않는 단말 기능이다), 관찰(이벤트 해시 자체가 관찰 결과라 따로 남길 기록이 없다)

## REQ-RTUI-2 붙여넣기와 키보드 확장 모드를 켜고 끈다

- 상황: Terminal이 열려 있다
- 동작: enable_bracketed_paste 또는 enable_keyboard_enhancement를 부르고 나중에 닫는다
- 결과: 모드가 켜지고, 닫을 때 켠 모드만 원래대로 돌아간다
- 순서: 두 번 연속으로 켬, 켠 채로 close를 부름, 블록에서 예외가 나서 끝남, close를 두 번 부름 (`spec/terminal_modes_spec.rb`)
- 의존 실패: 키보드 확장을 지원하지 않는 터미널 (`spec/terminal_modes_spec.rb`)
- 관찰: 지원 여부를 참과 거짓으로 돌려줌 (`spec/terminal_modes_spec.rb`)
- 실제 경로: 실제 확장 라이브러리를 PTY에서 실행 (`spec/terminal_modes_spec.rb`)
- 해당 없음: 입력(인자가 없는 메서드라 입력 종류가 없다), 신뢰 경계(자기 터미널에서만 값을 받고 권한 경계가 없다), 비용(모드 전환은 짧은 제어 문자 한 번이라 비용이 없다)

## REQ-RTUI-3 Shift+Enter와 Enter를 구분한다

- 상황: 키보드 확장 모드가 켜져 있다
- 동작: 터미널이 Shift+Enter를 확장 형식으로 보낸다
- 결과: key가 enter이고 modifiers에 shift가 든 이벤트가 오며, 떼는 동작은 kind가 release로 구분된다
- 입력: Enter, Shift+Enter, Ctrl+Enter, Esc 단독 입력 (`spec/terminal_input_spec.rb`)
- 의존 실패: 확장 형식을 보내지 않는 터미널에서는 Enter로 도착 (`spec/terminal_input_spec.rb`)
- 실제 경로: 실제 확장 라이브러리를 PTY에서 실행 (`spec/terminal_input_spec.rb`)
- 해당 없음: 순서(키 하나마다 독립된 이벤트라 순서 상태가 없다), 신뢰 경계(자기 터미널에서만 값을 받고 권한 경계가 없다), 비용(기존 이벤트 변환 경로를 그대로 쓴다), 관찰(이벤트 해시 자체가 관찰 결과라 따로 남길 기록이 없다)

## REQ-RTUI-4 입력을 기다리는 동안 다른 스레드가 실행된다

- 상황: Ruby 스레드 두 개가 있다
- 동작: 한 스레드가 Events.poll(200)으로 기다린다
- 결과: 다른 스레드가 그동안 멈추지 않고 계속 실행된다
- 입력: 대기 시간 0, 대기 시간 200 (`spec/terminal_input_spec.rb`)
- 순서: 대기 중에 Thread#raise로 중단, 대기 중에 이벤트가 도착 (`spec/terminal_input_spec.rb`)
- 비용: 200ms 대기 중 10ms 주기 스레드가 15회 이상 실행 (`spec/terminal_input_spec.rb`)
- 실제 경로: 실제 확장 라이브러리를 PTY에서 실행 (`spec/terminal_input_spec.rb`)
- 해당 없음: 의존 실패(외부 서비스나 네트워크를 쓰지 않는 단말 기능이다), 신뢰 경계(자기 터미널에서만 값을 받고 권한 경계가 없다), 관찰(대기 결과를 참과 거짓으로 이미 돌려준다)

## REQ-RTUI-5 한 프레임을 동기화 출력으로 묶는다

- 상황: 실제 터미널에 연결된 Terminal이 있다
- 동작: draw를 synchronized 옵션으로 부른다
- 결과: 출력이 동기화 시작과 끝 제어 문자로 정확히 한 번 감싸진다
- 입력: 옵션을 주지 않으면 기존과 같은 출력 (`spec/terminal_modes_spec.rb`)
- 순서: 블록에서 예외가 나도 끝 문자를 보냄, 연속 두 프레임 (`spec/terminal_modes_spec.rb`)
- 의존 실패: 동기화 출력을 모르는 터미널은 제어 문자를 무시 (`spec/terminal_modes_spec.rb`)
- 비용: 프레임당 추가 출력이 16바이트 이하 (`spec/terminal_modes_spec.rb`)
- 실제 경로: 실제 확장 라이브러리를 PTY에서 실행 (`spec/terminal_modes_spec.rb`)
- 해당 없음: 신뢰 경계(자기 터미널에서만 값을 받고 권한 경계가 없다), 관찰(PTY로 나간 바이트가 그대로 관찰 결과다)

## REQ-RTUI-6 그리는 중인 화면의 셀을 읽고 바꾼다

- 상황: draw 블록 안에서 위젯을 이미 그렸다
- 동작: frame.cell(x, y)로 읽고 frame.set_cell_style(x, y, style)로 바꾼다
- 결과: 읽은 글자가 방금 그린 글자와 같고, 바꾼 색이 최종 화면에 나온다
- 입력: 영역 밖 좌표, 폭이 두 칸인 한글의 뒤 칸, 0,0 좌표 (`spec/frame_buffer_spec.rb`)
- 순서: draw 블록이 끝난 뒤 frame을 사용하면 RuntimeError (`spec/frame_buffer_spec.rb`)
- 비용: 120x40 화면에서 셀 80개 변경이 1ms 이하 (`spec/frame_buffer_spec.rb`)
- 실제 경로: entrypoint (`spec/frame_buffer_spec.rb`)
- 해당 없음: 의존 실패(외부 서비스나 네트워크를 쓰지 않는 단말 기능이다), 신뢰 경계(자기 터미널에서만 값을 받고 권한 경계가 없다), 관찰(영역 밖 읽기는 nil, 쓰기는 ArgumentError로 드러난다)

## REQ-RTUI-7 기존 사용자의 코드와 출력이 그대로 유지된다

- 상황: 0.3.0을 쓰던 프로그램이 있다
- 동작: 새 기능을 쓰지 않고 새 버전으로 올린다
- 결과: 기존 spec이 모두 통과하고 타입 서명과 새 메서드 문서가 함께 제공된다
- 비용: 기존 performance_spec의 기준 통과 (`spec/release_spec.rb`)
- 관찰: CHANGELOG 또는 README에 새 기능 설명 (`spec/release_spec.rb`)
- 실제 경로: entrypoint (`spec/interactive_spec.rb`)
- 해당 없음: 입력(새로 받는 입력이 없는 호환성 조건이다), 순서(새 상태를 만들지 않는 호환성 조건이다), 의존 실패(외부 서비스나 네트워크를 쓰지 않는 단말 기능이다), 신뢰 경계(자기 터미널에서만 값을 받고 권한 경계가 없다)

## REQ-RTUI-8 새 기능의 RBS 서명이 실제 메서드와 맞는다

- 상황: Rust로 만든 새 메서드가 있다
- 동작: rbs validate와 실행 중 검사를 켠 spec을 돌린다
- 결과: 서명이 없거나 실제 인자와 반환값이 서명과 다르면 실패한다
- 입력: 새 메서드의 서명이 빠짐, 반환 타입이 틀린 서명 (`spec/rbs_runtime_spec.rb`)
- 관찰: 메서드 이름과 기대 타입을 표시 (`spec/rbs_runtime_spec.rb`)
- 실제 경로: entrypoint (`spec/rbs_runtime_spec.rb`)
- 해당 없음: 순서(소스 상태만 읽는 검사라 순서가 없다), 의존 실패(로컬 도구만 쓰고 외부 서비스에 기대지 않는다), 신뢰 경계(개발 중에만 돌고 외부 입력을 받지 않는다), 비용(새 메서드 몇 개만 검사해 비용이 작다)
