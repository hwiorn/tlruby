---
name: init
description: Look through the project and write AGENTS.md, or add what is missing to the AGENTS.md or CLAUDE.md that is there.
disable-model-invocation: true
---
# Init

Write down what an agent has to know to work in this project. Text after this skill block says what to pay
most attention to.

## First

Look for `AGENTS.md` and `CLAUDE.md`, here and at the root of the repository.

- If either one exists, never overwrite it and do not start a second file. Read it, then propose precise
  additions as small changes with the edit tool, each at the place it belongs. Do not use the write tool on it,
  and do not delete or reword what is there. If something in it is wrong, say so in your answer.
  If nothing is missing, say so and change nothing.
- If neither exists, write `AGENTS.md` at the root of the repository, or here if there is no repository.

## Look

Read the README and docs, the manifest and build files, the CI workflows, the tests, the linter and formatter
settings, `git log` for the style of commit messages, and enough of the source to see how it is put together.

## Write

- what the project is, in a line or two
- how to install, build, run, test (the whole suite and one test), lint and check types
- the layout: which folder holds what
- conventions that one file does not show
- traps: generated or vendored files not to edit by hand, services or settings the tests need

## Rules

- Only facts found in the project. No generic advice, such as to write tests or to use clear names.
- Check a command where that is cheap and harmless, such as a help text, a list of tasks or one fast test.
  Do not install, deploy, publish, migrate or use the network to check one. Say which you did not run.
- No secrets and no personal data.
- Keep it short, with headings and lists.

At the end, say what you wrote and what you could not find out.
