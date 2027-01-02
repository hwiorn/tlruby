# Settings

## Files

All your files are in your profile folder, `~/.tlruby/agent` unless you use
another [profile](profiles.md).

| File | What it holds |
|---|---|
| Your settings | `<profile>/settings.json` |
| A project's settings | `.tlruby/settings.json` in the folder you start in |
| API keys | `<profile>/auth.json` |
| Providers and models | `<profile>/models.json` |
| Keys of the keyboard | `<profile>/keybindings.json` |
| Trusted projects | `<profile>/trust.json` |
| Calls you answered "Always" to | `<profile>/permissions.json` |
| Project execution decisions | `<profile>/executable-trust.json` |
| MCP server definitions | `<profile>/mcp.json` and the project's `.tlruby/mcp.json` |
| Saved MCP logins | `<profile>/mcp-auth.json` |

A project's settings win over yours, within limits. `--no-approve` leaves the
project's settings out.

A settings file of yours that cannot be read stops tlruby, which says the file
and the line. A project's broken file is ignored with a warning. Keys that
tlruby does not know are passed over.

```json
{
  "defaultModel": "claude-opus-5-5",
  "defaultThinkingLevel": "high",
  "motion": "off",
  "limits": { "tokens": 2000000, "seconds": 1800 }
}
```

## What a project cannot set

A project's file cannot say where requests go, which key they carry, what runs,
who judges an action or where files are written. It cannot turn the sandbox off.
It cannot add `bash`, `edit` or `write` to the tools when you left them out. It
can only lower your limits and retries. The table says which settings it can
set. A project's `models.json` and `auth.json` are not read.

Project code is separate. A project cannot add hooks through the settings
merge. Its hook declarations are read separately for an explicit
[execution decision](privacy.md#project-code-and-servers).

## Every setting

A dot means a key inside an object: `retry.enabled` is
`{ "retry": { "enabled": false } }`.

| Setting | Value | Default | Project |
|---|---|---|---|
| `defaultProvider` | `anthropic`, `openai` or a provider of `models.json` | `anthropic` | yes |
| `defaultModel` | A model id | the provider's | yes |
| `defaultThinkingLevel` | `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` | `medium` for a model known to think, on the provider's own server | yes |
| `defaultTools` | A list of tool names | `read, bash, edit, write, todo, ask, timer, subagent, ptc` | yes, within the limit above |
| `judgeModel` | `provider/model` that judges actions the rules do not clear | none: nothing is judged, you are asked | no |
| `sandbox` | Confine the commands of the model to the project folder | `true` | no |
| `background` | Let sandboxed model commands run in the background | `true` | no |
| `bypassPermissions` | Skip the questions before tool calls and approve them all | `false` | no |
| `sessionDir` | A folder for sessions | in the profile | no |
| `motion` | `off`, `subtle`, `full` | `subtle` | yes |
| `mouse` | `true` or `false` | `true` | yes |
| `joinPastedLines` | Join lines a screen cut, `true` or `false` | `true` | yes |
| `autoFoldTools` | Fold and group finished tool calls | `true` | yes |
| `theme` | `system`, `light`, `dark` | `system` | no |
| `terminal.showTerminalTitle` | `true` or `false` | `true` | yes |
| `terminal.showTerminalProgress` | `true` or `false` | `true` | yes |
| `plugins` | [Ruby plugin](usage.md#ruby-plugins-and-hooks) files, relative to your profile or absolute | none | no |
| `hooks` | Command groups by event, such as `PreToolUse` | none | no |
| `disableAllHooks` | Turns off external hooks, not the built-in checks | `false` | no |
| `contextFiles.names` | File names of instructions | see [Instructions](instructions-and-skills.md) | yes, in its own folders |
| `contextFiles.fallbacks` | Names used where a folder has none of those | see [Instructions](instructions-and-skills.md) | yes, in its own folders |
| `contextFiles.global` | Any of `claude`, `codex`, `gemini` | none | no |
| `compaction.enabled` | Summarize when the context is nearly full | `true` | yes |
| `compaction.reserveTokens` | Room to keep free | an eighth of the context window | yes |
| `compaction.keepRecentTokens` | Newest part left as it is | `20000`, at most a quarter of the window | yes |
| `todo.tool` | Give the model the to-do tool | `true` | yes |
| `todo.panel` | Show the list above the input box | `true` | yes |
| `todo.continue` | Go on while items are open | `true` | yes |
| `statusArea.enabled` | The rows below the input box | `true` | yes |
| `statusArea.items` | Any of `profile`, `model`, `branch`, `context`, `cost`, `limits`, `cache` | all | yes |
| `statusArea.look` | `gem` or `words` | by what the terminal can show | yes |
| `skills` | A list of skill files, folders and [selectors](instructions-and-skills.md#skills) | none | yes, if trusted |
| `claudeSkills` | Also offer the skills of Claude Code in your home | `false` | no |
| `skillOverrides` | Per skill: `on`, `name-only`, `user-invocable-only`, `off` | `on` | only to restrict |
| `retry.enabled` | Try a failed request again | `true` | only to turn off |
| `retry.maxRetries` | How often | `10` | only lower |
| `retry.baseDelayMs` | First wait, doubled each time | `2000` | only lower |
| `retry.maxAgentDelayMs` | Longest wait between tries | `120000` | only lower |
| `retry.provider.maxRetries` | Extra tries inside one request | `0` | only lower |
| `retry.provider.maxRetryDelayMs` | Longest wait a server may ask there, `0` for no limit | `60000` | only lower |
| `limits.tokens` | Stop a run after this many tokens | none | only lower |
| `limits.seconds` | Stop a run after this time | none | only lower |
| `limits.repeats` | Stop after the same results this often | `5` | only lower |

A name under `limits` that is no limit is an error, so that a typing slip does
not leave a run without one.

## Environment variables

| Variable | What it does |
|---|---|
| `ANTHROPIC_API_KEY` | Key for Anthropic |
| `OPENAI_API_KEY` | Key for OpenAI |
| `ANTHROPIC_BASE_URL` | Another server for Anthropic requests |
| `OPENAI_BASE_URL` | Another server for OpenAI requests |
| `OPENAI_API` | `openai-responses` (default) or `openai-completions` |
| `TLRUBY_PROFILE` | The profile to use |
| `TLRUBY_CODING_AGENT_DIR` | Another folder for the default profile |
| `TLRUBY_NO_KEYBOARD_QUERY` | Do not ask the terminal about keys and colours |
| `TLRUBY_DISABLE_MODS` | Comma-separated built-in mod names to disable (e.g. `cache-watch,code-shift`) |
| `TLRUBY_BYPASS_PERMISSIONS` | `1`, `true`, `yes` or `on` approves all tool calls; with any other value tlruby asks. It goes before `bypassPermissions` |
| `TLRUBY_UNSANDBOXED_BACKGROUND` | `1`, `true`, `yes` or `on` lets commands run in the background on a system without a sandbox |
| `TLRUBY_SESSION_ID` | Set by tlruby for the commands it runs: the id of the session |
| `TLRUBY_PROXY_SESSION_HEADER` | Name of a header that carries the cache key of the conversation, sent only to an Anthropic server on this computer |
| `TLRUBY_PROXY_HEADERS` | A JSON object of more headers, sent only to an Anthropic server on this computer |
| `PI_CODING_AGENT_DIR` | Where Pi's folder is, for the import |
| `PI_CODING_AGENT_SESSION_DIR` | Pi keeps its sessions elsewhere, so they are not imported from its folder |
| `CLAUDE_CONFIG_DIR` | Where Claude Code's folder is, for `claudeSkills` |
| `VISUAL`, `EDITOR` | Your editor for Ctrl+G |
| `NO_COLOR` | No 24-bit colour |
| `COLORTERM` | `truecolor` turns 24-bit colour on |
| `COLORFGBG` | Tells a dark or light background where the terminal does not answer |
