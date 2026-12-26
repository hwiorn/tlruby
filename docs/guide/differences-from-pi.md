# Differences from Pi

tlruby aims to behave like Pi's coding agent. It is a separate program, written
in Ruby. It keeps its data in `~/.tlruby` and in a project's `.tlruby/`, and
does not write to `~/.pi` on its own.

## Not there

- Subscription logins. API keys only.
- Providers that speak other APIs than the three in
  [Models and API keys](models.md).
- TypeScript extensions, packages and Pi's commands such as `pi install` or
  `pi config`.
- MCP, and the RPC mode `--mode rpc`.
- Themes of your own, and `--theme`.
- Completion of `@file` in the input box.

An option or command of Pi that tlruby does not have is an error that names it.
`-ne`, `--no-extensions`, `--no-themes` and `--no-mcp` are accepted, as there
is nothing for them to turn off.

## Other behaviour

- `-r` takes a value: a session.
- A broken settings file of yours stops tlruby.
- A project's settings cannot say where requests go or add tools that change
  things. It can only tighten limits and retries.
- A project's `SYSTEM.md` and `APPEND_SYSTEM.md` are not loaded.
- A session is locked while it is open.
- `edit` refuses a file that is not UTF-8, and does not damage it.
- A run that gets the same tool results again and again is stopped.
  `limits.tokens` and `limits.seconds` can stop it too.
- More names of instruction files are read, with size limits.
- Messages you type while the model works all go with the next request. Pi
  gives it one at a time by default.
- The default system prompt says how to work, and tlruby adds short notes behind
  the conversation. See [Instructions](instructions-and-skills.md).

## Added

- `/todo` and a to-do tool that keeps a run going.
- `/usage`, `/status`, `/rewind`, `/hooks` and a window for skills.
- Ctrl+R searches earlier input. `?` shows the keys.
- Profiles, and an import from Pi.
- Lines that a screen cut are joined again when you paste them.
- A copy button on messages.
- `--acp` for editors.
