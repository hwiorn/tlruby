# Terminal packet — design and contracts

Follow the existing terminal theme, platform accessibility and safe approval defaults. All interface text is English.

The companion REQ-RTUI2 obligations are in ratatui-rb, not this tlruby ledger. Its Esc candidate `459c634` has `Ratatui::Terminal.new` (full screen), `.test`, synchronized `#draw`, `Ratatui::Events.poll/read` and `ImageData.fit`. The collection viewport is unrelated. Neither inline output, raster placement nor an OSC 5522 receive event exists there. Base new native work on an Esc-preserving revision, not the older root checkout. In tlruby `3711082` plus `911e958`, `CLI::Args::LATER_WITH_VALUE` still rejects regular mode. Local image preparation and attachment exist; OSC 52 is text **copy**, not image paste.

## Proposed boundaries

- **REQ-INLINE-1.** Depend on the companion inline viewport and insert-before support in ratatui-rb. Exercise the public API. Do not copy the native implementation into this repository.
- **REQ-IMAGE-1.** Depend on ratatui-rb owned graphics slots and the single event reader for clipboard reports. Keep plain text when a preview is impossible.
- **Existing banner.** Follow Q38 in `docs/requirements/2026-12-25-tlruby-q38.allium`, which supersedes the one-shot rule. This is a regression boundary only.

## Implementation order for independent packets

1. Verify the matching companion extension before integration. Its separate native tests and contracts cover low-level rendering, frame and cursor safety, and event parsing.
2. Consume the validated image report events. Do not open another reader or decode terminal input in the application.
3. **tlruby regular mode.** Move only `--tui-mode regular` out of deferred parsing and its rejection fixture; document in CLI help. Route Args → CLI → TUI::Screen → App. Keep default full screen and noninteractive paths independent. In `App#draw`, drain newly finished transcript rows once before drawing the live area. Track progress by stable block and offset, not rewrapped screen row; exclude the mutable banner, streaming blocks and overlays. Preserve the same `Transcript#view`/Scrollback and compressed search, not a second transcript. Never re-import terminal history. Reset the cursor on conversation replacement, not resize or suspend. Switch screens under one owner for Conversation's PageUp/PageDown actions; preserve the viewer anchor during arrivals, return to the live bottom on Esc, and respect higher-priority search, menu and approval input. No accidental acceptance, task cancellation or draft deletion. Report a failed switch in English after restoring the previous mode or shell.
4. **tlruby paste and placements.** In `App#paste_clipboard`, start one correlated request only on explicit SSH paste with terminal support. Route `App#read` → `#handle` replies to the pending read; never let a worker read the terminal. Enforce a monotonic deadline, packet and total byte limits before decoding (respect Clipboard::BYTES), strict encoding and image type validation. Denial, timeout, cancel, malformed input and stale replies must not mutate the editor, expose payloads in diagnostics or cause filesystem access. Retain forwarded-display behavior and local image → files → text priority. Feed `Clipboard::Picture` through `Paste.take`, `Image.prepare`, `Paste.put` and existing model checks/`Paste.message`; no new session shape. Render previews from actual `Editor#numbered` pictures, not typed labels. Keep `[image #1]` when graphics cannot be drawn. Clear on delete/submit, restore on undo.
5. Screen owns the proposed `TUI::Graphics` in `lib/tlruby/tui/graphics.rb`; App reconciles visible slots each draw. S3 status and /tasks provide stable child/surface slots, text fallback, frame set and index via the same path. No mod-controlled terminal bytes or timers. Existing motion/SSH limits remain authoritative. Invalidate handles on terminal replacement; do not share graphics state across sessions.

## Verification proposal

Use isolated homes and the paired RBS files. Native: `bundle exec rake compile` once per build, then `bundle exec rspec spec/terminal_inline_spec.rb spec/terminal_graphics_spec.rb spec/terminal_input_spec.rb spec/terminal_modes_spec.rb spec/terminal_reports_spec.rb`, `script/check-types`, and `ruby script/check_crossterm.rb` against a cached crate. In tlruby use the existing `TLRUBY_RATATUI_PATH` development hook; align gemspec and lock with the actual published capability-bearing version before packaging. Do not assume 0.4.2 contains these additions.

Include `TUISession` and use `#with_screen` with FakeLLM, PTYScreen and a temporary home. For regular mode wait for the live editor while `screen.alternate?` is false: the existing `#ready` intentionally requires full screen. Extend the PTY fixture to retain main-screen scroll-off, answer cursor queries and consume fragmented graphics without interpreting payloads as text. Run `bin/test` separately for each mapped tlruby test plus args, paste, clipboard, scrollback, approval, Esc and no-banner regressions, then `bin/check plain`, `bin/check nested-screens` and `bin/check types`. On rubytest2 measure unchanged-frame output bytes, repeated viewport edits and bounded memory under oversized replies; distinguish PTY protocol assertions from visual checks on supporting emulators.

## Task 1 — Show the live conversation inline and preview explicit clipboard image pastes

Contract: `docs/requirements/s2-terminal.allium`. Ledger: `docs/requirements/s2-terminal.ledger.json`.

Run Q38 regression tests; the signed banner ledgers remain unchanged. Retain the existing no-banner path and full-screen default. Verify real integration with the companion extension including malformed input, split escape boundaries and capability queries. Record every failing and passing PTY assertion with its exact input and terminal result. GitHub packaging of the verified companion is a separate task.

- REQ-INLINE-1 → `test/tui/inline_test.rb`
- REQ-IMAGE-1 → `test/tui/image_preview_test.rb`

Start each case with a real failure. Use temporary test homes and the existing local fake providers. Run the focused files plain and with runtime type checking, plus the shared validation and regression checks. Keep one failing mutation per requirement and verify the restored worktree.
