# Privacy and security

## What runs without asking

tlruby runs tools **without asking**. A command the model chooses runs with your
rights and your environment. A file it writes is written at once. There is no
sandbox. A text the model reads, such as a web page or a file of a project you
do not know, can steer what it does.

## What leaves your machine

Each request sends the conversation to the provider you chose: the system prompt
with your instruction files, your messages, and what the tools read and printed.
Commands the model runs can use the network. `--offline` stops tlruby's other
network use, not that of commands.

## What is kept on your machine

- Sessions, with everything in the conversation.
- The to-do list, inside the session.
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
