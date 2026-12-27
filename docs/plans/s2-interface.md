# Readable terminal output and input ownership

Follow the existing terminal theme, platform accessibility and safe approval defaults. All interface text is English.

These five cases follow the remaining observations in `docs/plans/2026-12-26-tlruby-followups.md` (lines 12–13 and 18–20). The second half of F09 belongs to the plugin packet. Earlier measurements motivate the work and are not release results. Preserve the exact existing performance limits, workloads and timing instrumentation.

### REQ-FOLLOW-8 — readable colors (existing light and dark themes)

**Evidence.** In `test/tui/theme_test.rb`, ThemeColourTest exempts ROLES_UNDER_ON_GREY and PARTS_UNDER_ON_GREY from the second dark ground. Using ThemeScene's own luminance formula, on #1e1e1e the current success foreground is 4.430:1, darkest dark wave stop 3.678:1, indexed private-shell 67 4.423:1. These are palette calculations, not measured terminal output.

**Plan.** First assert every rendered readable pair on black, #1e1e1e, white and #fafafa including actual indexed values, intermediate wave/glow steps, flash ink on its fill, running/done words, private shell and logo **letters**. Remove text exemptions, not the reference grounds. Keep existing semantic tokens, named palette, wine facets and decorative art. Derive minimally adjusted readable foreground variants in Theme for the failing uses; test the result after quantization, not just the gradient endpoints. Do not paint the terminal background. A decorative stone paired with a word is not the word; preserve graphical contrast checks and non-color distinctions. Rebuild cached Effects styles on theme change, not per cell. Unknown/basic/NO_COLOR grounds get existing terminal-safe behavior, not invented ratios. Retain the existing project-setting rejection, unknown-background PTY and timed 10k-row tests; the other two mapped methods are new.

### REQ-FOLLOW-9 — Korean paste (existing paste behavior)

**Evidence.** `TUI::Unwrap::Join#full_line`, `#mode_of` and `#hangul` guess a separator after shape and width checks. `test_held_back_samples` pins four Korean spacing misses plus unrelated b-en-terminal-132. For a-ko-syllables-70 the screen splits 사|용량이 and the same whole word occurs earlier. Width alone cannot distinguish every split from lost trailing whitespace.

**Plan.** Add independent minimal pairs using WrapSamples before changing any rule. Test repeated intact tokens as positive evidence within one prose block, carried spaces, bound endings, mixed widths and contradictory evidence. Do not insert or remove a guessed space on uncertainty; preserve the break. Keep existing column, command, structured-text and line-count guards. No dictionary, model or cross-paste memory. Avoid rescanning a whole paste per boundary. Retain immutable held-back originals; adjudicate each Korean miss explicitly, tighten exact assertions for recovered cases, never broaden the miss list or change the English allowance. Exercise `App#insert_paste` → `Editor#insert_joined` via TUISession in the mapped ref, including disabled joining, notice and undo. Reuse existing 1 MiB/100 ms timing; the other four mapped methods are proposed. Keep the English PTY case in `test/e2e/tui_test.rb`.

## F33 — leave margin without changing what a diff shows

**Observed.** The historical busy result was 1.13 ms. Three fresh `bundle exec ruby -Ilib -Itest test/support/frame_times.rb long_diff` processes gave these per-round row means (ms) and median full-frame costs:

| Process | Rows: three means | Frame median |
|---|---|---|
| 1 | 0.8837 / 0.7658 / 0.8338 | 2.6035 |
| 2 | 0.8865 / 0.8406 / 0.8614 | 2.7228 |
| 3 | 0.8582 / 0.8809 / 0.9396 | 2.7700 |

The existing `DiffViewTimeTest` compares the **lowest of three 100-sample means** of `Transcript#shown(120, 30)` to 1 ms, not a single sample, p95 or the median of `App#draw`. The 200 complete frames separately have an 8 ms median limit. The scene expands the 10,000-line write with Ctrl+O and pages before alternate samples using thread CPU time. Do not alter its cadence, assertions, clocks, fixtures, round count, runtime checks or other budgets. Local passes alone do not establish busy headroom.

**Plan.** In `test/tui/diff_view_test.rb`, first require a certainly fitting multilingual row to reuse its original styled runs, then assert the actual cell text and roles at fitting, edge and wrapping widths. Keep existing resize, truncation, control-character and word-mark tests. In `lib/tlruby/tui/transcript.rb`, `Cells.layout(:diff)` calls `Cells.hanging`; its ASCII-only shortcut forces even short Korean lines through the full grapheme wrapper. On 15 marked pairs from the scene, `Cells.hanging(runs, 120)` over 30 rows alone allocated 2,004 objects per screen in each of three 100-screen samples (`GC.stat(:total_allocated_objects)`); this isolated diagnostic omits scrollback and is **not** the timing gate.

Try replacing only the fit predicate: for already clean UTF-8 runs, summed byte length is a conservative upper bound on display cells (ASCII at most one, multibyte scalars at most two). Return the original runs only if that bound fits; otherwise keep the existing measured grapheme, prefix and hanging-wrap path. Never slice or position text by bytes. Check combining marks, wide emoji, tabs after normalization and tight widths against Ratatui. Do not activate unbounded `Scrollback#keep_rows` on the transcript or change diff generation. Compare both alternating sample groups and all means in matched runs, including ordinary busy runs, to establish real margin without inventing another cutoff.

## F34 — separate live browser data from process memory

**Observed.** `App#open_sessions` uses `Live#saved` → `Session::List.browse` → `SessionBrowser#step` → `Picker#add`. The separate `App#sessions` cache is for typing a completion, not this listing. `leave_window` drops the window; the asynchronous loader in `read_browser` clears its own `@browsing` in ensure. The local diagnostic drove the real handler and Esc, with a fixture source for `saved` and synchronous draining of the actual browser; it did **not** verify asynchronous teardown.

Reproduce in a fresh process: use `SessionFiles` and `ClockedApp` (100×40); warm one session and close. Have a separate process populate the remaining 999 matching JSONL files before baseline so fixture construction does not prime the measured heap. Use a version-3 header, short unique user question and 4,000 ASCII answer characters per file. Draw the first batch, step until idle, assert 1,000 rows, draw, send Esc via `App#handle`, redraw and return from the method holding the list. Sample after two full immediate collections **only in the probe**: `ObjectSpace.each_object` counts, `ObjectSpace.memsize_of_all`, `GC.stat`, and Linux `/proc/self/smaps_rollup` (KiB). No GC during an open list for the table below.

| Point | Browser / Info | Heap pages | Live slots | Object KiB | RSS KiB | Private dirty KiB |
|---|---|---:|---:|---:|---:|---:|
| Warm baseline | 0 / 0 | 106 | 84,906 | 4,714 | 47,656 | 31,944 |
| Close 1 | 0 / 0 | 138 | 84,925 | 4,722 | 51,768 | 36,056 |
| Close 2 | 0 / 0 | 158 | 84,925 | 4,722 | 54,096 | 38,384 |
| Close 3 and 4 | 0 / 0 | 166 | 84,925 | 4,722 | 54,868 | 39,156 |

An independent open-state sample counted 1 browser and 1,000 Infos, both zero after closing. A plateau of +7,212 KiB RSS versus +8 KiB reported live objects and 60 more heap pages is consistent with reusable heap/allocator capacity, not retained session objects. It does not attribute every native byte to Ruby or prove every lifetime safe. No fixed RSS target, production GC, allocator trim or OS-specific workaround.

**Plan.** In `test/tui/session_details_test.rb` first catch rebuilding by checking the first blank-query match pair survives subsequent batches and that selection and width update correctly. Separately exercise the actual app handler under its async reader, closing early and after settling. Wait for reader completion, not a sleep; check the old browser and sample Info via weak references in a fresh process after helper locals have gone out of scope. Keep the app alive, reopen and verify new data, draft and active conversation. Keep existing broken-folder, masking, first-50 and read-volume coverage.

Each blank `Picker#add` currently refilters **all** accumulated items, creates [item, nil] pairs and remeasures widths: 10,500 pairs over twenty 50-item steps instead of 1,000. Isolating `Picker.new` plus append and final item retrieval on identical prebuilt items gave 11,931 allocations for 20 batches versus 2,350 for one batch (three iterations; diagnostic only). **Keep the 50-item batches.** In `picker.rb` consider extending blank matches and widest label incrementally, preserving selection, finder invalidation and `@matcher.filter` notification even for blank queries. Keep full refilter for changed searches, replacements, ranking and nonblank refresh via `add([])`. Compare allocations and memory with the same probe; do not claim this explains all residual RSS. Recheck generic pickers and session search, sort, rename and delete.

## F35 — the search underneath is not the popup's search

**Observed.** In `ClockedApp`, type draft `d`, open the **main** search (Ctrl+Shift+F), type `x`, then present a question. After drawing and advancing 0.6 s, typing `가` produced draft/query `d가` / `x`; pasting `나` then gave `d가` / `x나`. Immediate Enter left the question open. This reproduced through plugin `App#ask` and policy `App#confirm_action` with both once-only and full grant menus. Expected: `d` / `x가나`. Commit 911e958 instead protects the **popup's own** search, particularly Enter immediately after closing that search with Esc. Its two typed/pasted search tests are necessary but not F35 coverage.

**Plan.** Add the three new methods named by the paired ledger to `test/tui/approval_test.rb`, using its clock, synthetic call, cancel token, bounded waiting and actual key/paste events. Assert the visible Find line and unchanged draft after refusal. Also open the popup's own search over the existing one, then Esc out of only the top search. An affirmative choice followed by typing, paste or return from popup search must not accept on immediate Enter; advance the fake clock before a deliberate refusal. Keep the original no-search, text-taking picker, Ctrl+V image and cancellation tests.

In `approval.rb`, `Popup::Approval#key` already prioritizes its own search, answering/content keys and quiet-period resets. For fallthrough `:box`, `App#popup_key` calls `typed_below`, which presently skips the main conversation. Mirror `App#paste`: preserve explicit clipboard handling and `write_listed` priority, then let the active underlying `@conversation` consume text and backward deletion using `Conversation#key` with **:search** bindings, not the popup's :list bindings. Do not leak other editor operations into a hidden draft while search owns text. Only use normal box editing when no higher text owner exists. No synthetic Enter, new approval path or change to No-by-default, the 0.5 s quiet rule, cancellation or grant persistence.

**Verification handoff.** From the implementation tree with isolated HOME run `bundle exec ruby -Ilib -Itest test/tui/<name>_test.rb` separately for `diff_view`, `session_details`, `session_list`, `pickers` and `approval`; retain the existing terminal bundle and policy suite. Record the new deterministic failures before product edits, then pass results, matched measurements, screen evidence and independent review against the exact staged revision. No implementation or release verdict in this packet.

## Task 1 — Make terminal text readable, join supported line breaks and preserve active search

Contract: `docs/requirements/s2-interface.allium`. Ledger: `docs/requirements/s2-interface.ledger.json`.

Respect the terminal design contract and the existing keyboard and search behavior. Check rendered contrast in addition to the palette, and include the input owner's live search result and draft after an approval. Browser retention and frame metrics need paired evidence on the same idle machine. Do not change the timers, seed list or confirmation logic to satisfy a measurement.

- REQ-FOLLOW-8 → `test/tui/theme_test.rb`
- REQ-FOLLOW-9 → `test/tui/unwrap_test.rb`
- REQ-FOLLOW-33 → `test/tui/diff_view_test.rb`
- REQ-FOLLOW-34 → `test/tui/session_details_test.rb`
- REQ-FOLLOW-35 → `test/tui/approval_test.rb`

Start each case with a real failure. Use temporary test homes and the existing local fake providers. Run the focused files plain and with runtime type checking, plus the shared validation and regression checks. Keep one failing mutation per requirement and verify the restored worktree.
