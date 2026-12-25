# Sessions

tlruby saves each conversation as it happens, in
`~/.tlruby/agent/sessions/`, in one folder for each project folder. The files
are yours alone to read.

A session file holds what you typed, what the model answered, and what the
tools read and printed. See [Privacy and security](privacy.md) before you share
one.

## Go on with a session

| Command | What it does |
|---|---|
| `tlruby -c` | The newest session of this folder |
| `tlruby -r` | Choose from a list |
| `tlruby --resume <id>` | By file, full or partial id, or name |
| `tlruby --session <path\|id>` | By file or id |
| `tlruby --session-id <id>` | This id in this folder, made if new |
| `tlruby --fork <path\|id>` | A copy of it, in this folder |
| `tlruby -n "bug 12"` | Name the session |
| `tlruby --no-session` | Save nothing |

When you leave the full screen, tlruby prints the line that reopens the
session. A session belongs to the folder it was started in. `tlruby -c`,
`--resume` and `--session` work in that folder, wherever you start them. Inside
the full screen, `/resume` does not switch folders: for a session of another
folder it shows the command that opens it there, and you stay where you are.

A session that cannot be written stops the run. What waited to be sent goes
back to the input box, and nothing more is sent until the file takes it.

`--session-dir` or the `sessionDir` setting keeps sessions elsewhere.

## The list of sessions

`/resume` and `-r` open it. Type to search. Left and Right change the choice in
brackets: this folder or all folders. Tab goes to the order, last used or
created. Ctrl+E shows the details of a session. Ctrl+T shows its whole
transcript.

## Branches

- `/tree` moves to an earlier point. What you send then starts a new branch. The
  old one stays in the file.
- Esc twice in an empty box opens the branches, when there are some.
- `/rewind` goes back to before one of your messages, to send it again. Files
  on disk are not changed back.
- `/fork` makes a new session from one of your messages.
- `/new` starts an empty one.

## After a crash

A session opens after tlruby was killed. A line cut in half is dropped, and
tlruby says so. A tool call that was running is not run again. The model is told
that it may or may not have finished.

One session is open in one tlruby at a time. A second one says which process has
it.

## Sessions and Pi

tlruby writes Pi's session format, version 3, and opens Pi's files. This was
tested with Pi 1.10.0: each continued a session that the other wrote.

tlruby adds records of its own, which hold its to-do list, a wait for a limit,
tool calls in progress and the like. Its first line also records the git
branch.

To go on with a Pi session:

- `tlruby --fork <file>` works on a copy. Pi's file stays as it is.
- `tlruby --session <file>` writes into Pi's file.

Pi does not lock a session. Do not use Pi and tlruby on one file at the same
time.
