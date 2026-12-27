# S3 — bounded Ruby programs, goals and verified task graphs

Follow the existing terminal theme, platform accessibility and safe approval defaults. All interface text is English.

## Design and contract

Source: the nine PTC/GOAL/GRAPH observations in the later ledger, its Allium clauses, and the design record Q19–20, Q22–25, Q44, Q46, L1–5 and G1–4. The paired ledger contains a supplemental clause, risk cases, test symbols and file scope per ID. Keep the original observations. The names below are internal proposals; no new slash command, Pi RPC, JS or Happier integration.

**What exists at 3711082 / 911e958.** CLI filters registered tools in `CLI::ChosenTools::Registry`. `Modes::Print.start` constructs the shared loop for print, JSON and live screens; ACP constructs another in `acp/agent.rb`. `Agent::Controller` decides each turn, but an ordinary tool-free reply can already be done. `Loop#judge` records that decision **before** compaction and `#go_on`. `Todo::Board` persists flat lists; `Session::Paused` handles provider waits. `Tools::ProcessGroup` sends stdin to null and merges stdout/stderr; `Pipeline#one_at_a_time` serializes only one path. None alone implements these nine contracts.

### Program execution and controls — REQ-PTC-1, REQ-PTC-2, REQ-GOAL-3

- Register a lazy Ruby tool plugin before assembling the provider's first request. Update **both** config and CLI tool selection; apply exclusions and role restrictions to advertised and callable tools. Without bash, disable PTC by default. A read-only role never gets PTC. A program has shell-equivalent privileges, including direct Ruby filesystem/process APIs: disclose this and apply S2 policy, sandbox and explicit one-call outside permission to the actual program, not just its tool requests. Process separation supports termination, not security by itself.
- Execute the installed worker via an absolute Ruby executable and argv, not a command string in the parent. Reuse process-group startup/cleanup with optional dedicated framed JSON pipes separate from diagnostics. Send source over the pipe; bound frame size **before** allocation, nesting, calls, output and elapsed time. Keep provider tokens, inherited descriptors and implicit Ruby startup options out. Never deserialize Ruby objects from the worker. On protocol fault, EOF, deadline or cancellation, close pipes, cancel scoped broker calls/children, terminate then force-stop the owned group and reap it. No automatic background conversion, in-process fallback or replay.
- The parent derives session, role and call IDs. Use the same `Tools::Pipeline` for brokered calls, including post-rewrite validation, permissions, hooks, durably recorded start before effects, output cap and spill. Reject recursive PTC. S3 defaults to brokering authorized MCP tools through PTC; retain the selected catalog for this request, recheck revocations and never expose foreign servers. Only the final bounded answer or error reaches parent messages. Keep intermediate evidence in private custom records, not orphan provider tool messages.
- Dynamic work is Ruby branching on child results, not a second workflow language. All producers use the children's proposed `Agent::Children#submit` with trusted parent scope and root `Agent::Budget`. Share model/depth/count limits, retry gate, cancellation, deadlines, reserved and reconciled usage, and no-progress history. Prefer a read-only confined coordinator with brokered writes. Treat unrestricted PTC as one opaque writer for its lifetime, serialize its own authorized broker calls, and refuse nested writer children rather than waiting on itself. Never hold a worker slot or a scheduler lock waiting for another slot.

### Goal and verifier — REQ-GOAL-1, REQ-GOAL-2, REQ-GOAL-4

- Bind an explicit operator goal, condition, optional authorized verification command and finite positive bounds at `CLI::Args` → `CLI::Start#run` → setup → `Modes::Print.start`. A plain prompt stays ordinary. Carry the root scope into each admitted child and compatible ACP session; a client prompt is not execution consent. Do not change the provider prefix or tools mid-session.
- Gate **before** recording a candidate `:done`. For active goals, test cancellation, failure, refusal, a user question, pending user work and budget before verification. Preserve the five verdict kinds. Retryable failure appends one masked reason as a note behind user work, not as a fresh user prompt resetting counters. A blocked check, failed persistence, limit or cancellation cannot drive another turn. Preserve normal steering and follow-up order. Include the exact current goal and remaining work beside open todos in `Loop#context` through the S2 compactor, never reconstruct authority from summary text.
- Run authorized verification in the foreground through S2 command controls. Evaluate completion hooks as pass, fail(reason), blocked(reason) or abstain. Any fail/block vetoes; malformed answers, errors and timeouts cannot pass. A failed command cannot be overturned. Without a command, a trusted positive hook with no veto suffices; otherwise use a new **read-only** child context via the same scheduler, not the worker or a safety-classifier verdict. Do not give that verifier shell, PTC, MCP, writes or child creation. Treat model-proposed checks as untrusted data. Reuse the native hook registry; the existing reserved settlement entry is not itself a working hook.
- Append typed versioned custom records to `Session::Store` on the current branch. Include scope/generation, condition, remaining work, child references, command starts/outcomes, verdicts, cumulative charges, elapsed spend and repeat state. Persist admission before effects and evidence before publishing success. Use `keep: false` for rejected transitions as `Todo::Board` does; fail closed on a torn or invalid checkpoint. On reopening, show spend and pending work first. Session selection alone does not resume loops. Require affirmative current confirmation or the explicit unattended option from Q25. Recheck current authority and stricter limits; do not reset spent budget, repeat completed work or retry unknown in-flight commands. Esc pauses the goal. Keep provider-limit pauses distinct.

### Graph and view — REQ-GRAPH-1, REQ-GRAPH-2, REQ-GRAPH-3

- Extend the existing todo tool/board and editor with optional stable IDs, dependencies and verification conditions. Flat lists retain one current item; graph activity is a separate projection. Validate the entire bounded candidate before replacing anything, including duplicate/missing IDs, self-edges and cycles. A model status is not evidence.
- A ready node gets a fresh child. Verify its result independently **after** releasing the worker slot. Only committed verification releases dependents. Share the default four-reader admission and one root mutation owner across paths, shell-equivalent actions and children; do not hold a mutation permit across verification. Unrelated ready work need not wait for a blocked node.
- Under one transition owner, compare semantic node definitions, find transitive dependents over old and new edges, and append the validated revision plus invalidations as one record before publishing. Fence worker and verifier results by branch, node incarnation and dependency versions. Invalidate changed work only; a global revision alone would discard unaffected active nodes. Cancel affected work safely and wait for old writes to stop before replacement. A rerun does not roll back previous external effects.
- Feed immutable committed snapshots into `TUI::Todos#draw_todo` / `TodoPanel`. Distinguish active nodes and verified edges by motion **and** marks, sanitize labels, clip by cell width and retain static fallback. Stop graph-driven redraw when hidden, paused, finished or motion is off. No second input owner.

## Implementation and verification order

1. After S2 and the shared children/budget seam, bind the paired contracts and freeze the per-ID file scopes. Implement PTC dispatch/lifetime, then child branching; independently develop the completion and recovery path. Integrate the shared loop changes once. Add graph validation/scheduling, replan and display in that order.
2. For each slice, run its mapped failing scenario, retain red output, obtain coordinator admission, write RBS before Ruby, then exercise the real public path. Use isolated HOME, FakeLLM, real bounded subprocesses and session files. PTY tests should wait for visible signals; use held operations and injected clocks for race and animation boundaries.
3. Example focused commands: `bin/test test/e2e/ptc_test.rb`, `bin/test --rbs test/e2e/goal_test.rb`, `bin/test test/e2e/graph_replan_test.rb`. Exercise every mapped file both ways. Mutate one decisive invariant per ID in isolation, preserve the failing output and restore it. Include a long fake-provider run with compaction, termination, reopen and unchanged unrelated charges.
4. Recheck existing pipeline, loop controller, limits, durability, todo, ACP, startup and package tests. Verify the packaged worker actually ships. Run `bin/check plain`, `bin/check types`, then isolated `nested-units` and `nested-screens` on rubytest2; compare process cleanup, idle redraw and aggregate request counts. Review the integrated frozen diff separately.

## Task 1 — Run bounded programs and recover independently verified goals and dependencies

Contract: `docs/requirements/s3-orchestration.allium`. Ledger: `docs/requirements/s3-orchestration.ledger.json`.

Implement after the children task. The stage-three parts of COMPACT-1 and COMPACT-2 are bound to GOAL-1 and GOAL-4 in the paired ledger: preserve the structured state across a second summary, and continue only a runnable explicitly authorized goal. Test the installed worker, the real permission path, and live task graph navigation in the terminal. Use only disposable local data. Protect the standalone ACP contract.

- REQ-PTC-1 → `test/e2e/ptc_test.rb`
- REQ-PTC-2 → `test/e2e/ptc_test.rb`
- REQ-GOAL-1 → `test/e2e/goal_test.rb`
- REQ-GOAL-2 → `test/e2e/completion_test.rb`
- REQ-GOAL-3 → `test/e2e/dynamic_loop_test.rb`
- REQ-GOAL-4 → `test/e2e/goal_resume_test.rb`
- REQ-GRAPH-1 → `test/e2e/graph_test.rb`
- REQ-GRAPH-2 → `test/e2e/graph_replan_test.rb`
- REQ-GRAPH-3 → `test/e2e/graph_view_test.rb`

Start each case with a real failure. Use temporary test homes and the existing local fake providers. Run the focused files plain and with runtime type checking, plus the shared validation and regression checks. Keep one failing mutation per requirement and verify the restored worktree.
