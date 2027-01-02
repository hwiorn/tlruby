# tlruby

A coding agent for the terminal, written in Ruby. You type what you want. A
model reads your files, runs commands and changes code.

![A terminal running tlruby in a small Ruby project. The user asks to fix a failing test. tlruby reads the files, shows its change as a coloured diff, runs the test and answers. Then the list of commands opens, with a description under it.](docs/demo.gif)

## What it does

- Reads, edits and writes files, and runs commands.
- Shows each change as a diff, and keeps a to-do list for longer work.
- Works with Anthropic, OpenAI, or a server that speaks one of their APIs.
- Saves every conversation. You can reopen it or branch from an earlier point.
- Follows `AGENTS.md` and `CLAUDE.md`, and takes skills and prompt templates.
- Runs approved commands in the background and schedules one-shot reminders.
- Loads Ruby plugins and connects to MCP servers you choose.
- Also answers once with `-p`, or serves an editor over ACP.

## When tlruby asks

tlruby runs what its rules know is safe without asking, such as reading and
searching. Before other changes and commands it asks: "Once", "This session",
"Always" or "No". It does not ask again for a call you allowed for longer, or
one that a judge model you set finds safe. Without a screen, a call that needs
permission is refused. Commands of the
model can write only in the project folder where the system can enforce that.
This does not limit what they read or their use of the network, and a command
sees your environment, API keys included. There is no undo, so work in a folder
that is under version control, or one you can lose. Esc stops a run. To let the
model only look, start with `tlruby --tools read,grep,find,ls`. See
[Privacy and security](docs/guide/privacy.md) for the rules and their limits.

## What you need

Ruby 3.3 or newer with Bundler, and an API key of Anthropic or OpenAI or a
server with one of their APIs. Requests cost money, and subscription logins do
not work. tlruby is developed on Linux and tested on Linux and macOS; it does
not support [Windows](docs/guide/windows.md). Installing it needs
[Rust](https://rustup.rs): of the gems that draw the screen, `ratatui-image` and
`ratatui-tachyonfx` are built on your machine, and so is
[ratatui-rb](https://github.com/hwiorn/ratatui-rb) where it has no prebuilt
package.

## Install a release

Each release on the [releases page](https://github.com/hwiorn/tlruby/releases)
holds a gem, an npm package and their hashes. tlruby is not on RubyGems.org or
the npm registry. With Node 18 or newer and a version from that page:

```sh
V=0.1.0
npx https://github.com/hwiorn/tlruby/releases/download/v$V/tlruby-$V.tgz
```

[Install](docs/guide/install.md) says how to install the gem file, how to check
the hashes and how npx keeps what it downloaded.

## Install from a checkout

You can also run tlruby from a copy of its source.

```sh
cd /path/to/tlruby
bundle install
/path/to/tlruby/bin/tlruby
```

## First run

```sh
export ANTHROPIC_API_KEY=...    # fish: set -x ANTHROPIC_API_KEY ...
cd /path/to/your/project
tlruby
```

Type what you want and press Enter. `/` lists the commands, `?` in an empty box
shows the keys. For OpenAI, OpenRouter and other ways to give a key, see
[First start](docs/guide/first-start.md).

## Guide

- Start: [Install](docs/guide/install.md), [First start](docs/guide/first-start.md), [Using tlruby](docs/guide/usage.md)
- Screen: [The full screen](docs/guide/screen.md), [Keys](docs/guide/keys.md), [Themes](docs/guide/themes.md)
- Setup: [Settings](docs/guide/settings.md), [Models and API keys](docs/guide/models.md), [Profiles and import](docs/guide/profiles.md)
- Extending tlruby: [Ruby plugins and hooks](docs/guide/usage.md#ruby-plugins-and-hooks), [MCP servers](docs/guide/usage.md#mcp-servers)
- Work: [Sessions](docs/guide/sessions.md), [Instructions and skills](docs/guide/instructions-and-skills.md), [Editors](docs/guide/editor-integration.md)
- Help: [Privacy and security](docs/guide/privacy.md), [Troubleshooting](docs/guide/troubleshooting.md), [Windows](docs/guide/windows.md)

## Licence and credits

MIT, see [LICENSE](LICENSE). Copyright (c) 2026 Tim Lee. Parts are adapted from
Pi (MIT) and other projects, see [NOTICE](NOTICE).
