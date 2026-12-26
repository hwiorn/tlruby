# Stage 2 policy packet — TLRUBY-RELEASE-123

Use the existing terminal theme, safe popup defaults and English prompts.

## Design and contract before implementation

Supplement to Q53–55, Q57 (design interview:618–627,656–662) and the five unchanged later-ledger observations. Task 1 covers REQ-APPROVE-1, REQ-SANDBOX-1, REQ-JUDGE-1, REQ-ASK-1 and REQ-STEER-3. Contract: `docs/requirements/s2-policy.allium`. Ledger: `docs/requirements/s2-policy.ledger.json`. No new slash commands. English UI. Native tlruby CLI/ACP, not Pi RPC, JS or Happier; preserve one-off import.

**Existing at 911e958:** CLI::Start and ACP boot via CLI.boot → ChosenTools → Tools::Pipeline. Pipeline#prepare validates **before** tool_arguments and tool_call rewrites; #gate collects boolean plugin questions. The app and ACP already answer them; Popup::Approval defaults to No and rearms its 0.5 s quiet time on leaving search. Bash#run builds `[SHELL, "-c", command]`; ProcessGroup owns setsid, exec, pipes and teardown. ShellLine::Command subclasses Bash for manual !/!!. Agent::Loop#steer queues for the next request. None of those seams supplies the proposed policy, confinement, classifier or model question.

## Planned sequence and ownership

1. **APPROVE — pipeline owner.** Wire a session-scoped policy in both boot paths, independent of optional hooks. Keep the existing plugin asker contract. Honor every hard denial before questions. After all rewrites, revalidate the effective LLM::ToolCall, make a private immutable snapshot, derive changed_path from it, then decide before executing. Show effective tool, exact argument boundaries (including shell program and literal script), cwd, reason and scope with key masking and visible control escapes. Never split shell text or classify by a leading word. Pass the same operation to execution; retain the original transcript separately. Inside the FileQueue turn recheck cancellation and target identity, refusing changed paths before mutation. Late hooks cannot substitute arguments. No prompt while holding the writer lock.

   Safe rules need no judge. Hard blocks (including a model modifying its own grant store) beat every grant and verdict; an explicit hook question remains mandatory. Otherwise use exact scoped permissions, then judge unknowns, then ask. Deny first; allow once, this session, always, or refuse. Preserve search, typing, paste and quiet protection. Bind to profile, session as applicable, canonical workspace, tool and final operation, not prefixes or masked display text. Never store plaintext secrets. Recheck session/call generation before consuming or saving a decision. Use Config's user side only, NOT_FOR_A_PROJECT and a private locked atomic update; SettingsEdit normally follows symlinks, so reject redirected/unsafe owner or project-controlled targets for this sensitive write. Save failure refuses visibly. `--no-approve` ignores project settings; it is not an approval bypass. ACP session/request_permission must map only an offered explicit choice, never promote boolean allow beyond once. Missing UI, invalid/cancelled reply or disconnected client denies. Replace obsolete first-run notices.

2. **SANDBOX — Bash owner.** Pass model origin and policy as trusted construction context, never as model arguments. Keep manual ShellLine::Command distinct. Wrap an argv array at Bash#run, not a second shell string; retain ProcessGroup, cwd, timeout, environment hygiene, cancellation and output limits. Resolve trusted absolute launchers, never project PATH. Default on for Linux/macOS; only explicit user configuration may disable it.

   Linux: probe an installed Landlock-capable system launcher (e.g. setpriv with the required Landlock controls) independently of user namespaces. Require actual enforcement of write, truncate, create, delete and cross-directory changes. An optional working bubblewrap backend uses a read-only root with the canonical workspace writable, not a broad home or temp bind. Do not depend on user namespaces on a shared development container or request elevated privileges. macOS: probe system sandbox-exec with a fixed deny-outside-write profile and parameterized canonical workspace, not interpolated policy text. For either backend check real inside success and outside refusal with a writable sibling in an isolated temporary fixture; cache only proven capabilities. No backend or setup failure means a visible warning and **fresh explicit one-command** unsandboxed permission or refusal, not bare-shell fallback. Never call this network, read, malicious in-process plugin or general VM isolation.

   Surface the confined failure and reason. Do not trust stderr as proof of a sandbox violation or replay a failed command automatically. A separate, one-use outside retry must show the unchanged operation and warn that partial effects may repeat. Recheck denials, identity and cancellation; never cache that exception or carry it into jobs. Preserve wrapper/child exit and signal ownership.

3. **JUDGE — shared client owner.** Use user-selected provider/model only, Config#connection, kernel llm_clients.build, a separate tool-free LLM::Request and client.stream. Do not repurpose Loop#judge, which controls completion. Send bounded masked structured data, not keys, instructions from the command, tools or history. Require a strict verdict, confidence and bounded reason. Only confident safe can clear ambiguity; confirm/risky, unavailable, invalid, low-confidence, tool output or timeout ask instead. Cancel obsolete requests. Use one bounded attempt, account reported or estimated usage once against actual model/budget, including billed failures. Extend Usage.paid/by_model with a distinct custom usage entry like compaction; no judgment text in model context. Show masked verdict, reason and cost, preserving unknown vs zero.

4. **ASK — TUI owner.** Register the question tool through the actual selected-tools filter (Config, CLI defaults, Choice#tools, CLI.boot); respect explicit exclusions. Validate choices, use one active app popup/input owner with Picker/Checklist/editor primitives, not Asking.open's pre-session event loop. Return Tools::Result to its own call ID; distinguish single/multiple/free text, unanswered Esc and immediate unavailable headless. A model choice is not an authorization. Serialize concurrent dialogs, detach abort listeners, reject late replies and prevent automatic continuation while awaiting input.

5. **STEER — loop owner.** Queue original input once via TUI::Waiting#steer and Loop#steer. Asynchronously classify eligible input using the judge transport with a separate closed verdict set. Bind to session, turn, live model command and queued message identity. On confident stop/redirect signal only that command through a child cancellation signal at Loop#report, not the parent Cancel. Show why, retain the interrupted result and deliver promptly at the safe tool boundary. Never interrupt an edit/write. Suppress stale, withdrawn and duplicate outcomes. Additional, failed or uncertain input stays FIFO; Alt+Enter stays deferred. Preserve explicit pause against todo, goal and timer auto-wakes.

## Integration and executable proof proposal

One integrator owns shared CLI/config/ACP and signatures; serialize edits there. Jobs inherit the confined launch and command ownership; timer work awaiting human permission parks without running. MCP/plugin hooks use the final policy and distinct executable trust; children/PTC inherit no broader rights. Harness read-revision checks share the in-queue recheck. Trusted Ruby code is not sandboxed by a tool gate.

Write RED tests first in the listed refs; register readiness before production edits, add RBS before code, then rerun each under ordinary and runtime typing. Use disposable HOME/profile and ScreenFolder, TUISession#with_screen, FakeLLM.tlruby for print/JSON, ACPApp fixtures and real sentinels, never mocked policy or OS denial. The planned CLI.run plugin fixture follows test/support/tlruby_asking. Use FakeLLM's silent/invalid replies and inspect recorded requests. Extend the existing steering wait/go fixture; synchronize on actual process and screen events, not sleeps. On Linux and macOS record backend, positive/negative controls and unsupported behavior separately; a warning-only VM run is not proof of confinement.

Example invocations from the implementation checkout (one command at a time):

    bin/test test/e2e/approval_policy_test.rb
    bin/test test/e2e/sandbox_test.rb
    bin/test test/e2e/judge_test.rb
    bin/test test/e2e/model_question_test.rb
    bin/test test/e2e/steering_test.rb
    bin/test --rbs --only=test_the_model_shell_can_write_only_in_the_project test/e2e/sandbox_test.rb
    bin/check types
    bin/check plain
    bin/check nested-units
    bin/check nested-screens

Retain tool_pipeline, tools/bash, tools/process_group, tui/approval, acp and steering regressions. Prove each ID with a targeted mutation (pre-rewrite verdict, omitted wrapper, fail-open classifier, crossed call ID, parent cancellation); restore and rerun. Keep the four-layer receipts, independent review and deployment gates separate.
