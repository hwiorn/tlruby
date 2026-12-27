# Keys

Press `?` in an empty input box to see the keys that are set now, in a
[window](screen.md#windows) that Esc closes. It works in an empty box only, as
does Ctrl+D to quit.

## Change keys

Put a `keybindings.json` in your profile folder, usually
`~/.tlruby/agent/keybindings.json`. Each entry is an action and one key, or an
action and a list of keys.

```json
{
  "tui.editor.undo": "ctrl+x",
  "tui.input.newLine": ["shift+enter", "ctrl+j"]
}
```

An unknown action gives a warning and is ignored. Some action names that tlruby
does not have yet are accepted and do nothing. If the file cannot be read, the
default keys are used and tlruby says why.

A key you give to one action is taken from the default keys of the others where
both are read: with the file above, Ctrl+X undoes and no longer copies the last
answer. The input box, an open list and the search of the conversation each read
their own keys, so a key stays where the other action is read alone. With
`app.session.delete` on `ctrl+c`, Ctrl+C deletes in the list of sessions and
still clears the input box. `?` shows the keys of each action.

One key to stop a run and one to quit are always left: a key that the file would
take as the last of them stays where it was. An empty list turns an action off,
also these.

Where you cannot have what you wrote, or no key is left to stop or to quit,
tlruby says so in one line at the start. So it does for two of your actions on
one key, and for a key that a terminal without the enhanced keyboard protocol
sends like the key of another action (Ctrl+I like Tab, Ctrl+M like Enter,
Ctrl+[ like Esc, Ctrl+H like Backspace, Ctrl+- like Ctrl+7, Ctrl+\ like Ctrl+4,
Ctrl+] like Ctrl+5, Ctrl+^ like Ctrl+6, and Ctrl+Shift with a letter like Ctrl
with it).

A terminal without the enhanced keyboard protocol does not say that a key is
held. Of presses of Esc or Ctrl+C that follow each other within a tenth of a
second only one counts; two that waited together while tlruby was busy count as
two. Such a terminal also sends Esc as one byte, so while tlruby is busy two
presses of Esc can arrive as one, and Esc and the next key as Alt with that key.

## Default keys on Linux and macOS

| Action | Keys | What it does |
|---|---|---|
| `app.interrupt` | `escape` | Stop the run, or close what is open |
| `app.clear` | `ctrl+c` | Clear the box. Twice within two seconds: quit |
| `app.exit` | `ctrl+d` | Quit, in an empty box |
| `app.suspend` | `ctrl+z` | Stop the program. `fg` brings it back |
| `app.help.show` | `?` | Show the keys, in an empty box |
| `app.message.followUp` | `alt+enter` | Queue a message for after the run |
| `app.message.dequeue` | `alt+up` | Take queued messages back |
| `app.message.copy` | `ctrl+x` | Copy the last answer |
| `app.editor.external` | `ctrl+g` | Write in your editor |
| `app.history.search` | `ctrl+r` | Search what you sent before |
| `app.clipboard.pasteImage` | `ctrl+v` | Paste from the clipboard |
| `app.model.select` | `ctrl+l` | Choose a model |
| `app.model.cycleForward` | `ctrl+p` | Next model |
| `app.model.cycleBackward` | `shift+ctrl+p` | Model before |
| `app.tools.expand` | `ctrl+o` | Open or close every tool output |
| `app.session.expand` | `ctrl+e` | Session details, in the list of sessions |
| `app.session.transcript` | `ctrl+t` | Whole transcript, in the list of sessions |
| `app.session.rename` | `ctrl+r` | Rename a session, in the list of sessions |
| `app.session.delete` | `ctrl+d` | Delete a session, in the list of sessions |
| `app.session.deleteNoninvasive` | `ctrl+backspace` | The same, while nothing is searched |
| `app.todo.toggle` | `alt+t` | Show or hide the to-do list |
| `app.children.list` | `alt+a` | Open the subagents list (filtered /tasks) |
| `tui.input.submit` | `enter` | Send |
| `tui.input.newLine` | `shift+enter` `ctrl+j` | New line |
| `tui.input.tab` | `tab` | Complete a command |
| `tui.editor.historyPrevious` | none | Earlier input |
| `tui.editor.historyNext` | none | Later input |
| `tui.editor.cursorUp` | `up` | Up, then earlier input |
| `tui.editor.cursorDown` | `down` | Down, then later input |
| `tui.editor.cursorLeft` | `left` `ctrl+b` | Left |
| `tui.editor.cursorRight` | `right` `ctrl+f` | Right |
| `tui.editor.cursorWordLeft` | `alt+left` `ctrl+left` `alt+b` | One word left |
| `tui.editor.cursorWordRight` | `alt+right` `ctrl+right` `alt+f` | One word right |
| `tui.editor.cursorLineStart` | `home` `ctrl+a` | Start of line |
| `tui.editor.cursorLineEnd` | `end` `ctrl+e` | End of line |
| `tui.editor.jumpForward` | `ctrl+]` | Jump forward to a character |
| `tui.editor.jumpBackward` | `ctrl+alt+]` | Jump back to a character |
| `tui.editor.pageUp` | `pageUp` `ctrl+pageUp` | A page up in the box |
| `tui.editor.pageDown` | `pageDown` `ctrl+pageDown` | A page down in the box |
| `tui.editor.deleteCharBackward` | `backspace` `shift+backspace` | Delete left |
| `tui.editor.deleteCharForward` | `delete` `shift+delete` `ctrl+d` | Delete right |
| `tui.editor.deleteWordBackward` | `ctrl+w` `alt+backspace` | Delete a word left |
| `tui.editor.deleteWordForward` | `alt+d` `alt+delete` | Delete a word right |
| `tui.editor.deleteToLineStart` | `ctrl+u` | Delete to the start of the line |
| `tui.editor.deleteToLineEnd` | `ctrl+k` | Delete to the end of the line |
| `tui.editor.yank` | `ctrl+y` | Put back what was deleted |
| `tui.editor.yankPop` | `alt+y` | An older deletion instead |
| `tui.editor.undo` | `ctrl+-` `ctrl+7` | Undo |
| `tui.select.up` | `up` | Up in a list |
| `tui.select.down` | `down` | Down in a list |
| `tui.select.pageUp` | `pageUp` | A page up in a list |
| `tui.select.pageDown` | `pageDown` | A page down in a list |
| `tui.select.confirm` | `enter` | Choose |
| `tui.select.cancel` | `escape` `ctrl+c` | Close the list |
| `tui.altScreen.pageUp` | `pageUp` | Scroll the conversation up |
| `tui.altScreen.pageDown` | `pageDown` | Scroll the conversation down |
| `tui.altScreen.top` | `ctrl+home` | To the start |
| `tui.altScreen.bottom` | `ctrl+end` | To the newest line |
| `tui.altScreen.search` | `ctrl+shift+f` | Search the conversation |
| `tui.altScreen.searchNext` | `enter` `ctrl+g` | Next match |
| `tui.altScreen.searchPrevious` | `shift+enter` `ctrl+shift+g` | Match before |
| `tui.altScreen.searchClose` | `escape` | Close the search |

## Windows and WSL

Some default keys are different on Windows, where the terminal takes the usual
ones:

- `app.model.cycleBackward`: `alt+p`
- `app.message.followUp`: `ctrl+q`
- `app.message.dequeue`: `alt+q`
- `app.clipboard.pasteImage`: `alt+v` and `ctrl+v`
- `tui.altScreen.search`: `ctrl+f`
- Undo: `ctrl+z` on Windows, `alt+z` in WSL, and `ctrl+7` on both. There is no
  suspend key on Windows.

tlruby does not support native Windows and has not been run on Windows or WSL;
see [Windows](windows.md).

## Old terminals

Shift+Enter and some keys with Ctrl and Shift need a terminal with the enhanced
keyboard protocol. Without it, use Ctrl+J for a new line.

## Esc, step by step

Esc does one thing at a press, the first of these that applies:

1. Closes a list, a question or the search.
2. Stops what is going on: your command, a summary, a wait, or the run.
3. With text in the box: a first press asks, a second clears. Up brings it
   back.
4. With an empty box and a conversation with branches: a second press opens the
   list of branches.
