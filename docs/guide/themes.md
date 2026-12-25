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

A value in Pi's form `light-name/dark-name` counts as `system`.

## How `system` works

tlruby asks the terminal for its background colour. Where the terminal tells of
a change from light to dark, tlruby follows while it runs. Where the background
cannot be learnt, it uses colours that can be read on black and on white.

`/status` says which theme is on and how tlruby learnt the background.

Themes of Pi, with colours of your own, are not supported.
