---
name: commit
description: Commit the files of the current piece of work in the repository's own message style, without pushing. Text after the command is a hint for the message.
disable-model-invocation: true
---
# Commit

Commit the files of this piece of work and nothing else. Text after this skill block is a hint: which work it
is, or what the message should say.

## Look

1. `git status --porcelain`
2. `git diff` and `git diff --cached`, and read each untracked file you may commit.
3. `git log -10` for the style of the messages.

## Choose the files

- Stage only the files of this piece of work, each by name: `git add <path> ...`.
  Never `git add -A`, `git add .` or `git commit -a`.
- Leave unrelated changes as they are: do not revert, stash or delete them. If unrelated changes are already
  staged, name your files in the commit as well (`git commit -- <path> ...`), so that the others stay out.
- If you cannot tell whether a file belongs to the work, ask.
- Do not stage likely secrets: `.env` files, private keys, tokens, passwords, credential files, or a value in
  a diff that looks like one of these. Warn the user, naming the file and why, without printing the value.
  If such a file is already staged, unstage it and say so.
- If there is nothing to commit, say so and stop.

## Commit

- Write the message as the log does: language, prefix, capitals, length, body. With no history, use a short
  subject in the imperative.
- Say what changed and why. Add no signature or trailer that the repository's instructions do not ask for.
- Unless the user asked for it, never push, amend, rebase, reset, rewrite history, or skip hooks
  (`--no-verify`).
- If a hook fails, there is no commit. Report it, or fix its cause, stage again and make a new commit.
  Never amend the commit before it and never get around the hook.
- At the end, show the commit (`git log -1 --stat`) and say what you left uncommitted.
