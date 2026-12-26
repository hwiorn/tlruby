# Sessions

tlruby saves each conversation as it happens, in
`~/.tlruby/agent/sessions/`, in one folder for each project folder. The files
are yours alone to read.

A session file holds what you typed, what the model answered, and what the
tools read and printed. It also holds the git branch, the to-do list and the
tool calls in progress. See [Privacy and security](privacy.md) before you share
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
back to the input box, and nothing more is sent until the file takes it. A `!`
command that could not be written is written with the next message. If you go to
another session or an earlier point first, it is tried once more; then it is
dropped, and tlruby names it. It never goes into another conversation. A summary
you asked for with `/compact` is not made later either.

`--session-dir` or the `sessionDir` setting keeps sessions elsewhere.

Sessions that you imported from Pi can be opened too.

## The list of sessions

`/resume` and `-r` open it. Type to search. Left and Right change the choice in
brackets: this folder or all folders. Tab goes to the order, last used or
created. Ctrl+E shows the details of a session in a
[window](screen.md#windows) over the list. Ctrl+T shows its whole transcript.

### Rename and delete

- Ctrl+R renames the chosen session, as `/name` does the open one. Enter saves,
  Esc leaves the name as it was.
- Ctrl+D deletes it, after a question that starts at No. The file is moved to
  `trash/` in your profile, beside a note of where it came from.
- Ctrl+Backspace deletes too, while nothing is searched. In the list that
  `tlruby -r` opens, and while a run waits for a limit, Ctrl+D leaves instead,
  so use this key there.

The session that is open here is not deleted, and a session that another tlruby
has open is neither deleted nor renamed.

### Search

Typing searches the title, the folder, the session ID and what you and the model
said. The title is the name of the session, or else your first message. Tool
output, thinking and the notes tlruby adds are not searched. A called skill is
searched as its name and what you typed after it, not as its text.

| You type | A session matches when |
| --- | --- |
| `cache build` | each word is somewhere in it |
| `"build fails"` | it holds these words in this order |
| `re:error \d{4}` | the pattern matches, whatever the case |

- Words find titles and folders also by scattered letters: `rfctr` finds
  "Refactor". The conversation and the ID must hold the word as typed.
- Scattered letters run over the folder as the screen writes it, with `~` for
  your home folder.
- A quote with no partner is an ordinary character.
- Matches in the title come first, then matches as typed elsewhere, then
  scattered letters. Among equals, the order you chose holds.
- Where the chosen session matched in its conversation is shown under it.
- Titles match at once. Conversations are read while you type, and the first row
  says how far that is. Nothing is written to disk. Keys that tlruby knows are
  masked.
- A pattern that cannot be read, or takes too long, matches nothing and says why.

## Branches

- `/tree` moves to an earlier point. What you send then starts a new branch. The
  old one stays in the file.
- Esc twice in an empty box opens the branches, when there are some.
- `/rewind` goes back to before one of your messages, to send it again, also
  one you have only just sent. Files on disk are not changed back.
- `/fork` makes a new session from one of your messages.
- `/new` starts an empty one.

## After a crash

A session opens after tlruby was killed. A line cut in half is dropped, and
tlruby says so. A tool call that was running is not run again. The model is told
that it may or may not have finished. When the model made several calls at once,
the results of those that had finished are kept. They are not kept early while a
Pi `message_end` hook is in use, which may still change them.

One session is open in one tlruby at a time. A second one says which process has
it.

## Save a conversation to a file

| Command | What it does |
|---|---|
| `/export` | An HTML page in the folder tlruby works in |
| `/export <path>` | A file at that path. `.html` is a page, `.jsonl` is a session file |
| `tlruby --export <session> [path]` | The same for a saved session, without the screen |

Without a path the name is made of the date and time of the export and the first
eight characters of the session id, as in
`tlruby-session-2026-12-26-143005-0199a1b2.html`.

A path with spaces goes in quotes: `/export "bug 12.html"`. `~` is your home
folder. Without quotes the path ends at the first space. Any other ending is
refused.

`<session>` is what `--session` takes: a file, or a full or partial id of a
session of this folder. No key and no model are needed.

- The file holds the current branch only. After `/tree` or `/rewind`, what you
  left behind is not in it.
- During an answer, what is finished so far is written. The run goes on.
- An existing file is not replaced. Give another name. Missing folders are not
  made.
- Only you can read the file. Nothing is uploaded.
- The keys tlruby knows are replaced with `[redacted]`. Other secrets stay. Look
  at the file before you give it to anyone. See
  [Privacy and security](privacy.md#exported-files).

The HTML page is one file that needs no network and runs no script. It follows
your system's light or dark setting. Long output is folded; click it to open.
The system prompt is not in the page.

The `.jsonl` file is a session file. `tlruby --session <file>` goes on with it.
