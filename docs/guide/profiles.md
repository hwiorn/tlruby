# Profiles and import from Pi

## Profiles

A profile is a folder with its own settings, API keys, models, keys of the
keyboard, skills, instructions, sessions and logs. Nothing is read across
profiles. Use one for work and one of your own.

| Profile | Folder |
|---|---|
| default | `~/.tlruby/agent` |
| named `work` | `~/.tlruby/profiles/work` |

```sh
tlruby --profile work
TLRUBY_PROFILE=work tlruby
```

- A name starts with a letter or digit, then letters, digits, `_`, `.` or `-`.
- tlruby makes a new profile only when it can ask you, on the full screen. It
  asks what to start it with: nothing, what the default profile has, or what
  Pi has.
- The line tlruby prints on leaving names the profile, so that reopening uses
  it.
- `TLRUBY_CODING_AGENT_DIR` moves the default profile only.

## Import from Pi

At the first start of the default profile, on the full screen, tlruby asks
whether to import from Pi's folder, `~/.pi/agent` or `PI_CODING_AGENT_DIR`.
Later you can run:

```sh
tlruby --import-pi
tlruby --import-pi --profile work
```

It needs a terminal, because it asks what to take. It copies once. Pi's folder
is only read, and nothing you already have in tlruby is replaced. A change in
Pi later does not reach tlruby until you import again.

The report counts the settings, skills and prompt templates that came over and
names what was skipped. With `--verbose` it names every item. Settings that
only Pi has a use for, such as `lastChangelogVersion`, are not reported.

| Part | What it is | Chosen at first |
|---|---|---|
| settings | The settings both know, `models.json`, `keybindings.json` | yes |
| skills | Skills and prompt templates | yes |
| instructions | `SYSTEM.md`, `APPEND_SYSTEM.md`, `AGENTS.md` and such | yes |
| keys | API keys | no |
| sessions | None, those of this folder, or all | no |

Not taken:

- Pi's TypeScript extensions, themes, MCP servers and mods.
- Settings that tlruby does not share with Pi, and the folder for sessions.
- Subscription logins. API keys are copied only when you choose them.
- Commands that would read Pi's folder to give a key.
- Sessions that Pi keeps outside its folder.
- Links that lead out of Pi's folder.

tlruby lists what it imported and what it skipped, with the reason.
