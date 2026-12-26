# First start

tlruby needs a model to answer, and a model needs a key. Without a key the
screen still opens. `/resume`, `/skills`, `/theme`, `/quit`, `?` in an empty
box (the keys) and shell lines that start with `!` work. A message you send
stays in the input box, and nothing of it is recorded.

## Give a key

There are three ways.

- **An environment variable.** Set `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`
  before you start tlruby.
- **`auth.json`** in `~/.tlruby/agent/`. Only you should be able to read it
  (`chmod 600`).

```json
{ "anthropic": { "type": "api_key", "key": "sk-ant-..." } }
```

- **A provider of your own** in `~/.tlruby/agent/models.json`, as below.

When you save `auth.json` or `models.json` while tlruby runs, press Enter
again: the files are read again when a message is sent. A variable is seen at
the next start.

## A provider of your own

This is OpenRouter. `apiKey` is a command that asks a password store for the
key, so the key is in no file. Write your own command after the `!`.

```json
{
  "providers": {
    "openrouter": {
      "baseUrl": "https://openrouter.ai/api/v1",
      "api": "openai-completions",
      "apiKey": "!my-password-store show openrouter",
      "models": [{ "id": "openai/gpt-5.4-mini" }]
    }
  }
}
```

A command runs only when its key is needed. One that gave nothing, for example
because the store was locked, runs again after you save `auth.json` or
`models.json`, or at the next start.

## Choose the model to start with

Put this into `~/.tlruby/agent/settings.json`:

```json
{ "defaultProvider": "openrouter", "defaultModel": "openai/gpt-5.4-mini" }
```

For one run, write `--model openrouter/openai/gpt-5.4-mini`.

If you name no model at all and Anthropic has no key, the full screen takes
the one other provider that has a key and says so. When several have one, it
asks you with the list of models. `tlruby -p` and the other modes without a
screen end with an error.

See [Models and API keys](models.md) for every field.
