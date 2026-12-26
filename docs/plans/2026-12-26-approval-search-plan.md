# Approval search quiet period

Contract: `docs/requirements/approval-search.allium`. Ledger: `docs/requirements/approval-search.ledger.json`.

## Design

`Popup::Approval#key` hands every key to the question while the search of the window is open, and the
time since which the window has been quiet stays as it was. So the Enter that follows the Esc closing
the search can approve at once.

The fix: when a key closes the search, the quiet period starts again at that moment. All ways to close the
search of a window on top go through `Popup#key`, so this one place covers typed and pasted text.

## Requirement to task

| Requirement | Task |
|---|---|
| REQ-SEARCHQUIET-1 | 1 |
| REQ-TUI-12 (stage 1 navigation regression) | 1 |

## Task 1

1. Run the two regression tests in `test/tui/approval_test.rb` and see them fail.
2. Change `Popup::Approval#key` in `lib/tlruby/tui/approval.rb`. No signature changes, so the RBS stays.
3. Verify with the ordinary run, the RBS runtime check and `bin/check types`.
4. Check the other Esc regression (REQ-TUI-12, CI 51957830074): wait for both
   the current answer and the completed turn before sending Esc for navigation.
   While a reply is still streaming, Esc interrupts it instead.

The L2 recheck uses the recorded failing output from before the fix. Running
the two new tests against the original implementation on 3711082 reproduced
both failures. The runtime check covers both the dialog and the PTY session.
