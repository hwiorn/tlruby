# tlruby

A terminal coding agent written in Ruby.

```sh
npx tlruby
```

or

```sh
npm install -g tlruby
tlruby
```

This package holds a small launcher and the tlruby gem. It needs Ruby 3.3 or
newer on your computer, a C compiler and make. It does not install Ruby, and npm
runs no script when it installs the package.

On the first run the launcher says what it installs and where, and installs the
gem and the gems that one needs into a folder of its own:

- Linux: `~/.local/share/tlruby/npm`
- macOS: `~/Library/Application Support/tlruby/npm`
- anywhere `XDG_DATA_HOME` is set: `tlruby/npm` below it

Your own gem folder and the Gemfile of your project are not touched. Later runs
start at once. Remove the folder above to remove the installations.

To choose the Ruby, set `TLRUBY_RUBY` to the full path of its `ruby`.

tlruby is developed and tested on Linux. It is not tested on macOS, and it does
not support Windows.

tlruby includes code adapted from other projects; see `NOTICE`. It is under the
MIT licence; see `LICENSE`.
