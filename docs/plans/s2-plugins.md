# Native plugins and skill regressions

Follow the existing terminal theme, platform accessibility and safe approval defaults. All interface text is English.

## Design and contracts

Use the unchanged later ledger, Q18, Q27, Q39–41 and Q58. PLUGIN-6 is in `2026-12-26-tlruby-background-timers.allium`; `2026-12-26-tlruby-command-names.allium` protects SKILL-8. The other seven observations are in `2026-12-24-tlruby-later.allium`. See the paired contract and test mapping below. Only Ruby plugins provide code, tools and services. Configured commands return verdicts only. No Pi RPC, JS host or Happier; keep the one-off data import. No new slash commands. English notices.

**Existing seams at the initial release.** `Kernel#load` and `Plugin::Context` own tool, hook, service, screen and reverse-disposal registrations. See `test/kernel_test.rb` (`test_an_apply_that_raises_leaves_nothing_behind`, `test_a_plugin_that_others_still_need_is_not_unloaded`). Caller-injected plugins are not file discovery. CLI fires session_start before opening resources; ACP boots separately. `ProjectTrust` is for skills/templates, inherits ancestors and can return trusted if none exist. It must never confer executable trust. Config currently rejects project hooks. EffectSlots can still draw a moving built-in after failure.

## Planned sequence and interfaces

1. **PLUGIN-2 first.** Share `TLRuby::ExecutableTrust.new(home:, agent_dir:).resolve(cwd, kind:, identity:, digest:) { |scope| ... }` with MCP-5. Return `trusted?` and `notices`. Use a locked, atomically replaced, owner-private active-profile `executable-trust.json`. Bind exact canonical project root, kind (plugin, hook or MCP), stable identity and digest; never inherit or accept project-authored grants. Replace the previous digest, not an accumulating allowlist. Capture inert regular-file bytes within canonical roots, including declared local helpers, and effective launch settings (target, arguments, cwd, relevant environment, hooks). Reject path escapes, swapped links, unreadable or ambiguous inputs. Recheck before use, execute the approved snapshot rather than reopening a mutable path, invalidate old callbacks before changed code runs, ask again on any change. No absolute sandbox claim for trusted in-process Ruby.

   Hold first dispatch until protected consent is settled, separate from `TUI::App#ask_trust`. Show origin, command, capabilities and scope; No first, 0.5 s quiet, Esc leaves no grant. No plugin can replace or answer consent/approval. No new grants without a protected owner. With `--no-approve` omit project inputs. Failure leaves the candidate inert and the session usable; never treat an unavailable guard as permission.
2. **PLUGIN-1/3.** One loader for Ruby DSL and class `name`/`apply(context)`. Support the ledger's `~/.tlruby/plugins` for the ordinary default only, active-profile `plugins` and `mods/<name>/mod.rb`, and independently trusted project `.tlruby/plugins` and `.tlruby/mods`. Never cross named profiles or an overridden agent directory. Deduplicate origins, validate identity and contract version, isolate load failures, warn once for missing optional references without basename substitution. Preserve `--no-mods` recovery as specified in Q39–41.

   Wire both CLI::Start and ACP::Agent before first eligible event or request. Recompute `CLI::Choice#tools` and `ChosenTools::Registry#tools` with the policy/MCP owners, respecting explicit inclusion/exclusion, no-tools and no-builtin-tools. Keep hard policy separate. For assistant-authored user mods ask before the first edit per session. At a turn boundary stage replacements, dispose dependent registrations in reverse, preserve scoped state and avoid stale callbacks; restore only still-authorized snapshots. Refresh command, schema and prompt caches once and warn on prompt/tool changes. Dispose on shutdown.
3. **PLUGIN-4.** Parse project hook declarations separately from trusted settings; never weaken `NOT_FOR_A_PROJECT` wholesale. Use the existing Hooks guard and process-group lifetime machinery. One JSON stdin event, no interpolation; validate a single bounded event-specific verdict, not a rewrite. Malformed output, launch/exit failure, timeout or cancellation cannot authorize or complete. Drain bounded pipes and terminate/reap descendants. Coordinate with policy on final rewritten arguments and with the completion loop on failed verification; no allow overrides either. Only user `disableAllHooks` can disable optional hooks. Show command, settings origin, order, timing and errors in `/hooks`, masked and terminal-safe.
4. **PLUGIN-5/6.** Adapt named effect and animate bindings to `Plugin::Screen#effect` and the six existing points, not a second timer. Keep width, 2 ms draw budget, motion-off, reduced motion and SSH caps. On exception use a still built-in at that point until removal; preserve other effects and protected keys. Share one command-owner map across registration/disposal, picker, parsing, follow-ups, resource expansion and native ACP listings. Priority: core > templates > non-shipped skills > plugins > other built-ins > shipped skills; first within tier. Keep `/skill:`, `/prompt:`, `/tlruby:` and `/<plugin>:<command>` stable. Reserve namespaces and protected names including future approval, MCP and tasks. Show displaced origin and long name once. Command collisions do not reject a plugin; duplicate identities and tools remain errors.

## Test plan — not execution evidence

All plugin methods in the packet are proposed except `test_every_name_is_listed_and_calls_what_it_says`. SKILL-1 retains four existing methods in `test/skills_test.rb`; add only `test_a_related_request_offers_metadata_then_reads_only_the_chosen_skill` for the real print-mode read path. Existing `test/e2e/tui_test.rb#test_a_skill_of_the_user_is_offered_to_the_model_and_runs_by_its_name` exercises both aliases. SKILL-2 retains the three existing template/follow-up cases there; add the refused-shadow and deleted-template regressions. Preserve `test/prompt_templates_test.rb#test_quoted_arguments_fill_their_places` and `test_what_an_argument_or_default_holds_is_not_filled_in_again`. Avoid rewriting existing resource loaders.

In the isolated test environment, run each new failing case first via `bin/test --only=METHOD FILE`, then its JSON ref and affected kernel, resource and screen suites with `bin/test` and `bin/test --rbs`. Use temporary profiles, actual Ruby files, local command children, the existing TUISession/FakeLLM harness and native ACP fixture. Capture observed requests, side-effect markers, terminal rows, child exit and timings; do not stub the loader, resolver, pipeline or renderer.

## Skill selectors (second part of F09)

**Evidence.** SkillSettings::PATTERN already distinguishes filters from paths; `.listed` rejects all of them. Skills.load searches trusted project sources before user sources, then shipped skills. Both user and project explicit paths have origin :listed. Never infer ownership from that symbol alone.

**Safe selector grammar.** Keep literal paths relative to their settings file as today. Apply filters to already eligible candidates in that settings scope only, not as filesystem glob roots. Match slash-free selectors to skill names, slash paths to root-relative skill paths (e.g. old/keep for old/keep/SKILL.md). Bare positive globs select a subset; otherwise start included. Leading ! or - excludes and + re-includes; last matching rule wins within the scope. * and ? stay within one segment; old/** covers descendants. Document examples and malformed selectors. Use bounded matching, no shell or unrestricted directory globbing.

**Plan.** Separate rules from literal roots at parse time; carry scope through Skills discovery, filter before name winners and keep realpath deduplication. Respect ignore rules, resource trust, hidden/off states and no-skills; selectors neither traverse new roots nor change deletion eligibility, project consent or built-in command priority. Retain existing negative cases in `test_what_is_left_out_is_named_with_the_reason`, replacing only the obsolete unsupported-pattern expectation. Other mapped tests are new. Check `SkillManager#reload` and `CLI::Live#skills_closed`: manager.changed? compares against a snapshot taken **after** initial reload; compare the previously offered prompt before adoption if the refresh test proves stale. Reuse `offer_resources` and next-turn `apply_prompt`, never change an in-flight prompt. Run trust, skill-window and command-collision regressions with the plugin packet.

## Task 1 — Load Ruby plugins and skills with scoped user consent

Contract: `docs/requirements/s2-plugins.allium`. Ledger: `docs/requirements/s2-plugins.ledger.json`.

Do not evaluate project code during discovery. Check the active profile and canonical source at dispatch. Unavailable or declined consent must not prevent a usable session. Command hooks are registrations, not an additional scripting language or a bypass of built-in policy. Never weaken effective approval, sandboxing or slash command ownership. Run regressions on all prior job and timer behavior before integrating.

- REQ-PLUGIN-1 → `test/e2e/plugins_test.rb`
- REQ-PLUGIN-2 → `test/e2e/plugins_test.rb`
- REQ-PLUGIN-3 → `test/e2e/plugins_test.rb`
- REQ-PLUGIN-4 → `test/e2e/command_hooks_test.rb`
- REQ-PLUGIN-5 → `test/e2e/plugin_effects_test.rb`
- REQ-PLUGIN-6 → `test/e2e/command_names_test.rb`
- REQ-SKILL-1 → `test/skills_test.rb`
- REQ-SKILL-2 → `test/e2e/tui_test.rb`
- REQ-FOLLOW-19 → `test/skills_test.rb`

Start each case with a real failure. Use temporary test homes and the existing local fake providers. Run the focused files plain and with runtime type checking, plus the shared validation and regression checks. Keep one failing mutation per requirement and verify the restored worktree.
