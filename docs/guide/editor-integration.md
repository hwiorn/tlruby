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
- A permission question before a call that the rules do not clear.
- A note on the first prompt that says when tlruby asks, once per profile.
- Skills and prompt templates, when the prompt starts with their command.

Sessions are saved like the others. Use tlruby --resume or send session/load
with the exact session ID in the same folder and profile after the previous
editor has closed it. Loading replays the saved conversation without running
its commands again. With --no-session, loading is unavailable.

To switch models, pass a value from the session model options to
session/set_config_option between prompts. Other sessions keep their models.

## Limits today

- **Permission questions go to the client.** It gets "Once", "This session",
  "Always" and "No", or only "Once" and "No" where no longer answer is allowed.
  See [Privacy and security](privacy.md).
- Over ACP the model cannot ask you a question with `ask`.
- No HTTP or SSE servers from the editor. It can supply stdio MCP servers
  with an absolute command, argument list and environment list. They run
  only for that conversation. Calls still require tool permission. If a
  server fails, the editor gets a warning and the others stay available.
- A prompt holds text and resource links. No images, audio or embedded files.
- No choice of thinking level over the protocol.
- The commands of the full screen, such as `/model` and `/compact`, are not
  commands here.
- Skills and templates of a project that you have not trusted on the full
  screen are not used.
