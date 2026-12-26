# tlruby

A coding agent for the terminal, written in Ruby. You type what you want. A
model reads your files, runs commands and changes code.

tlruby follows [Pi](https://github.com/earendil-works/pi) in its keys, its
options and its session files.

## Read this first: tools run without asking

tlruby runs tools **without asking** for approval. Commands run and files change
at once. There is no sandbox and no undo.

- Work in a folder that is under version control, or one you can lose.
- Press Esc to stop a run.
- To let the model only look, start with `tlruby --tools read,grep,find,ls`.
- A command of the model sees your environment. That includes API keys you
  exported there.

See [Privacy and security](docs/guide/privacy.md).

## What you need

- Ruby 3.3 or newer, and Bundler.
- An API key of Anthropic or OpenAI. Or a server that speaks one of their APIs.
  Requests to a provider cost money. Subscription logins do not work.
- tlruby is developed and tested on Linux. It draws with the `ratatui-rb` gem.
  That gem has prebuilt packages for common Linux and macOS machines. On other
  machines it is built from source, which needs Rust.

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

`bin/tlruby` works from any folder. The folder you are in is the folder tlruby
works on. It loads the gems of the checkout, not those of your project. The
commands the model runs get your environment as you had it.

To build the gem or the npm package from the copy and install that, see
[Install](docs/guide/install.md).

To type only `tlruby`, make a link in a folder of your `PATH`:

```sh
ln -s /path/to/tlruby/bin/tlruby ~/.local/bin/tlruby
```

### Use the name pi

A script or an editor may call `pi`. A link gives tlruby that name:

```sh
ln -s /path/to/tlruby/bin/tlruby ~/.local/bin/pi
```

- If Pi itself is installed, the `pi` that comes first in your `PATH` wins.
  Check with `command -v pi`.
- Under the name `pi`, tlruby is the same program. It keeps its data in
  `~/.tlruby` and does not change `~/.pi`.
- It takes the common options of Pi. An option or command of Pi that tlruby
  does not have is an error that names it. See
  [Differences from Pi](docs/guide/differences-from-pi.md).

## First run

1. Set your key. In bash or zsh: `export ANTHROPIC_API_KEY=...`. In fish:
   `set -x ANTHROPIC_API_KEY ...`.
2. Go to your project and run `tlruby`.
3. The first start says that tools run without asking. If Pi's folder is there,
   it also asks whether to import from it.
4. Type what you want and press Enter. Esc stops. Ctrl+D in an empty box quits.
5. Press `?` in an empty box to see the keys.

To use OpenAI, set `OPENAI_API_KEY` and start with
`tlruby --model openai/gpt-6.2-sol`.

For other ways to give a key, and for a provider such as OpenRouter, see
[First start](docs/guide/first-start.md).

For one answer without the full screen:

```sh
tlruby -p "What does this project do?"
```

## Keys, profiles and Pi's settings

- A key is read from `--api-key`, from `auth.json`, from `models.json` or from
  the environment. See [Models and API keys](docs/guide/models.md).
- A profile is a folder with its own settings, keys and sessions:
  `tlruby --profile work`. See [Profiles and import](docs/guide/profiles.md).
- `tlruby --import-pi` copies what you choose from Pi's folder, once. Pi's
  folder is only read.

## Use from an editor (ACP)

`tlruby --acp` serves a client of the
[Agent Client Protocol](https://agentclientprotocol.com) on standard input and
output. It is tested against a test client, not against a real editor.

The limits today:

- Tools run without asking. The client is not asked before a command runs. A
  plugin can ask, and a normal install has none.
- It cannot reopen a session. Each new session starts empty.
- It does not connect to MCP servers that the client names.
- A prompt can hold text and links to files. It cannot hold images, audio or
  embedded content.
- The client cannot choose the model or the thinking level. Set them on the
  command line or in the settings.
- The commands of the full screen, such as `/model`, are not there.

See [Editor integration](docs/guide/editor-integration.md).

## Guide

| Page | What it covers |
|---|---|
| [Install](docs/guide/install.md) | The gem, npm and npx, which Ruby, where the files go |
| [First start](docs/guide/first-start.md) | Keys, a provider of your own, the first model |
| [Using tlruby](docs/guide/usage.md) | Ways to run it, commands, tools, `!`, paste, options |
| [Keys](docs/guide/keys.md) | Every key, and `keybindings.json` |
| [The full screen](docs/guide/screen.md) | Scrolling, search, mouse, copy, status lines |
| [Themes](docs/guide/themes.md) | Light, dark and the terminal's own |
| [Settings](docs/guide/settings.md) | Every setting and environment variable |
| [Models and API keys](docs/guide/models.md) | Providers, keys, your own server |
| [Profiles and import](docs/guide/profiles.md) | Separate setups, import from Pi |
| [Sessions](docs/guide/sessions.md) | Saving, reopening, branches, Pi |
| [Instructions and skills](docs/guide/instructions-and-skills.md) | `AGENTS.md`, skills, templates, trust |
| [Privacy and security](docs/guide/privacy.md) | What is sent and kept, key masking, the error log |
| [Troubleshooting](docs/guide/troubleshooting.md) | Limits, retries, messages |
| [Editor integration](docs/guide/editor-integration.md) | ACP |
| [Differences from Pi](docs/guide/differences-from-pi.md) | What is not the same |

## What comes later

These are planned for later stages and are not in tlruby now:

- Loading your own mod files and hooks from a folder.
- MCP servers, and an `/mcp` command.
- Subagents.

## Licence and credits

tlruby is under the MIT licence. See [LICENSE](LICENSE). Copyright (c) 2026
Tim Lee.

It carries code and data adapted from other projects. [NOTICE](NOTICE) says
which parts, and holds their licences:

- [Pi](https://github.com/earendil-works/pi), by Earendil Inc. (MIT)
- ansi-regex, by way of Pi, by Sindre Sorhus (MIT)
- [ruby_llm](https://github.com/crmne/ruby_llm), by Carmine Paolino (MIT)
- [acp-sdk](https://github.com/bottrall/acp-sdk), by Jake Bottrall (MIT)

The tests carry the schema of the Agent Client Protocol (Apache License 2.0).
It is not part of the gem.

The screen is drawn with [ratatui-rb](https://github.com/hwiorn/ratatui-rb).
