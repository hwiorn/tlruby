# Models and API keys

## Providers

| Provider | API | Default model |
|---|---|---|
| `anthropic` | Anthropic Messages | `claude-opus-5-5` |
| `openai` | OpenAI Responses (default) or Chat Completions | `gpt-6.2-sol` |

You can add providers of your own in `models.json`, if their server speaks one
of these three APIs. You need an API key. Subscription logins (OAuth) are not
supported.

## Choose a model

```sh
tlruby --model anthropic/claude-opus-5-5
tlruby --model openai/gpt-6.2-sol:high     # with a thinking level
tlruby --provider openai --model my-model
```

A name without a provider works when tlruby lists it, or when it starts with
`claude`, `gpt-`, `chatgpt-`, or `o` and a digit. Else write `provider/name`.

Without `--model`, tlruby takes the model of the session you continue, then your
`defaultProvider` and `defaultModel`, then `claude-opus-5-5`.

On the full screen, `/model` opens a list of the models you have a key for.
Ctrl+L does the same, Ctrl+P and Shift+Ctrl+P step through it. The choice is for
the session, not for your settings.

## Where the key comes from

The first one found is used:

1. `--api-key`. Others on the machine can see it in the process list.
2. `~/.tlruby/agent/auth.json`
3. `apiKey` of the provider in `~/.tlruby/agent/models.json`
4. `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`

The paths are those of your [profile](profiles.md). `auth.json`:

```json
{
  "anthropic": { "type": "api_key", "key": "$ANTHROPIC_WORK_KEY" },
  "openai":    { "type": "api_key", "key": "!pass show openai" }
}
```

A key may be the key itself, `$NAME` or `${NAME}` for an environment variable,
or `!command` to take what a command prints. The command runs with `/bin/sh` in
your home folder and has ten seconds. It runs only when the key is needed. A
key it gave is kept for the run. When it gives none, as with a locked password
store, it runs again with your next message, or when you choose the model again.
Write `$$` for a `$` and `$!` for a leading `!`.

Keep a file that holds a key private with `chmod 600`. tlruby warns when others
can read it. `tlruby --verbose` says where the key came from, and `/status`
does too. Neither shows the key.

## Your own server or a proxy

Add a provider to `~/.tlruby/agent/models.json`. For a server that speaks Chat
Completions:

```json
{
  "providers": {
    "local": {
      "baseUrl": "http://localhost:8080/v1",
      "api": "openai-completions",
      "apiKey": "none",
      "models": [{ "id": "my-local-model", "contextWindow": 32000 }]
    }
  }
}
```

```sh
tlruby --model local/my-local-model
```

A key is needed even when the server does not check it. `api` is
`anthropic-messages`, `openai-responses` or `openai-completions`.

A model takes `id`, `name`, `api`, `baseUrl`, `reasoning`, `input`,
`contextWindow`, `maxTokens`, `cost` and `thinkingLevelMap`. Without them it
counts as a text model with a window of 128000 tokens, up to 16384 tokens of
answer and no known price. `modelOverrides` changes a listed model. `headers` and
`authHeader` are not supported yet and give a warning.

`cost` is in dollars for a million tokens, as `input`, `output`, `cacheRead` and
`cacheWrite`. Give zeros for a model that costs nothing. Without `cost` the price
is unknown: the status area shows none and `/usage` says `cost unknown`.

A provider whose address is at `openrouter.ai` needs no `cost`: OpenRouter says
in each answer what it charged, and tlruby shows that, also for a model that has
a listed price. With your own key at the upstream provider, what that one charges
is added. The fee for buying OpenRouter credits is in neither number. With
`"api": "anthropic-messages"` this is not read.

For the two built-in providers, `OPENAI_BASE_URL`, `ANTHROPIC_BASE_URL` and
`OPENAI_API` do the same from the environment. An address in `models.json` wins.

A project cannot change any of this.

## Thinking

Levels are `off`, `minimal`, `low`, `medium`, `high`, `xhigh` and `max`. Set one
with `--thinking`, `--model name:level`, `/thinking` or
`defaultThinkingLevel`. Not every model takes every level. tlruby then takes the
nearest one the model has.

On the provider's own server, a model known to think gets `medium`. On another
server tlruby sends nothing about thinking unless you ask.
