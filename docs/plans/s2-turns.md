# To-do updates and independent work

## Design

The follow-up on unnecessary requests calls for fewer model turns without lost outcomes. The existing list format, approval policy, tool pipeline, status vocabulary and recovery behavior are unchanged. Prompting is not permission to start a dependent or forbidden action.

**Existing and proposed.** Tools::Todo::DESCRIPTION already requests grouping; GUIDELINES only says when to use todo. Test one concise static change there first, through SystemPrompt.rules: pair initial/progress updates with the next **independent, already permitted** action; never mark work complete speculatively. Retain standalone final updates, pauses, questions and dependencies. Do not skip a provider continuation, fabricate results or change Agent::Loop, TodoGuard or approval semantics to lower counts. Preserve tool-off, custom system prompts, prefix stability and prompt budget.

**Offline evidence.** Extend TodoWiringTest using its real print_run, temporary files, FakeLLM.tool_events, server.requests and persisted records. Replay [todo], [read], [final todo], answer vs [todo + read], [final todo], answer. The 4 versus 3 request count is **by construction**; check IDs, error delivery, identical outcomes and no extra nudges. Keep the existing stuck-list test; four proposed methods. This cannot prove model behavior.

## Live measurement

Use one unchanged tree and one candidate differing only in the static advice. Pin the actual runtime, chat template and model digest before seeing outcomes. Use only synthetic inputs, disposable homes and local tools. Preflight English and Korean tool streaming and multiple calls. Run the nine scenarios on both arms in counterbalanced order with identical settings and bounds. Count transport requests including retries, logical turns, standalone progress turns, pass/fail, unfinished work and token usage separately. Do not credit a request reduction for truncation, an unavailable provider, a missed scenario or a failed control.

Prefer offline inference with a real, local small model. This measures that model only, not parity with a hosted provider. No key, network endpoint or provider configuration belongs in the fixtures. Do not substitute fixed responses for live evidence. Mark a failed preflight, tie or unmatched result inconclusive; do not claim improvement without fewer comparable requests and no lost baseline passes.

## Task 1 — Pair to-do progress with independent work without skipping results

Contract: `docs/requirements/s2-turns.allium`. Ledger: `docs/requirements/s2-turns.ledger.json`.

Capture the baseline request shape and actual prompt first. Keep normal user pauses, unanswered questions, refusals and the final status update unchanged.

- REQ-FOLLOW-10 → `test/todo_test.rb`

Start each case with a real failure. Use temporary test homes and the existing local fake providers. Run the focused files plain and with runtime type checking, plus the shared validation and regression checks. Keep one failing mutation per requirement and verify the restored worktree.
