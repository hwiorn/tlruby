---
name: review
description: Review code changes for real problems without changing any file. Takes the uncommitted changes, or the commit, branch or files named after the command.
disable-model-invocation: true
---
# Review

Find the real problems that a change introduces. Report them and fix nothing.

## What to review

- Text after this skill block names the target: a commit, a branch, files, or what to look for.
- With no target, review the uncommitted changes: `git status --porcelain`, `git diff`, `git diff --cached`,
  and every untracked file.
- For a commit use `git show <commit>`. For a branch use `git diff <base>...<branch>`, where `<base>` is the
  branch it started from.
- If there is nothing to review, the target cannot be found, or there is no repository and no file is named,
  say so and stop.

## How

1. Read the whole change before you judge any part of it.
2. Read the code around each change: the function it is in, its callers, what it calls, and its tests.
3. Read the project's instructions (AGENTS.md, CLAUDE.md) and hold the change to them.
4. Confirm each suspicion in the code. Run a command only if it changes no file.

Do not edit, create, delete or format any file. Do not commit, check out, stash or reset.

## What counts

Report a problem only if the change introduces it and you can say when it goes wrong: a bug, lost or corrupted
data, a security hole, a broken caller or format, an unhandled error, a race, a serious slowdown.
Leave out what was wrong before the change, matters of style, praise, and guesses you could not confirm.

## Report

List the problems by severity, worst first. For each one give:

- the severity (critical, high, medium or low) and a title of one line
- `file:line`
- when it goes wrong: the input, the state or the order of events
- why, from the code

If you find no real problem, say so plainly. In every case, end with what you could not check, such as tests
you did not run or code you could not see.
