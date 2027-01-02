# Install

tlruby is installed from RubyGems.org with `gem install -E tlruby`, from its
releases on GitHub, or built from a checkout of the source. It is not on the npm
registry. To run a checkout without
installing it, see the [README](../../README.md#install-from-a-checkout).

## What you need

- Ruby 3.3 or newer. tlruby never installs Ruby. See
  [ruby-lang.org](https://www.ruby-lang.org/en/documentation/installation/).
- A C compiler and `make`, because some of the gems tlruby needs are built on
  your machine. With the Ruby of a Linux distribution you also need its
  development headers (`ruby-dev` or `ruby-devel`).
- Rust with `cargo`, 1.88 or newer, from [rustup.rs](https://rustup.rs), only
  where the gems that draw the screen have no prebuilt package for your system.
  They have one for macOS and for Linux on x86_64, aarch64 and 32-bit ARM.
- The network: the gems tlruby needs come from your RubyGems sources.
- Linux or macOS. tlruby is developed on Linux. Its tests run on Linux with Ruby
  3.3, 3.4 and 4.0 and on macOS (arm64) with Ruby 4.0, and it was tried on a
  real Mac. It does not support Windows; see [Windows](windows.md).

## From a release

A release on the [releases page](https://github.com/hwiorn/tlruby/releases)
holds three files: the gem, the npm package with that same gem inside, and
`SHA256SUMS` with their hashes. Set `V` to a version from that page:

```sh
V=0.1.0
release=https://github.com/hwiorn/tlruby/releases/download/v$V
```

With npm or npx you also need Node 18 or newer. Run tlruby without installing
it:

```sh
npx $release/tlruby-$V.tgz
```

Or install the `tlruby` command:

```sh
npm install -g $release/tlruby-$V.tgz
```

With RubyGems, download the file first:

```sh
curl -LO $release/tlruby-$V.gem
gem install -E ./tlruby-$V.gem
```

`-E` writes the `tlruby` command so that it takes the `ruby` of your `PATH`.
Without it, a Ruby 3 that finds itself from its own folder, such as the ones
mise downloads, writes a command that looks for `ruby` beside itself. That fails
when your gems are in a folder of your own, as with `GEM_HOME` or a user
install.

### Check the hashes

Download `SHA256SUMS` beside the file, and compare them before you install it:

```sh
curl -LO $release/tlruby-$V.tgz
curl -LO $release/SHA256SUMS
grep tlruby-$V.tgz SHA256SUMS | sha256sum -c
npm install -g ./tlruby-$V.tgz
```

The check prints the name of the file and `OK`; do not install a file that fails
it. For the gem, name `tlruby-$V.gem` instead. On macOS, use `shasum -a 256 -c`
in place of `sha256sum -c`.

### What npx keeps

npx asks before it downloads a package for the first time. It keeps what it
installed in its cache, the `_npx` folder below `npm config get cache`. When you
give the same address again it runs that copy, but it still asks GitHub for the
file first, so it needs the network. Use `npm install -g` for a command that does
not. To remove the copies, remove the `_npx` folder.

## Build the gem yourself

In the checkout:

```sh
gem build tlruby.gemspec
gem install -E ./tlruby-0.1.0.gem
tlruby
```

The name of the file carries the version that `gem build` says. The files go to
your gem folder, which `gem env gemdir` names. To remove them, however you
installed the gem:

```sh
gem uninstall tlruby
```

## Build the npm package yourself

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

`script/release_files` writes all three files of a release into `pkg/release`.

## How the npm package runs

npm runs no script when it installs the package. To remove what npm installed:
`npm uninstall -g tlruby`.

### Which Ruby it takes

The launcher takes the first of these that is Ruby 3.3 or newer and older than
4.2, from which on the ratatui-rb gem has no build yet:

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

When a newer version starts, the launcher removes the installations of older
versions. It keeps the newest of those, so that you can go back, and the ones a
running tlruby uses. It removes only folders that hold its mark, so those of a
launcher from before this stay. Nothing is removed by `--version`. To remove all
installations, remove the folder above. The next run installs again. Your
settings, keys and sessions are not there.
