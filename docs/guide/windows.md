# Windows

tlruby is developed and tested on Linux, and its tests run on macOS too. It has
never been run on Windows, neither natively nor in WSL. This page says what the
code and its dependencies lead one to expect.

## WSL

WSL runs Linux, so tlruby is meant to run there as it does on Linux: install it
inside the distribution, as [Install](install.md) says for Linux. None of that
has been tried.

This is written for WSL and tried only with stand-ins in the tests:

- [Some default keys](keys.md#windows-and-wsl) differ, because the terminal
  takes the usual ones.
- Copying, and pasting text or an image, go through `powershell.exe`.

## Native Windows

It is not supported. The npm package names Linux and macOS only, so npm refuses
to install it.

The gem may install: ratatui-rb, which draws the screen, is built and tested for
Windows on x64 and Arm. That is the library alone. From reading tlruby's own
code, tlruby is not expected to work:

- The error log, which is loaded at the start, opens files with a flag of
  Linux and macOS that Ruby on Windows does not have. tlruby would stop there.
- The full screen asks to be told of signals that Windows does not have.
- The `bash` tool, commands in settings and hooks, and the reading of Git's
  state start programs the way Linux and macOS do, and several of them need
  `/bin/sh` or bash.

The default keys for Windows are written and have never been run. A change of
the terminal's theme is not reported there.
