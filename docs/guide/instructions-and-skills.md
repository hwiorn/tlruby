# Instructions and skills

## Instruction files

tlruby adds instructions from files to the system prompt, and names them at the
start. Your own file comes from the profile folder. Then come the files of each
folder from the top of the disk down to the folder you are in.

In one folder, the first of these that is there is read:
`AGENTS.override.md`, `AGENTS.md`, `AGENTS.MD`, `CLAUDE.md`, `CLAUDE.MD`,
`GEMINI.md`. `CLAUDE.local.md` is read too.

A project folder that has none of them may have one of these, which is then
read: `.github/copilot-instructions.md`, `.cursor/rules` (the rules that always
apply), `.cursorrules`, `.windsurfrules`, `.clinerules`.

The `contextFiles` setting changes these names. With
`contextFiles.global` you can add your files of other tools: `claude`
(`~/.claude/CLAUDE.md`), `codex` (`~/.codex/AGENTS.md`) or `gemini`
(`~/.gemini/GEMINI.md`).

- A line with `@path` brings that file in too, up to five deep.
- A file is read up to 256 KiB, all of them up to 512 KiB.
- Files that look like secrets, such as `.env` or key files, are not read.
- A link that leads out of the project is followed only to an instruction file.
- `-nc` leaves all of them out.

`SYSTEM.md` in the profile folder replaces the system prompt, and
`APPEND_SYSTEM.md` adds to it. A project's copies in `.tlruby/` are not loaded,
and tlruby says so.

## How the model is told to work

The default system prompt asks the model to carry a task through, read before it
changes, change what was asked and no more, check its work with tests or a run,
say plainly what failed, ask before what cannot be undone or leaves your
machine, and answer in your language. It also says how to treat a message that
comes while work is open. A rule about a tool is there only when the tool is on.
The prompt stays the same for the whole session.

What changes during a session goes behind the conversation instead, as short
notes in `<tlruby-note>` tags that the screen does not show:

- the date, the system, the git branch and how many files were already changed,
  before your first message, and again when the date or the branch changes;
- the open to-do items and what to do with your message, when it comes into the
  work;
- that a command may have run only partly, after you stop a run;
- that a summary stands in for the earlier conversation, behind a summary.

A failed call may get a line of advice under it: the second failed edit of a
file, and a command that ran into its timeout.

`/status` says how long the system prompt is, and how much of it your files and
skills added.

## Skills

A skill is a folder with a `SKILL.md` file: a name, a description and steps. The
model sees the name and the description, and reads the rest when it needs it.
Skills are offered only when the `read` tool is on.

| Where | Whose |
|---|---|
| `<profile>/skills/` | yours |
| `~/.agents/skills/` | yours, shared with other tools |
| `.tlruby/skills/` | the project's |
| `.agents/skills/` and `.claude/skills/`, from here up to the repository | the project's |
| `~/.claude/skills/` | yours, only with the `claudeSkills` setting |

Run a skill with `/skill:<name>`, or with `/<name>` when no core command and
no prompt template has that name (see [Names that clash](#names-that-clash)).
Words after it go to the model with the skill. `/skills` lists them.
There Space switches a skill between on, name only, only by you, and off. Enter
reads it in a [window](screen.md#windows), `d` deletes it after a question. The
`skills` setting adds files or folders relative to the settings file.

To filter the skills in the same scope, mix selectors into the list, e.g.
`"skills": ["~/team", "!old/**", "+old/keep", "-draft"]`. Selectors never add
folders. A selector without a slash matches the skill name; one with a slash
matches the path below a skill root, omitting the final `/SKILL.md`. Use `*`
or `?` within a segment and `**/` for nested folders. A bare wildcard pattern
such as `release-?` selects only matching skills. Otherwise all start included.
`!` and `-` exclude, `+` includes again, and the last match wins. A prefix on
its own is reported and ignored. User rules do not affect trusted project
skills or vice versa. Neither can filter the built-in skills.

## Built-in skills

Three skills come with tlruby:

| Command | What it does |
|---|---|
| `/review` | finds real problems in the uncommitted changes, or in the commit, branch or files you name. It changes no file. |
| `/init` | writes `AGENTS.md`. Where `AGENTS.md` or `CLAUDE.md` is there, it adds to it and does not overwrite it. |
| `/commit` | commits the files of the work at hand in the repository's message style. It does not push. Words after it are a hint. |

They are only for you: the model is not told of them, and they add nothing to a
prompt until you call one. A skill of yours of the same name, or one of a project
you trust, is used instead. `/skills` marks them as built-in. You can switch one
off there, but not delete it.

The model is sent the whole text of a skill you call. The screen shows it as one
line, `[skill] name`, with what you typed after the command below it. Ctrl+O
opens and closes the text. A file of `/export` folds it too.

## Prompt templates

A Markdown file in `<profile>/prompts/` or `.tlruby/prompts/` is a command named
after the file. A file review.md gives the command `/review`, and
`/prompt:review` calls it too. Words after the command fill the template's
arguments.

The text of a template is read when you call it, so a change applies at once.
Open `/skills` to take up a file that was added or removed, or a new
description; this works with `-ns` too. tlruby then names the files it could not
read. Skills and templates of a project that appear while tlruby runs are used
only in a folder you have trusted: where you were never asked, tlruby says that
they are not used, and you start it again to be asked.

## Names that clash

A built-in command, a template, a skill and a plugin can share a name. `/<name>`
is then the first of these:

1. a core built-in command,
2. a prompt template,
3. a skill of yours or of a project you trust,
4. a Ruby plugin command,
5. any other built-in command,
6. a skill that comes with tlruby.

For example, if plugins `alpha` and `beta` both register `deploy`, the first one
loaded gets the short name unless a higher entry has it. `/alpha:deploy` and
`/beta:deploy` always call their respective owners. Removing one gives its
short name back to the next eligible command. The editor's ACP command list
uses the same priority. A plugin command runs locally, not as a model prompt.

The core commands are `/model`, `/new`, `/resume`, `/compact`, `/rewind`,
`/status`, `/skills`, `/hooks` and `/quit`. Nothing replaces them: you need them
to keep your conversation, to see and undo what changed, and to leave.

Your templates and skills, and those of a project you trust, can replace every
other built-in command: today `/tree`, `/thinking`, `/export`, `/copy`,
`/name`, `/usage`, `/theme`, `/fork` and `/todo`. The built-in one is then
`/tlruby:<name>`, with the same arguments, and tlruby says which file took the
name. `/tlruby:<name>` works for every built-in command, also when nothing
replaced it. Keys always do the built-in action. Switch the skill off in
`/skills`, or take the template away and open `/skills`, to give the name back.
`-ns` and `-np` give the names back too.

`/prompt:<name>` always calls the template and `/skill:<name>` the skill. The
list under `/` shows the ones that lost the short name by their long name, with
where they come from. At the start tlruby says how to call each of them; a
skill that comes with tlruby gives way without a word.

Each of these notes is said once. It is said again only when it changes: another
name, another file or another outcome. More than three new ones are one line with
their count, and `/status` always lists every clash there is. A project you trust
that replaces a command is said at every start, since you did not do that
yourself. tlruby keeps what it has said in the `notes-shown` folder of the
[profile](profiles.md); where it cannot write there, it says so and repeats the
note at the next start.

With `-p` a built-in command does not run and no note about names is given. A
name that can be replaced calls the template or the skill; a core command's name
is sent as you typed it.

A name with a space has no short form. Call it with `/prompt:<name>` or
`/skill:<name>`; the list does not show it.

Of two templates or two skills with one name, only one is used, that of a
project you trust first, and tlruby names the file.

## Trust

Skills and templates of a project can tell the model to do anything. So tlruby
asks once before it uses those of a folder, in a window where No is chosen at
first. Esc keeps no answer, and Ctrl+C or Ctrl+D leave the program. The answer
is kept in `trust.json` in your profile. Where it cannot ask, as with `-p`, they
are not used, and tlruby says so.

Trusting a folder does not permit tool calls. Each call is still checked as
described in [Privacy and security](privacy.md).

Instruction files such as `AGENTS.md` are read without that question. Look at
them in a project you do not know.

## Leave them out

`-ns` starts without skills, the built-in ones too, and `-np` without prompt
templates, so `/prompt:<name>` calls nothing. A name of one is then sent as you
typed it, unless a skill or template that is still there has it. tlruby asks about a project only when something of it
would be used.
