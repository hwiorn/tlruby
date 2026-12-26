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
- `/<name>` is a prompt template's before a skill's, also with `-p`. There a
  core command's name is sent as typed.
- A session is locked while it is open.
- The search of the session list puts the best matches first. It treats your
  first message as the title of a session without a name, shows where a
  conversation matched, and searches a called skill as what you typed.
  Scattered letters do not run over your home folder's part of a path.
- A deleted session goes to `trash/` in your profile, not through the `trash`
  command. In the list of `-r`, Ctrl+D leaves; Ctrl+Backspace deletes there.
- `edit` refuses a file that is not UTF-8, and does not damage it.
- A run that gets the same tool results again and again is stopped.
  `limits.tokens` and `limits.seconds` can stop it too.
- More names of instruction files are read, with size limits.
- `/export` and `--export`:
  - There is no share command and no link to a web page. Nothing is uploaded.
  - The HTML page has no script, so no search, no tree view and no switches.
  - The system prompt and the tool definitions are not in the page. Pi puts
    them in.
  - The keys tlruby knows are taken out, and only you can read the file.
  - An existing file is refused. Pi replaces it.
  - An ending other than `.html` or `.jsonl` is refused. Pi writes HTML.
  - Missing folders are not made.
  - `--export` also takes a session id and writes `.jsonl`. Pi takes a file and
    writes HTML.
  - The default name starts with `tlruby-session-`.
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
- `/prompt:<name>` calls a prompt template, as `/skill:<name>` calls a skill
  ([Names that clash](instructions-and-skills.md#names-that-clash)).
- A template or a skill of yours can replace a built-in command that is not core,
  and `/tlruby:<name>` still calls the built-in one. Pi has no such prefix and
  lets nothing replace its commands.
- The list under `/` and `/skills` show the whole description of the chosen
  entry, what it is and how to call it.
- A copy button on messages.
- `--acp` for editors.
