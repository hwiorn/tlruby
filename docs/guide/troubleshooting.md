# Troubleshooting

## Usage limits and retries

A request that fails for a passing reason, such as a busy server or a lost
connection, is tried again. tlruby says that it tries again and how long it
waits. The waits double. A server that asks for a longer wait gets it. See the
`retry` settings.

A usage limit is different. It lasts longer.

| Where | What happens |
|---|---|
| Full screen | tlruby shows when the limit lifts, waits, then sends the stopped request. Esc stops waiting. A new message or another model is sent at once |
| ACP | The wait is told to the client. Cancel gives it up |
| `-p` and `--mode json` | No wait. tlruby says when the limit lifts and exits with 1 |

If you quit during a wait, the session remembers it. Reopen it and tlruby asks
whether to go on. No is the first choice. A tool call whose result is unknown is
not run again.

A billing problem is not retried and not waited for. When the provider gives no
reset time, the run stops and says so.

## A run that stops by itself

- The same tool calls gave the same results too often. See `limits.repeats`.
- Reply after reply was cut at the output limit, so no tool call in it ran. Ask
  for the work in smaller pieces. `limits.repeats` says how many times.
- `limits.tokens` or `limits.seconds` was reached. They count one run: from your
  message, not from earlier ones.
- The requests kept failing after every retry.

The reason is shown. Write another message to go on.

## Messages at the start

| Message | What to do |
|---|---|
| `No API key for ... yet` or `No API key for provider: ...` | Give a key. See [First start](first-start.md) |
| `Unknown provider ...` | Add it to `models.json`. See [Your own server or a proxy](models.md#your-own-server-or-a-proxy) |
| `Cannot tell which provider serves ...` | Write the model as `provider/name` |
| `... is not supported by tlruby yet` | Leave out that option. tlruby does not have it |
| `...: not valid JSON` | Fix your settings at the line it names |
| `... holds an API key that other users can read` | Run the `chmod 600` it shows |
| `the session is in use by another tlruby process` | Close the other one, or use `--fork` |
| `Stored session working directory does not exist` | The session's folder moved. Use `--fork` in the new place |
| `the gems of ... are not installed` | Run `bundle install` in the checkout |
| `needs Ruby ...` | This folder selects an older Ruby. Select Ruby 4 there |

## Something else went wrong

tlruby says `Error: ...` with the path of the error log. Read
[Privacy and security](privacy.md) before you send the log to anyone.

`tlruby --verbose` says which model, key source and instruction files are used.
`/status` says the same on the full screen.

## The screen looks wrong

See [When the terminal is odd](screen.md#when-the-terminal-is-odd). Set `motion`
to `off` if the screen flickers. Run `reset` if the terminal is left in a bad
state.
