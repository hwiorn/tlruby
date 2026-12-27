# The full screen

By default, tlruby draws on the terminal's alternate screen. When you leave, the
conversation is not in the terminal's own scrollback. It is in the session: run
the `tlruby --resume <id>` line that tlruby prints on leaving.

## Regular terminal mode

Use `tlruby --tui-mode regular` to keep completed conversation lines in the
terminal's own scrollback. The editor and unfinished replies stay live below
them. The terminal handles text selection on the main screen.

PageUp or PageDown opens the same conversation in a full-screen history viewer.
You can search it with Ctrl+Shift+F. Esc closes an open search or dialog first;
another Esc returns to the live editor without clearing your draft or stopping
the reply. Lines received while reading appear in scrollback on return.

## Scrolling and search

- PageUp and PageDown scroll, also with text in the input box; Ctrl+PageUp and
  Ctrl+PageDown page the box. While a list is open under the box, PageUp and
  PageDown page the list. The mouse wheel scrolls too. Alt makes it faster.
- While you are scrolled up, new lines do not move the view. A mark at the foot
  of the conversation leads back: `↓ Bottom · Ctrl+End`, or `↓ New messages`
  when something came meanwhile. Click it, or press Ctrl+End, to go to the
  newest line. It names the key that you set, and is shorter on a narrow screen.
  With the mouse off it is a reminder of the key.
- Ctrl+Home goes to the start.
- Ctrl+Shift+F searches the conversation. Enter goes to the next match,
  Shift+Enter to the one before, Esc closes. On Windows and WSL it is Ctrl+F.

## Windows

`/status`, `/usage`, the list of keys (`?`), a hook chosen in `/hooks`, the
details of a session and the text of a skill open in a window over the
conversation or the list. They add nothing to the conversation. The
conversation goes on behind the window while the model answers, and Esc or
Ctrl+C closes the window without stopping the run. What is in the input box,
and the place and the search of a list, stay. A session or a skill whose file
changed or went away meanwhile says so in its window.

Questions before something is deleted, or before a folder is trusted, open in a
window too. Up and Down choose, Enter takes the choice, and the safe one is
chosen at first. Nothing is answered by itself, and there is no time limit.

A call of a tool that the rules do not clear opens a window with the reason, the
tool and all it was given. It offers "Once", "This session", "Always" and "No",
and it starts at "No". "Once" runs this call now. "This session" permits the
same call until you leave, and "Always" saves that permission in
`permissions.json` in your profile. A command that would run without the
sandbox, because the system cannot enforce it or because you are asked to run a
stopped command again outside it, offers only "Once" and "No". Without a screen
or a client that can answer, the call is refused. See
[Privacy and security](privacy.md).

A hook may also ask you to approve a call of a tool. Its window shows the hook's
question, the tool and all it was given, offers Yes and No, and starts at No.

In both windows, PageUp, PageDown and the mouse wheel scroll, Up and Down
choose, and Enter takes the choice. Esc or Ctrl+C refuses the call, and the run
goes on. What you type and paste meanwhile goes into the input box, Ctrl+V with
a picture too; where a list with a search was open, it goes into that search. So
that typing cannot answer by accident, the window takes Up, Down, Enter, Esc and
Ctrl+C only once it has been there, with nothing typed, for half a second.

- Up and Down scroll a line, PageUp and PageDown a page, Home and End go to the
  ends. The mouse wheel scrolls too. `↑ more` and `↓ more` say that there is
  more.
- The search key of the conversation searches the window. Esc closes the search
  first.
- Drag to select text. It is copied when you let go.
- The bottom row of a window names its keys.

A screen under 60 columns or 16 rows is all window.

## Tool output

The screen shows a part of a long tool output: the end of what a command
printed, the start of anything else, and how many more lines there are. Ctrl+O
opens every output and closes them again. The whole of each is also in the
transcript of the saved session: open the list with `/resume`, choose the
session and press Ctrl+T.

## Characters you would not see

Some characters show as nothing or turn the reading direction, so that a file
name or a command could look like another one. In tool titles, tool output,
diffs, notices, lists and questions such a character is shown by its number,
such as `<U+202E>`. In the words of an answer and of your own messages the
characters that turn the direction are left out. Emoji and the joiners of
languages that need them stay as they are. Only the screen changes: the model
and the files get the text as it was.

Control characters in output and in the words of an answer are left out, with
the terminal sequences they start. The title of a tool leaves them out too, and
shows the number where each stood, such as `<U+001B>`, or `<U+001B…>` when a
whole sequence went with it. The opened call (Ctrl+O) and the question that
approves a call show every character of them by its number, with all that
stands after it: nothing that a command holds is hidden there.

## Diffs

After `edit`, and after `write`, the screen shows what changed: the line
numbers, the removed lines with `-`, the added lines with `+`, and how many of
each beside the name of the file. Where one line took the place of one other,
the words that changed are shown with the colours swapped. Very long lines, and
the later pairs of a very large diff, are shown without that. A new file shows
all its lines as added.

The same colours are used for a unified diff that a command printed, as with
`git diff` or `diff -u`, and for a code block of an answer marked `diff` or
`patch`. Text that only begins with `+` or `-` stays plain. On a terminal with
16 colours the signs alone tell the lines apart. A file of `/export` has the
colours too. The model is sent the same text as before.

`write` shows no diff, and says why, when the old or the new content is larger
than 512KB or is not text, when the old content cannot be read, and when the
path is not a regular file. The file is written all the same.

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

## The start picture

When tlruby starts on a new conversation, it shows a ruby, its name and version,
the model and the folder, and the most used keys under them. A program that
starts tlruby can leave all but the keys out with `tlruby --no-banner`, and so
also a picture a plugin draws in this place. The status line still shows the
model and the folder, and `/status` the version.

## Small screens

On a narrow or low screen the start picture gets smaller or goes away, and lists
and rows are cut to fit.

## Motion

While a run goes on, some things move. Set `motion` to `off` to stop that. The
value `full` does the same as `subtle` today. tlruby also stops moving when the
system asks for less motion (GNOME and macOS). Over SSH it draws less often.

### Effects from a Ruby plugin

In a plugin you trust, define a drawing and attach it to a point. This example
replaces only the working words, leaving the interrupt key to tlruby:

```ruby
TLRuby.plugin("shine") do |context|
  context.effect(:bright) { |scene| [[scene.text, :tool]] }
  context.animate(:status_words, effect: :bright, state: :working)
end
```

The points are `status_words`, `status_icon`, `tool_icon`, `tool_result`,
`streaming_text` and `banner`. Draw from the given state and time; don't start
a timer. When motion is off, `scene.at` is `nil`. If a drawing raises, exceeds
its space or repeatedly misses its budget, tlruby reports the plugin and
point. The previous registration takes over, or the built-in indicator stays
still until the failing registration is removed. Other points keep working.

## Window title and progress

The window title reads `tlruby - name - folder`, without the name when the
session has none. Terminals that can show progress get it too. Turn these off
with `terminal.showTerminalTitle` and `terminal.showTerminalProgress`.

## When the terminal is odd

At the start tlruby asks the terminal what keys it can tell apart and what its
background is. If a terminal answers badly, set `TLRUBY_NO_KEYBOARD_QUERY=1`.
Then Shift+Enter may act as Enter. Use Ctrl+J for a new line.
