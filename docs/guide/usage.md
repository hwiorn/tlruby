# Using tlruby

## Ways to run

| Command | What it does |
|---|---|
| `tlruby` | Opens the full screen |
| `tlruby "fix the failing test"` | Opens the full screen and sends that first |
| `tlruby -p "what does this project do?"` | Prints the answer and exits |
| `tlruby --mode json "..."` | Writes one JSON event per line |
| `tlruby --acp` | Serves an editor. See [Editor integration](editor-integration.md) |

Without a terminal on input or output, tlruby works as with `-p`.

The folder you are in is the folder tlruby works on. `bin/tlruby` of a checkout
works from any folder too: it loads the gems of the checkout, not those of your
project. The commands the model runs get your environment as you had it. To
type only `tlruby`, link it into a folder of your `PATH`:

```sh
ln -s /path/to/tlruby/bin/tlruby ~/.local/bin/tlruby
```

```sh
git diff | tlruby -p "Review this change"
tlruby -p @notes.txt "Summarize these notes"
tlruby @screenshot.png "What is wrong in this picture?"
```

`@path` puts a file into the first message. Text from a pipe, the files and the
first message are sent together. Each further message follows on its own.

The exit status is 0 after an answer and 1 after an error. Ctrl+C in print mode
gives 130.

## The input box

- Enter sends. Shift+Enter or Ctrl+J starts a new line. A backslash and then
  Enter starts a new line too, for terminals that cannot tell Shift+Enter.
- Up and Down walk through what you sent before. Ctrl+R searches it.
- The box does not complete `@file` names.
- Ctrl+G opens the text in `$VISUAL`, else `$EDITOR`, else `nano`.
- `?` in an empty box shows every key in a window. See [Keys](keys.md).

## While the model works

- Enter sends a message that steers the run. The model gets it after its
  current step. All that waits goes with the same request, in the order you
  typed it, and a later message wins over an earlier one.
- Alt+Enter queues a message for after the run. These go one at a time.
- Alt+Up takes queued messages back into the box.
- Esc stops the run. Queued messages come back into the box.
- Ctrl+C clears the box. A second press within two seconds quits.

With the `todo` tool on, the model is told what to do with a message that comes
into the work: add a new wish to the list and finish both, answer a question and
go on, change the list when you change direction, and stop when you say stop.
After a stop it sets the list to paused. tlruby then does not push it on. Say
`go on` to take the work up again.

## Commands

Type `/` to see them. Under the list stands the whole description of the chosen
one, on at most three lines, with what it is (built-in, skill, prompt template),
how to call it and the file it comes from. Where the row in the list already
shows the whole description, it is not repeated and its line stays blank. A
window that is too low shows the list alone. `/skills` does the same for its
skills.

Enter completes a value you typed in part, such as the level of `/thinking`; a
second Enter sends it. A value you typed in full is sent by the first Enter.

| Command | What it does |
|---|---|
| `/model` | Choose a model, or name one as `/model provider/model` |
| `/thinking <level>` | Change how much the model thinks |
| `/resume` | Open another saved session |
| `/new` | Start a new session |
| `/name <name>` | Name the session |
| `/tree` | Move to another point of the conversation, also on another branch |
| `/fork` | Make a new session from one of your earlier messages |
| `/rewind` | Go back to before one of your messages. Files on disk are not changed |
| `/compact [instructions]` | Summarize the older part of the conversation now |
| `/todo [text]` | Add a to-do item, or edit the list |
| `/tasks` | Inspect running and finished commands and timers, or stop one |
| `/bug [summary]` | Open a pre-filled GitHub issue with session context and environment details |
| `/goal [objective]` | Start, inspect, resume, or stop a durable autonomous goal |
| `/loop [schedule]` | Run a recurring interval or bounded-count loop |
| `/timer <duration> <task>` | Give the model a task once, after a time such as `5min` or `1h`; `/timer status` lists what waits |
| `/skills` | Show your skills, switch or delete them |
| `/hooks` | Inspect registered hooks |
| `/mcp` | Inspect servers, connections and tools. See [MCP servers](#mcp-servers) |
| `/usage` | Tokens, cost and the room left in the context |
| `/status` | Version, profile, model, key source, session, files in use and clashes of names |
| `/copy` | Copy the last answer |
| `/export [path]` | Save the conversation to an HTML or `.jsonl` file. See [Sessions](sessions.md#save-a-conversation-to-a-file) |
| `/theme` | Choose light, dark or system. See [Themes](themes.md) |
| `/quit` | Leave |

Skills and prompt templates add commands of their own. See
[Instructions and skills](instructions-and-skills.md).

## Tasks and timers

Open `/tasks` even during a turn. Use the arrows to select work. Press Enter
for details, x to stop the selected task, or Esc to go back. For a command,
PgUp and PgDn scroll the output, / searches it, and c shows the whole command.
A finished task stays in the list with its outcome.

After approval, the model can start a sandboxed command in the background.
While a model command runs in front, press Ctrl+B to move it to the
background without starting it again. This also happens after 120 seconds
unless the model sets another positive deadline of up to 600 seconds.
The command keeps its sandbox and the output it has already written.

When a background command finishes, the model gets its exit status and the
last part of the output. This can start another turn even if you have not
sent a message. In print mode, tlruby waits for background commands and
stops each after 600 seconds in the background. Leaving a session stops
its commands. Reopening a session does not restart them.

Set `"background": false` in your own settings to refuse background starts
and stop commands at their foreground deadline. Unsandboxed commands cannot
move to the background. These settings do not apply to your `!` or `!!` lines.

A timer wakes the conversation once. It does not run a command on its own.
An overdue timer can wake the model when your computer resumes. After you
quit, no timer runs in the background. When you reopen that session, choose
Yes to resume saved timers. No or Esc leaves them paused. After 20 automatic
starts, send a new message to continue.

## Tools

| Tool | What it does | On by default |
|---|---|---|
| `read` | Reads a file or an image | yes |
| `bash` | Runs a command | yes |
| `edit` | Replaces text in a file | yes |
| `write` | Writes a file | yes |
| `todo` | Keeps a to-do list | yes |
| `timer` | Schedules one delayed follow-up | yes |
| `ask` | Asks you a question with choices | yes |
| `grep` | Searches file contents | no |
| `find` | Finds files by name | no |
| `ls` | Lists a folder | no |

```sh
tlruby --tools +grep,+find,+ls        # add to the default tools
tlruby --tools read,grep,find,ls      # only these
tlruby --exclude-tools write,edit     # all default tools but these
tlruby --no-tools                     # none
```

The `defaultTools` setting does the same for every start.

A call that the rules do not clear is shown with its final arguments and the
reason, and you answer "Once", "This session", "Always" or "No", which is
selected first. On the screen, the question answers only after half a second
without typing, so keys you were still typing go to the input box. Esc answers
"No". A command that would run without the sandbox offers only "Once" and "No".
Without a screen, such a call is refused. See
[Privacy and security](privacy.md).

When the model asks you a question with
`ask`, choose one of its choices or write your own. When it allows several,
Space marks and unmarks a choice, and Enter on a choice sends the marked ones;
it does nothing while none is marked. What you write yourself is sent with the
marked choices, or alone. Esc leaves the question unanswered. Without a screen,
and in `--acp`, the model is told that it cannot ask.

`edit` refuses a file that is not valid UTF-8, and leaves it as it was.

When text from a tool exceeds 12 KiB, tlruby saves it in a private temporary
file and gives the model a preview. If `read` is enabled, the model can ask
for a page starting at `byteOffset`. If the file cannot be saved, the tool
reports the problem instead of giving a path. Images are handled separately.

## Your own commands: ! and !!

Start a line with `!` to run a command yourself:

- `!git status` runs it. When it has ended, the command and its output go to the
  model, which answers at once. While the model is at work they wait for your
  next message, as they do after a command you stopped.
- `!!cat notes.txt` runs it and keeps it from the model. The session file still
  keeps it.

The command runs without a terminal. A program that takes over the screen is
stopped. A password prompt cannot be answered. One command runs at a time. Esc
stops it.

`!` commands are yours: tlruby does not ask about them, and the sandbox does not
cover them.

## Paste

- A paste of more than 10 lines or 1000 characters shows as a short marker such
  as `[paste #1 +40 lines]`. The whole text is sent.
- Lines that a screen cut at its width are joined again. One undo brings the
  cut lines back. Turn this off with the `joinPastedLines` setting.
- Ctrl+V takes an image, files or text from the system clipboard. Dropping an
  image file attaches it too.
- A model that cannot read images gets a warning first.

Over SSH, Ctrl+V first uses a forwarded display's clipboard if available.
Otherwise on Unix it checks whether your terminal supports OSC 5522 and
requests **only an image**. Your terminal may ask for permission. Esc cancels
the request. For text, or if the terminal does not support image reads, use
your terminal's paste key. If a reply stops mid-transfer, tlruby discards
input until the reply ends. Press **Ctrl+G** when prompted to resume typing.

An attached picture appears as `[image #1]` in the editor. A small preview
appears above the editor when there is room on supported kitty, iTerm2 and
sixel terminals. Without graphics, including inside tmux and screen, the
marker still represents the same attachment. Removing the marker removes
the picture; undo brings it back.

## Long conversations: /compact

When the context window is nearly full, tlruby asks the model for a summary of
the older part and goes on with that. The newest part stays as it was. The
session file keeps every message.

`/compact` does this now. You can add what to keep, for example
`/compact keep the list of open bugs`. A summary is a request to the model and
costs tokens. See `compaction` in [Settings](settings.md).

## To-do list: /todo

The model keeps a list of its steps with the `todo` tool. It is shown above the
input box. Alt+T hides or shows it.

- `/todo write the tests` adds an item of yours. The model is told.
- `/todo` alone opens the list. Space changes the status, `a` adds, `e` edits,
  `d` deletes, `K` and `J` move, Esc closes.

While items are open, tlruby asks the model to go on when it stops. It does not
do so after you stop it, at a limit, when the reply asks you something, or while
the list is paused. It gives up when nothing moves. The `todo.continue` setting
turns this off. The list is kept in the session.

## Ruby plugins and hooks

A Ruby plugin can add tools, commands and hooks. Put a trusted file in
`plugins/` under your profile, or use `mods/<name>/mod.rb` there. The default
profile also looks in `~/.tlruby/plugins/`. For a file elsewhere, list its
path in the `plugins` setting. Use `--no-mods` to skip file plugins.

A hook runs at an event. `/hooks` shows hooks by event and where each comes
from. Select one to inspect it. Built-in checks stay on when you set
`disableAllHooks` to `true`. That switch is not a sandbox for plugin code.

You can also run a command at `SessionStart`, `PreToolUse` or `Stop`. For
example, in your profile's `settings.json`:

```json
{
  "hooks": {
    "PreToolUse": [{
      "matcher": "bash",
      "hooks": [{"type": "command", "command": "/opt/checks/check-bash", "timeout": 5}]
    }]
  }
}
```

Use the path of a program you trust. It reads one JSON event on standard
input. For `PreToolUse` it writes only a verdict, for example:

```json
{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"Check the destination."}}
```

The decisions are `allow`, `ask` and `deny`. A hook that prints no decision, or
fails, refuses the call. A hook cannot grant permission in place of the user. The timeout is in seconds, 10 by default. Review
[project code](privacy.md#project-code-and-servers) before enabling it.

## MCP servers

A Model Context Protocol (MCP) server supplies tools. Add only servers you
trust. These examples show two alternatives, a local program and an HTTP
endpoint. Replace the example paths and addresses with yours.

```sh
tlruby mcp add local -- /opt/tools/server
tlruby mcp add docs --url https://tools.example.org/mcp
tlruby mcp list
tlruby mcp login docs
tlruby mcp logout docs
tlruby mcp remove docs
```

The commands use your profile's `mcp.json`. To select another existing
profile, use `tlruby mcp --profile work list`. Listing the definitions does
not start them. For a server that needs a login, use the browser it opens.
Log out to forget the local login.

In a session use `/mcp` to inspect connections and tools, enable or disable a
server, reconnect or manage a login. `/mcp reconnect local` retries a named
server. Tool names include the server: for example, `mcp__local__lookup`.
A changed set of tools takes effect at the next user message, not halfway
through the current answer. Use `--no-mcp` to skip all MCP connections.

Project definitions belong in `.tlruby/mcp.json`. As in your profile, the
top-level `mcpServers` object maps each server name to a definition with a
`command` and optional `args` and `env`, or a `url`. A project's permission to
start a server is [separate](privacy.md#project-code-and-servers) from
permission to use its tools.

## All options

`tlruby --help` prints these.

| Option | What it does |
|---|---|
| `-p`, `--print` | Answer and exit |
| `--mode <text\|json>` | Text output (default) or one JSON event per line |
| `-c`, `--continue` | Go on with the newest session of this folder |
| `-r`, `--resume [<session>]` | Choose a session, or open the named one |
| `--session <path\|id>` | Open a session by file or by id |
| `--session-id <id>` | Open this folder's session with the id, or create it |
| `--fork <path\|id>` | Copy a session into this folder and go on with the copy |
| `--session-dir <dir>` | Keep and look for sessions in this folder |
| `--no-session` | Do not save the session |
| `--profile <name>` | Use that profile |
| `--import-pi` | Choose what to import from Pi's folder, then exit |
| `--export <session> [path]` | Save a saved session to an HTML or `.jsonl` file, then exit |
| `-n`, `--name <name>` | Name the session |
| `--provider <name>` | `anthropic` or `openai`. Needs `--model` |
| `--model <pattern>` | A model id or `provider/id`, with an optional `:<thinking>` |
| `--api-key <key>` | API key. Others can see it in the process list |
| `--thinking <level>` | `off`, `minimal`, `low`, `medium`, `high`, `xhigh` or `max` |
| `--system-prompt <text>` | Replace the system prompt with a text or a file |
| `--append-system-prompt <text>` | Add a text or a file to it. Can be repeated |
| `-nc`, `--no-context-files` | Leave out `AGENTS.md`, `CLAUDE.md` and such |
| `-ns`, `--no-skills` | Use no skills, those of the `skills` setting included. `/skills` says they are off |
| `-np`, `--no-prompt-templates` | Use no prompt templates |
| `-t`, `--tools <names>` | Offer only these tools, or `+name` and `-name` |
| `-xt`, `--exclude-tools <names>` | Do not offer these tools |
| `-nt`, `--no-tools` | Offer no tools |
| `-nbt`, `--no-builtin-tools` | Offer no built-in tools |
| `-na`, `--no-approve` | Ignore the project's `.tlruby/settings.json` |
| `-a`, `--approve`, `--bypass`, `-y` | Skip the questions before tool calls and approve them all |
| `--offline` | Do nothing on the network besides asking the model |
| `--verbose` | Say which model, key source and instruction files are used |
| `--use-theme <name>` | `system`, `light` or `dark`, for this run |
| `--no-mods` | Skip Ruby file plugins |
| `--no-mcp` | Do not start or connect to MCP servers |
| `--tui-mode regular` | Use the terminal's own scrollback. See [Regular terminal mode](screen.md#regular-terminal-mode) |
| `--no-auto-fold-tools` | Do not fold or group finished tool calls |
| `--no-banner` | No banner on a new conversation; for a program that starts tlruby. [The start picture](screen.md#the-start-picture) |
| `--acp` | Serve an editor over the Agent Client Protocol |
| `-h`, `--help` | Show the help |
| `-v`, `--version` | Show the version |
| `--` | Take everything after it as messages and files |

`-r` takes a value. The word after it is always the session, never a message.

An option that tlruby does not have is an error that names it. `--mode rpc` is
an error too: to connect an editor or another client, use `--acp`. `-ne`,
`--no-extensions` and `--no-themes` are accepted and do nothing:
there is nothing for them to turn off.
