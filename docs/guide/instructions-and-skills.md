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

Run a skill with `/skill:<name>`, or with `/<name>` when no other command has
that name. Words after it go to the model with the skill. `/skills` lists them.
There Space switches a skill between on, name only, only by you, and off. Enter
reads it, `d` deletes it. The `skills` setting adds more folders.

## Built-in skills

Three skills come with tlruby:

| Command | What it does |
|---|---|
| `/review` | finds real problems in the uncommitted changes, or in the commit, branch or files you name. It changes no file. |
| `/init` | writes `AGENTS.md`. Where `AGENTS.md` or `CLAUDE.md` is there, it adds to it and does not overwrite it. |
| `/commit` | commits the files of the work at hand in the repository's message style. It does not push. Words after it are a hint. |

They are only for you: the model is not told of them, and they add nothing to a
prompt until you call one. A skill of yours of the same name, or one of a project
you trust, is used instead. A prompt template of the same name keeps `/<name>`,
and `/skill:<name>` still runs the skill. `/skills` marks them as built-in. You
can switch one off there, but not delete it.

The model is sent the whole text of a skill you call. The screen shows it as one
line, `[skill] name`, with what you typed after the command below it. Ctrl+O
opens and closes the text. A file of `/export` folds it too.

## Prompt templates

A Markdown file in `<profile>/prompts/` or `.tlruby/prompts/` is a command named
after the file. A file review.md gives the command /review. Words after the
command fill the template's arguments.

## Trust

Skills and templates of a project can tell the model to do anything, and tools
run without asking. So tlruby asks once before it uses those of a folder. The
answer is kept in `trust.json` in your profile. Where it cannot ask, as with
`-p`, they are not used, and tlruby says so.

Instruction files such as `AGENTS.md` are read without that question. Look at
them in a project you do not know.

## Leave them out

`-ns` starts without skills, the built-in ones too, and `-np` without prompt
templates. A name of one is then sent as you typed it, unless a skill or template
that is still there has it. tlruby asks about a project only when something of it
would be used.
