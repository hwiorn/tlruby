# Install

Nothing is published yet: there is no released gem and no npm package. Today you
build both from a checkout of the source. To run the checkout itself, see the
[README](../../README.md#install-from-a-checkout).

## What you need

- Ruby 3.3 or newer. tlruby never installs Ruby. See
  [ruby-lang.org](https://www.ruby-lang.org/en/documentation/installation/).
- A C compiler and `make`, because some of the gems tlruby needs are built on
  your machine. With the Ruby of a Linux distribution you also need its
  development headers (`ruby-dev` or `ruby-devel`).
- The network, once: the gems tlruby needs come from your RubyGems sources.
- tlruby is developed and tested on Linux. It is not tested on macOS, and it
  does not support Windows.

## With gem

In the checkout:

```sh
gem build tlruby.gemspec
gem install ./tlruby-0.1.0.gem
tlruby
```

The name of the file carries the version that `gem build` says. The files go to
your gem folder, which `gem env gemdir` names. To remove them:

```sh
gem uninstall tlruby
```

## With npm or npx

The npm package holds a small launcher and the gem of the same version. It also
needs Node 18 or newer. Build it in the checkout:

```sh
script/npm_package
npm pack ./pkg/npm
```

The second command writes a file such as `tlruby-0.1.0.tgz`. Install it, or run
it without installing:

```sh
npm install -g ./tlruby-0.1.0.tgz
tlruby
npx -p ./tlruby-0.1.0.tgz tlruby
```

npm runs no script when it installs the package. To remove what npm installed:
`npm uninstall -g tlruby`.

### Which Ruby it takes

The launcher takes the first of these that is Ruby 3.3 or newer:

1. The `ruby` of your `PATH`.
2. The newest one in the folders of mise, rbenv, asdf, chruby and Homebrew. No
   shell hook runs.

The launcher looks from your home folder, so a `.ruby-version` file of a project
does not choose it. A version manager that puts the Ruby of a project into your
`PATH` still does.

To name the Ruby yourself, set `TLRUBY_RUBY` to the full path of its `ruby`.
Then no other is tried.

### Where the files go

On its first run the launcher says in one line what it installs and where. Each
version of tlruby and of Ruby has a folder of its own:

| System | Folder |
|---|---|
| Linux | `~/.local/share/tlruby/npm` |
| macOS | `~/Library/Application Support/tlruby/npm` |
| With `XDG_DATA_HOME` set | `tlruby/npm` below it |

Your own gem folder, and the Gemfile and `RUBYOPT` of where you start, have no
part in it. The commands the model runs get your environment as you had it.

If the installation fails, for example without the network, the launcher shows
what `gem` said and leaves nothing half done. Run `tlruby` again.

The launcher removes no older version. To remove the installations, remove the
folder above. The next run installs again. Your settings, keys and sessions are
not there.
