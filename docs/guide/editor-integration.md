# Editor integration (ACP)

`tlruby --acp` speaks the
[Agent Client Protocol](https://agentclientprotocol.com), version 1, on
standard input and output. An editor or another client starts it and talks to
it.

In your client, set up a custom ACP agent with:

- command: the full path of `tlruby`, such as `/path/to/tlruby/bin/tlruby`
- arguments: `--acp`

tlruby is tested against the client of the `acp-sdk` gem and the protocol's
schema. It is not tested against a real editor or app.

`--profile`, `--model` and `--thinking` work with `--acp`. The key comes from the
profile or the environment the client starts tlruby with. Options that choose a
session or give a message cannot be used with `--acp`.

## What the client gets

- The answer as it is written, and each tool call with its result.
- Diffs of the files that `edit` and `write` change, up to 1 MiB.
- The to-do list as a plan.
- A note on the first prompt that tools run without asking, once per profile.
- Skills and prompt templates, when the prompt starts with their command.

Sessions are saved like the others. You can open them later with
`tlruby --resume`.

## Limits today

- **Tools run without asking.** The client is asked for a permission only by a
  plugin, and a normal install has none that asks.
- No reopening of sessions. `session/load` is not offered.
- No MCP servers. A client that names some gets a note.
- A prompt holds text and resource links. No images, audio or embedded files.
- No choice of model or thinking level over the protocol.
- The commands of the full screen, such as `/model` and `/compact`, are not
  commands here.
- Skills and templates of a project that you have not trusted on the full
  screen are not used.
