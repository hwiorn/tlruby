# Themes

tlruby has three themes: `system`, `light` and `dark`.

| Theme | What you get |
|---|---|
| `system` | Follows the terminal's background. This is the default |
| `light` | Colours for a light background, whatever the terminal says |
| `dark` | Colours for a dark background, whatever the terminal says |

A theme changes the colours of the whole screen together. tlruby does not paint
the terminal's background. Only the band behind your own messages and the second
row of the status area are filled.

## Choose a theme

- `/theme` opens the list. The screen changes as you move. Enter keeps the theme
  and saves it in your settings. Esc brings the old one back.
- `/theme dark` takes that theme at once and saves it.
- `--use-theme light` is for this run only and saves nothing.
- The `theme` setting does the same as a choice in `/theme`. See
  [Settings](settings.md). A project cannot set it.

A value of the form `light-name/dark-name` counts as `system`.

## How `system` works

tlruby asks the terminal for its background colour when it starts, and again
after a suspend or the external editor. A terminal that knows mode 2031 also
reports a change between light and dark. tlruby then asks for the colour again
and follows the answer at once, while it runs, so a report that is wrong changes
nothing. With another terminal the theme stays until tlruby asks again.
Where the background cannot be learnt, it uses colours that can be read on black
and on white.

`/status` says which theme is on and how tlruby learnt the background.

On Windows no change is reported.

Themes with colours of your own are not supported.
