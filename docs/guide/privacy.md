# Privacy and security

## What runs without asking

tlruby runs what its rules know is safe **without asking**: reading, listing and
searching, a new file in the project folder outside hidden folders, and a few
commands that change nothing. Every other change or command is shown with its
final arguments and the reason, and you answer "Once", "This session", "Always"
or "No", which is selected first. "Always" is kept in `permissions.json` in your
profile, as a hash of that exact call in that folder. A change of tlruby's own
settings, permissions or credentials by the model is always refused. Without a
screen, a call that needs permission is refused. `--no-approve` ignores the
project's settings; it does not skip these questions.

A text the model reads, such as a web page or a file of a project you do not
know, can steer what it does, so read what you allow.

## The sandbox

Commands of the model can write only inside the project folder where Linux
(Landlock) or macOS (`sandbox-exec`) enforces it. When a command is stopped, you
may allow that one command to run once more without the sandbox; what it
already did may happen twice. tlruby never does that by itself, and allows it
for that one time only. Where the system cannot enforce the sandbox, every
command asks first. `"sandbox": false` in your `settings.json` turns it off; a
project cannot.

The sandbox only limits writing to files, and it is not a guarantee of safety:

- It does not limit what commands read or their use of the network.
- It does not stop changes of a file's mode, owner or times.
- A hard link in the project folder to a file outside it can be written through.
- It does not cover plugins or your own `!` commands.

## Project code and servers

Read project plugins, command hooks and MCP server definitions before saying
yes. Ruby code runs inside tlruby. Hooks and local MCP servers can start
programs with your rights, outside the model's command sandbox. Remote
servers receive the arguments of tools you call. Only install or approve
code you trust.

Trusting a folder's skills and templates does not grant execution. The
project's `.tlruby/plugins/` and `.tlruby/mods/`, its command hooks and its
`.tlruby/mcp.json` definitions need execution consent. A decision is tied to
the profile, project and approved inputs. A change can prompt again. Saying
yes to a server does not grant every call to it. Without a way to ask, a new
project grant is not made.

`--no-mods` skips file plugins; `--no-mcp` skips server connections. The
`disableAllHooks` setting stops external hooks. To remove a saved login,
use `tlruby mcp logout` with the server name. See [Using tlruby](usage.md#mcp-servers).

## The judge

With `"judgeModel": "provider/model"` in your `settings.json`, that model is
asked about a call the rules do not clear. It gets the call with the keys tlruby
knows masked, no tools and no history. Only a confident "safe" runs the call;
anything else asks you. You see the verdict, its reason and its cost. It also
judges a message you type while a command runs, to stop or redirect that
command. Without `judgeModel`, nothing is judged.

## What leaves your machine

Each request sends the conversation to the provider you chose: the system prompt
with your instruction files, your messages, and what the tools read and printed.
With `judgeModel`, its provider gets the judged calls and messages. Commands the
model runs can use the network. `--offline` stops tlruby's other network use,
not that of commands.

## What is kept on your machine

- Sessions, with everything in the conversation.
- The to-do list, inside the session.
- Timer purposes, deadlines, outcomes and the count of automatic starts, in
  the session. With `--no-session`, timers live only until you quit. A timer
  wake sends its purpose to the model, without granting any tool permission.
- The full output of a long command, in a temporary file.
- The error log.
- What you delete. A deleted session or skill is moved whole to `trash/` in
  tlruby's folder and stays there until you remove it.

The files tlruby makes there, and the temporary files, are readable by you
alone.

The files with the full output of long commands are named
`tlruby-bash-<16 characters>.log` in the temporary folder (`$TMPDIR`, or the
system's own). When tlruby starts, it removes yours that are older than 7 days.
A session you continue keeps the files it names for 7 more days. The system may
remove them sooner: where the temporary folder is kept in memory, they take
memory and are gone after a restart of the computer. The model is told so when
it reads a file that is gone.

Long text from other tools uses `tlruby-spill-<16 characters>.log` files
in the same folder, with the same seven-day cleanup. Background commands
write private `tlruby-job-<16 characters>.log` files there, or keep using the
same `tlruby-bash` file when moved from the foreground. A command stops
if its log cannot be written or would exceed 5 GiB. The model gets the file
name and, on completion, the exit status and up to the last 8 KiB of output.
A command can print secrets that tlruby does not know about.

## API keys in output

tlruby replaces the keys it knows with `[redacted]` in the output of commands, in
what plugins say and in the error log.

This has limits:

- It knows only the keys it uses or was given: `--api-key`, `auth.json`,
  `models.json` and the key variables of the providers. **Other keys and
  passwords are not masked.**
- It matches the key exactly. A key that is encoded, cut or changed is not
  found.
- Keys shorter than 8 characters are not masked.
- It does not mask what `read`, `grep` or `find` return, the files you attach,
  what you type or paste, or the answer of the model. A key in those is sent to
  the provider and kept in the session.

Do not put keys where the model reads. Keep them in `auth.json` or the
environment, and remember that commands see the environment.

## Exported files

`/export` and `--export` write a conversation to a file on your machine. Nothing
is uploaded and there is no share link.

- The file holds what the session holds: your messages, the answers, and what
  the tools read and printed, pictures too. It does not hold the system prompt.
- The keys tlruby knows are replaced with `[redacted]`, with the limits above.
  A key that a command in `auth.json` or `models.json` gives is known only once
  a run has asked for it. `--export` runs no command, so it does not take that
  key out, and says for which providers.
- A `.jsonl` file also records the folder the session was in.
- Only you can read the file.

Read the file before you give it to someone.

## The list of sessions

The list of sessions and its windows show the keys tlruby knows as
`[redacted]`: names, first and last messages, and the transcript. The session
file itself is not changed.

## The error log

Errors are written to `logs/errors.jsonl` in your profile, one JSON line each.
The file is rotated at 1 MiB, and one old file is kept.

A line holds the time, the versions of tlruby and Ruby, the system, the
terminal's type and size, the session id, the error with its message and trace,
and the plugin if one failed.

Before writing, tlruby takes out what it can recognize: keys it knows, values of
environment variables named like a key, token or password, common shapes of
tokens, and the data the failing part named.

**Read the file before you send it to anyone.** It can still hold:

- paths, with your user name and your project's names,
- text that an error message quotes in its own way,
- secrets of a shape tlruby does not know.
