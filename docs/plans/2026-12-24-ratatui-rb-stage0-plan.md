# ratatui-rb 입력과 화면 기능 구현 계획

> **For agentic workers:** REQUIRED SUB-SKILL: Use `subagent-driven-dev` skill (recommended) or the plan skill's EXECUTE mode. Steps use `- [ ]` syntax for tracking.

**Goal:** tlruby 화면에 필요한 입력과 그리기 기능을 `ratatui-rb`에 추가한다.
**Architecture:** 기존 `events.rs`와 `terminal.rs`의 바인딩을 넓힌다. 새 동작은 모두 선택해서 켜며 기본 출력은 0.3.0과 같다.
**Tech Stack:** Rust 1.88, Magnus, Ratatui 0.30.1, crossterm, RSpec, RBS
**Intent:** docs/interviews/2026-12-24-tlruby-design.md
**Spec:** docs/specs/2026-12-24-ratatui-rb-stage0-spec.md
**Allium:** docs/requirements/2026-12-24-ratatui-rb-stage0.allium, docs/requirements/2026-12-24-ratatui-rb-stage0-types.allium

---

## 작업 위치

- 이 컴퓨터에는 임시 폴더의 복제본만 있다. 시작할 때 `~/ratatui-rb`에 새로 복제하고 `feature/tlruby-terminal` 브랜치에서 작업한다.
- 파일 경로는 그 저장소 기준이다. 원장과 계약도 같은 내용으로 그 브랜치에 만든 뒤 작업을 등록한다.
- 푸시, 병합, RubyGems 배포는 하지 않는다. 사용자가 직접 한다. 배포 전까지 tlruby의 Gemfile은 로컬 경로를 가리킨다.

## 재사용과 단순화

- crossterm이 이미 제공하는 붙여넣기, 키보드 확장, 동기화 출력을 연결만 한다. 새 crate를 추가하지 않는다.
- 셀 바꾸기는 색만 지원한다. 글자 바꾸기는 필요한 효과가 생길 때 추가한다.
- `spec/support/pty.rb`에 `pty_run`, `pty_events`, `pty_eval` 세 도우미를 두고 모든 PTY 시험이 함께 쓴다. 작업 1에서 만든다.
- `script/check-types`는 `rbs validate`와 `spec/rbs_runtime_spec.rb`를 돌리고 모두 통과하면 `TYPES OK`를 출력한다. 작업 1에서 만들고 작업마다 새 메서드를 더한다.

## 위험

- GVL을 놓은 동안 Ruby 객체를 만지면 프로세스가 죽는다. 작업 3은 Rust 값만 주고받게 하고 따로 리뷰한다.
- 켠 모드를 되돌리지 못하면 사용자의 셸이 망가진다. 그래서 작업 1을 가장 먼저 한다.

## 작업

### 작업 1: 터미널 모드를 켜고 닫을 때 되돌린다

- 요구사항: REQ-RTUI-2
- 먼저 끝나야 하는 작업: 없음
- 파일: `ext/ratatui_rb/src/terminal.rs`, `sig/ratatui.rbs`, `spec/terminal_modes_spec.rb`
- 만들 것: `Terminal#enable_bracketed_paste`, `#disable_bracketed_paste`, `#enable_keyboard_enhancement`(지원하면 true, 아니면 false), `#disable_keyboard_enhancement`. 켠 모드를 `RTerminal`이 기억하고 `restore`와 `Drop`에서 켠 것만 끈다.
- 완료 조건: 닫거나 예외로 끝나도 PTY 출력에 켠 모드의 해제 문자가 정확히 한 번 있다

- [ ] **1. 실패하는 시험 작성**

```ruby
it "turns bracketed paste off again when the terminal closes" do
  out = pty_run("t = Ratatui::Terminal.new; t.enable_bracketed_paste; t.close")
  expect(out.scan("\e[?2004h").size).to eq(1)
  expect(out.scan("\e[?2004l").size).to eq(1)
end
```

- [ ] **2. 실패 확인**: `bundle exec rspec spec/terminal_modes_spec.rb` → 실패 출력에 `enable_bracketed_paste`가 있어야 한다. 출력을 `handoff/evidence/ratatui-rb-stage0-1/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bundle exec rspec spec/terminal_modes_spec.rb`, `bundle exec rake`, `bundle exec rspec spec/interactive_spec.rb spec/terminal_spec.rb spec/events_spec.rb`, `script/check-types`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 2: 붙여넣기와 Shift+Enter 이벤트

- 요구사항: REQ-RTUI-1, REQ-RTUI-3
- 먼저 끝나야 하는 작업: 1
- 파일: `ext/ratatui_rb/src/events.rs`, `sig/ratatui.rbs`, `spec/terminal_input_spec.rb`
- 만들 것: `Event::Paste(text)`를 `{ type: :paste, text: String }`로 바꾼다. 확장 키 형식의 `modifiers`와 `kind`를 PTY로 확인한다.
- 완료 조건: 여러 줄 글이 이벤트 하나로 오고 Shift+Enter가 구분된다

- [ ] **1. 실패하는 시험 작성**

```ruby
it "reads a multi-line paste as one event" do
  event = pty_events("\e[200~첫 줄\n둘째 줄\e[201~").first
  expect(event.fetch(:type)).to eq(:paste)
  expect(event.fetch(:text)).to eq("첫 줄\n둘째 줄")
end
```

- [ ] **2. 실패 확인**: `bundle exec rspec spec/terminal_input_spec.rb` → 실패 출력에 `expected: :paste`가 있어야 한다. 출력을 `handoff/evidence/ratatui-rb-stage0-2/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bundle exec rspec spec/terminal_input_spec.rb`, `bundle exec rake`, `bundle exec rspec spec/interactive_spec.rb spec/terminal_spec.rb spec/events_spec.rb`, `script/check-types`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 3: 입력을 기다리는 동안 GVL을 놓는다

- 요구사항: REQ-RTUI-4
- 먼저 끝나야 하는 작업: 2
- 파일: `ext/ratatui_rb/src/events.rs`, `ext/ratatui_rb/Cargo.toml`, `spec/terminal_input_spec.rb`
- 만들 것: `poll`과 `read`를 `rb_thread_call_without_gvl`로 감싼다. 중단 요청을 받도록 기다리는 시간을 최대 50ms로 나누고, GVL 없이 도는 구간에서는 Ruby 객체를 만지지 않는다.
- 완료 조건: 200ms 대기 중 다른 스레드가 15회 이상 돌고 Thread#raise로 멈출 수 있다

- [ ] **1. 실패하는 시험 작성**

```ruby
it "lets another thread run while poll waits" do
  ticks = pty_eval("n = 0; Thread.new { loop { sleep 0.01; n += 1 } }; Ratatui::Events.poll(200); n")
  expect(ticks).to be >= 15, "background ticks: #{ticks}"
end
```

- [ ] **2. 실패 확인**: `bundle exec rspec spec/terminal_input_spec.rb` → 실패 출력에 `background ticks`가 있어야 한다. 출력을 `handoff/evidence/ratatui-rb-stage0-3/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bundle exec rspec spec/terminal_input_spec.rb`, `bundle exec rake`, `bundle exec rspec spec/interactive_spec.rb spec/terminal_spec.rb spec/events_spec.rb`, `script/check-types`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 4: 동기화 출력

- 요구사항: REQ-RTUI-5
- 먼저 끝나야 하는 작업: 1
- 파일: `ext/ratatui_rb/src/terminal.rs`, `sig/ratatui.rbs`, `spec/terminal_modes_spec.rb`
- 만들 것: `Terminal#draw(synchronized: false)`. 켜면 `BeginSynchronizedUpdate`와 `EndSynchronizedUpdate`로 감싸고, 블록에서 예외가 나도 끝 문자를 보낸다. 시험용 터미널에서는 아무것도 내보내지 않는다.
- 완료 조건: 프레임마다 시작과 끝 문자가 한 쌍이고 기본 출력은 0.3.0과 같다

- [ ] **1. 실패하는 시험 작성**

```ruby
it "wraps one synchronized frame in begin and end marks" do
  out = pty_run("t = Ratatui::Terminal.new; t.draw(synchronized: true) { |f| f.area }; t.close")
  expect(out.scan("\e[?2026h").size).to eq(1)
  expect(out.scan("\e[?2026l").size).to eq(1)
end
```

- [ ] **2. 실패 확인**: `bundle exec rspec spec/terminal_modes_spec.rb` → 실패 출력에 `synchronized`가 있어야 한다. 출력을 `handoff/evidence/ratatui-rb-stage0-4/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bundle exec rspec spec/terminal_modes_spec.rb`, `bundle exec rake`, `bundle exec rspec spec/interactive_spec.rb spec/terminal_spec.rb spec/events_spec.rb`, `script/check-types`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 5: 그리는 중인 셀 읽기와 바꾸기

- 요구사항: REQ-RTUI-6
- 먼저 끝나야 하는 작업: 4
- 파일: `ext/ratatui_rb/src/terminal.rs`, `ext/ratatui_rb/src/buffer.rs`, `sig/ratatui.rbs`, `spec/frame_buffer_spec.rb`
- 만들 것: `Frame#cell(x, y) -> Cell?`와 `Frame#set_cell_style(x, y, style) -> void`. 기존 세대 번호 검사를 그대로 써서 블록 밖 사용을 막는다.
- 완료 조건: 바꾼 색이 최종 버퍼에 있고 글자는 그대로다

- [ ] **1. 실패하는 시험 작성**

```ruby
it "restyles a cell that was already drawn" do
  t = Ratatui::Terminal.test(10, 1)
  t.draw do |f|
    f.render_widget(Ratatui::Widgets::Paragraph.new("abc"), f.area)
    f.set_cell_style(1, 0, Ratatui::Style.new.fg(:red))
  end
  expect(t.cell(1, 0).symbol).to eq("b")
  expect(t.cell(1, 0).style).to eq(Ratatui::Style.new.fg(:red))
end
```

- [ ] **2. 실패 확인**: `bundle exec rspec spec/frame_buffer_spec.rb` → 실패 출력에 `set_cell_style`가 있어야 한다. 출력을 `handoff/evidence/ratatui-rb-stage0-5/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bundle exec rspec spec/frame_buffer_spec.rb`, `bundle exec rake`, `bundle exec rspec spec/interactive_spec.rb spec/terminal_spec.rb spec/events_spec.rb`, `script/check-types`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

### 작업 6: 서명, 호환성, 문서

- 요구사항: REQ-RTUI-7, REQ-RTUI-8
- 먼저 끝나야 하는 작업: 1, 2, 3, 4, 5
- 파일: `lib/ratatui.rb`, `sig/ratatui.rbs`, `README.md`, `docs/concepts/event-handling.md`, `docs/concepts/backends.md`, `.github/workflows/ci.yml`, `spec/rbs_runtime_spec.rb`, `spec/release_spec.rb`, `spec/interactive_spec.rb`
- 만들 것: RBS 실행 중 검사를 켜고 새 메서드를 모두 부르는 spec, CI 단계, 문서 예제. 버전 번호 변경과 배포는 하지 않는다.
- 완료 조건: 기존 spec이 모두 통과하고 새 메서드 전부에 맞는 서명이 있다

- [ ] **1. 실패하는 시험 작성**

```ruby
it "has a signature for every new method" do
  expect(unsigned_public_methods(Ratatui::Terminal, Ratatui::Frame)).to be_empty, "new methods without RBS"
end
```

- [ ] **2. 실패 확인**: `bundle exec rspec spec/rbs_runtime_spec.rb spec/release_spec.rb spec/interactive_spec.rb` → 실패 출력에 `new methods without RBS`가 있어야 한다. 출력을 `handoff/evidence/ratatui-rb-stage0-6/red.txt`에 남긴다.
- [ ] **3. 서명과 최소 구현**: `sig/`에 RBS를 먼저 쓰고 시험을 통과시킬 만큼만 구현한다.
- [ ] **4. 나머지 위험 사례**: 원장에서 위 요구사항의 `cases`를 하나씩 시험으로 옮긴다. 코드를 일부러 망가뜨려 시험이 실패하는지도 확인하고 `handoff/evidence/<요구사항 id>/mutation.txt`에 남긴다.
- [ ] **5. 검증**: `bundle exec rspec spec/rbs_runtime_spec.rb spec/release_spec.rb spec/interactive_spec.rb`, `bundle exec rake`, `bundle exec rspec spec/interactive_spec.rb spec/terminal_spec.rb spec/events_spec.rb`, `script/check-types`
- [ ] **6. 리뷰와 커밋**: 리뷰 판정을 기록한 뒤 시험, 서명, 구현을 한 커밋에 담는다.

## 완료 후

전체 CI 명령(`bundle exec rbs -I sig validate`, `bundle exec rake`, `gem build ratatui-rb.gemspec --strict`)을 통과시키고, 변경 요약과 커밋을 사용자에게 넘긴다.

### 작업 7: 이미지를 정한 크기 안으로 줄인다

- 요구사항: REQ-RTUI-9 (2026-12-25 추가)
- 순서: 작업 5 다음, 작업 6(서명, 호환성, 문서) 전
- 파일: `ext/ratatui_rb/src/image_data.rs`, `ext/ratatui_rb/src/lib.rs`, `lib/ratatui.rb`, `ext/ratatui_rb/Cargo.toml`, `sig/ratatui.rbs`, `spec/image_data_spec.rb`
- 만들 것: `Ratatui::ImageData.fit(bytes, max_width:, max_height:, max_bytes:)`. `image` crate에서 PNG, JPEG, GIF, WebP, BMP만 켠다. Pi의 크기와 품질 순서를 따른다. 해제할 메모리에 상한을 두고, 계산하는 동안 GVL을 놓는다.
- 완료 조건: Pi와 같은 기준으로 줄이고, 속인 크기의 이미지는 메모리를 쓰기 전에 거부한다
- 검증: `bundle exec rspec spec/image_data_spec.rb`, `bundle exec rake`, `bundle exec rspec spec/interactive_spec.rb spec/terminal_spec.rb spec/events_spec.rb`, `script/check-types`
