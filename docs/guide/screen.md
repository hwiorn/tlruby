# The full screen

tlruby draws on the terminal's alternate screen. When you leave, the
conversation is not in the terminal's own scrollback. It is in the session: run
the `tlruby --resume <id>` line that tlruby prints on leaving.

## Scrolling and search

- PageUp and PageDown scroll. The mouse wheel scrolls too. Alt makes it faster.
- While you are scrolled up, new lines do not move the view. A mark says
  `New messages`. Click it, or press Ctrl+End, to go to the newest line.
- Ctrl+Home goes to the start.
- Ctrl+Shift+F searches the conversation. Enter goes to the next match,
  Shift+Enter to the one before, Esc closes. On Windows and WSL it is Ctrl+F.

The screen shows the start of a long tool output. The whole of it is in the
transcript of the saved session: open the list with `/resume`, choose the
session and press Ctrl+T.

## Mouse

- Click the `copy` button of a message or a tool to copy it.
- Drag to select text. It is copied when you let go.
- Click in the input box to move the cursor. Click a list entry to choose it.
- Hold Shift to use the terminal's own selection.

Set `mouse` to `false` to leave the mouse to the terminal.

## Copy

`/copy` or Ctrl+X copies the last answer.

tlruby uses `pbcopy`, `wl-copy`, `xclip`, `xsel` or, in WSL, PowerShell. Over
SSH, or with none of them, it asks the terminal to take the text (OSC 52). Not
every terminal accepts that, and many limit the length.

## Status lines

Below the input box, tlruby shows the profile (if not the default), the model,
the git branch, how full the context is, the cost, the provider's limits and the
cache. It shows only what it knows.

On a narrow screen the least important parts go first. The profile name stays.
A screen with fewer than 16 rows gets one status row. Choose the parts with the
`statusArea` setting.

## The to-do panel

Above the input box, the panel shows the open items, how many are left and how
many are done. It says `paused` after you had the model stop or wait. See
[To-do list](usage.md#to-do-list-todo).

## Small screens

On a narrow or low screen the start picture gets smaller or goes away, and lists
and rows are cut to fit.

## Motion

While a run goes on, some things move. Set `motion` to `off` to stop that. The
value `full` does the same as `subtle` today. tlruby also stops moving when the
system asks for less motion (GNOME and macOS). Over SSH it draws less often.

## Window title and progress

The window title reads `tlruby - name - folder`, without the name when the
session has none. Terminals that can show progress get it too. Turn these off
with `terminal.showTerminalTitle` and `terminal.showTerminalProgress`.

## When the terminal is odd

At the start tlruby asks the terminal what keys it can tell apart and what its
background is. If a terminal answers badly, set `TLRUBY_NO_KEYBOARD_QUERY=1`.
Then Shift+Enter may act as Enter. Use Ctrl+J for a new line.
