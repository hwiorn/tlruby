#!/usr/bin/env node
// Starts tlruby with a Ruby of this computer that it runs on. On the first run
// for a Ruby it installs the gem in this package, and the gems that one needs,
// into a folder of tlruby's own.
'use strict';

const { spawn, spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const VERSION = require('../package.json').version;
const GEM = path.join(__dirname, '..', 'gem', `tlruby-${VERSION}.gem`);
// The Rubies taken: from OLDEST on, and older than BEFORE, from which on the
// ratatui-rb gem has no build (its required_ruby_version).
const OLDEST = '3.3';
const BEFORE = '4.2';
const NEEDED = `Ruby ${OLDEST} or newer, older than ${BEFORE}`;
// Written into each installation: only a folder that holds it is ever removed.
const MARK = '.tlruby-npm';
// How an installation is named: version, Ruby and platform.
const INSTALLATION = /^(\d+\.\d+\.\d+(?:[-.][\w.-]+?)??)-ruby\d+\.\d+\.\d+-[\w.-]+$/;
// What would let the folder tlruby is started in, or the user's own Ruby
// settings, into the search for Ruby and into the installation.
const RUBY_SETTINGS = /^(RUBYOPT|RUBYLIB|RUBYGEMS_GEMDEPS|GEM_.*|BUNDLE_.*)$/;
const ASK = 'require "rbconfig"; puts RUBY_ENGINE, RUBY_VERSION, RbConfig::CONFIG["arch"], RbConfig.ruby';
// What the `gem` command does, without looking for that command.
const INSTALL = 'require "rubygems/gem_runner"; Gem::GemRunner.new.run(ARGV)';
// Gems are taken from the installation through RubyGems, not the environment,
// so that what tlruby runs sees the user's own. Ruby reads RUBYLIB even where
// it leaves RUBYOPT alone, so that one is kept out and given back here.
const START = `
own, folder, version = ARGV.shift(3)
ENV["RUBYLIB"] = own.delete_prefix("=") unless own.empty?
Gem.paths = { "GEM_HOME" => folder, "GEM_PATH" => folder }
load Gem.activate_bin_path("tlruby", "tlruby", version)
`;

let child = null;
let interrupted = null;

function say(text) {
  fs.writeSync(2, `${text}\n`);
}

function fail(text) {
  say(text);
  process.exit(1);
}

function rubyEnvironment() {
  return Object.fromEntries(Object.entries(process.env).filter(([name]) => !RUBY_SETTINGS.test(name)));
}

function isProgram(file) {
  try {
    fs.accessSync(file, fs.constants.X_OK);
    return fs.statSync(file).isFile();
  } catch {
    return false;
  }
}

function entries(folder) {
  try {
    return fs.readdirSync(folder).map((name) => path.join(folder, name));
  } catch {
    return [];
  }
}

// What the ruby at `file` says of itself, or null when it cannot be run. It is
// run in the home folder: a version manager's shim reads the folder it is in.
function ask(file) {
  const home = fs.existsSync(os.homedir()) ? os.homedir() : '/';
  const result = spawnSync(file, ['--disable=gems,rubyopt', '-e', ASK], {
    cwd: home, env: { ...rubyEnvironment(), PWD: home }, encoding: 'utf8', timeout: 10000,
  });
  if (result.status !== 0) return null;

  const [engine, version, arch, executable] = result.stdout.split('\n');
  return { engine, version, arch, executable };
}

function suits(ruby) {
  if (!ruby || ruby.engine !== 'ruby') return false;

  const against = (bound) => ruby.version.localeCompare(bound, 'en', { numeric: true });
  return against(OLDEST) >= 0 && against(BEFORE) < 0;
}

function saying(ruby) {
  if (!ruby) return 'cannot be run';

  return `is ${ruby.engine === 'ruby' ? 'Ruby' : ruby.engine} ${ruby.version}`;
}

// The first program of that name in PATH. A relative folder there would be one
// of the project.
function onPath(name) {
  return (process.env.PATH || '').split(path.delimiter)
    .filter((folder) => path.isAbsolute(folder))
    .map((folder) => path.join(folder, name))
    .find(isProgram);
}

// The released Rubies in the usual places of version managers and Homebrew,
// newest first. No shell hook is run.
function installed() {
  const home = os.homedir();
  const mise = process.env.MISE_DATA_DIR ||
    path.join(process.env.XDG_DATA_HOME || path.join(home, '.local', 'share'), 'mise');
  const managers = [
    path.join(mise, 'installs', 'ruby'),
    path.join(process.env.RBENV_ROOT || path.join(home, '.rbenv'), 'versions'),
    path.join(process.env.ASDF_DATA_DIR || path.join(home, '.asdf'), 'installs', 'ruby'),
    path.join(home, '.rubies'),
    '/opt/rubies',
  ].flatMap(entries);
  const kegs = [process.env.HOMEBREW_PREFIX, '/opt/homebrew', '/usr/local', '/home/linuxbrew/.linuxbrew']
    .filter(Boolean)
    .flatMap((prefix) => entries(path.join(prefix, 'opt')))
    .filter((keg) => /^ruby(@[\d.]+)?$/.test(path.basename(keg)));

  const found = new Map();
  for (const file of [...managers, ...kegs].map((folder) => path.join(folder, 'bin', 'ruby')).filter(isProgram)) {
    const real = fs.realpathSync(file);
    const release = path.basename(path.dirname(path.dirname(real))).match(/^(?:ruby-)?(\d+\.\d+\.\d+)(?:_\d+)?$/);
    if (release) found.set(real, release[1]);
  }
  return [...found].sort(([, one], [, other]) => other.localeCompare(one, 'en', { numeric: true }))
    .map(([file]) => file);
}

function namedRuby(file) {
  if (!path.isAbsolute(file)) fail(`tlruby: TLRUBY_RUBY must be the full path of a ruby, not ${file}`);

  const ruby = ask(file);
  if (!suits(ruby)) {
    fail(`tlruby: TLRUBY_RUBY names ${file}, which ${saying(ruby)}; tlruby needs ${NEEDED}.`);
  }
  return ruby;
}

function noRuby(seen) {
  const found = seen.length > 0 ? seen : ['no ruby in PATH, nor in the folders of mise, rbenv, asdf, chruby and Homebrew'];
  const own = process.platform === 'darwin'
    ? 'brew install ruby@3.4'
    : 'sudo apt install ruby-full   (or what your distribution has, if it is one of those)';
  return [
    `tlruby: needs ${NEEDED}, and none was found.`,
    'Found:',
    ...found.map((line) => `  ${line}`),
    'Install one, for example with:',
    '  mise use -g ruby@3.4   (https://mise.jdx.dev)',
    `  ${own}`,
    'Other ways: https://www.ruby-lang.org/en/documentation/installation/',
    'To name a Ruby yourself, set TLRUBY_RUBY to the full path of its ruby.',
  ].join('\n');
}

function findRuby() {
  if (process.env.TLRUBY_RUBY) return namedRuby(process.env.TLRUBY_RUBY);

  const seen = [];
  for (const places of [() => [onPath('ruby')].filter(Boolean), installed]) {
    for (const file of places()) {
      const ruby = ask(file);
      if (suits(ruby)) return ruby;

      seen.push(`${file} ${saying(ruby)}`);
    }
  }
  return fail(noRuby(seen));
}

function dataFolder() {
  const named = process.env.XDG_DATA_HOME;
  const usual = process.platform === 'darwin' ? ['Library', 'Application Support'] : ['.local', 'share'];
  const base = named && path.isAbsolute(named) ? named : path.join(os.homedir(), ...usual);
  return path.join(base, 'tlruby', 'npm');
}

// Ends this process as `signal` ends one, so that a shell sees the same.
function die(signal) {
  process.removeAllListeners(signal);
  process.exitCode = 128 + os.constants.signals[signal];
  process.kill(process.pid, signal);
}

function hasTerminal() {
  try {
    fs.closeSync(fs.openSync('/dev/tty'));
    return true;
  } catch {
    return false;
  }
}

// The launcher stays until Ruby has ended and passes signals on. Those of the
// keys of a terminal, Ctrl+C and Ctrl+\, reach every process of the job, so Ruby
// has them already: sent on, they would come twice.
function listen() {
  const terminal = hasTerminal();
  for (const signal of ['SIGTERM', 'SIGHUP', 'SIGINT', 'SIGQUIT']) {
    const typed = terminal && (signal === 'SIGINT' || signal === 'SIGQUIT');
    process.on(signal, () => {
      interrupted = signal;
      if (!child) die(signal);
      else if (!typed) child.kill(signal);
    });
  }
}

// Resolves with how the program ended and what it wrote to its pipes.
function run(command, args, options) {
  return new Promise((resolve, reject) => {
    const written = [];
    child = spawn(command, args, options);
    for (const pipe of [child.stdout, child.stderr]) {
      if (pipe) pipe.on('data', (data) => written.push(data));
    }
    child.on('error', reject);
    child.on('close', (code, signal) => {
      child = null;
      resolve({ code, signal, written: Buffer.concat(written).toString() });
    });
  });
}

function remove(folder) {
  fs.rmSync(folder, { recursive: true, force: true });
}

function alive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code !== 'ESRCH';
  }
}

// Removes what launchers that are gone left under a name `kind` matches, which
// holds the number of their process.
function removeLeftovers(root, kind, removing) {
  for (const folder of entries(root)) {
    const left = path.basename(folder).match(kind);
    if (left && !alive(Number(left[1]))) removing(folder);
  }
}

// An empty folder to install into, after removing what launchers that are gone
// left half installed.
function stagingFolder(root) {
  try {
    fs.mkdirSync(root, { recursive: true });
    removeLeftovers(root, /^\.installing-(\d+)-/, remove);
    return fs.mkdtempSync(path.join(root, `.installing-${process.pid}-`));
  } catch (error) {
    return fail(`tlruby: cannot write to ${root}: ${error.message}\n` +
      'Make that folder writable, or set XDG_DATA_HOME to one that is.');
  }
}

// Negative when version `one` is before `other`. A pre-release is before its
// release.
function compareVersions(one, other) {
  const [[release, early], [its, itsEarly]] = [one, other]
    .map((version) => version.match(/^(\d+\.\d+\.\d+)[-.]?(.*)$/).slice(1));
  const order = release.localeCompare(its, 'en', { numeric: true });
  if (order !== 0 || early === itsEarly) return order;
  if (!early || !itsEarly) return early ? -1 : 1;

  return early.localeCompare(itsEarly, 'en', { numeric: true });
}

// The folders below `root` named as installations are. A link is none.
function installations(root) {
  return fs.readdirSync(root, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map(({ name }) => ({ name, version: (name.match(INSTALLATION) || [])[1] }))
    .filter(({ version }) => version);
}

// The command lines of the programs that run, or null when they cannot be had.
function commandLines() {
  const ps = onPath('ps');
  if (!ps) return null;

  const listed = spawnSync(ps, ['axww', '-o', 'args='], {
    encoding: 'utf8', timeout: 5000, maxBuffer: 64 * 1024 * 1024,
  });
  return listed.status === 0 ? listed.stdout : null;
}

// A failure to remove is told and never stops the start.
function discard(folder) {
  try {
    remove(folder);
  } catch (error) {
    say(`tlruby: could not remove ${folder}: ${error.message}`);
  }
}

// Removes the installations of versions before this one that the launcher
// made, except the newest of those versions, to go back to, and those a running
// program names: tlruby runs with its installation among its arguments.
function removeOld(root) {
  try {
    removeLeftovers(root, /^\.removing-(\d+)-/, discard);
    const earlier = installations(root).filter(({ version }) => compareVersions(version, VERSION) < 0);
    const back = earlier.map(({ version }) => version).sort(compareVersions).pop();
    const old = earlier.filter(({ name, version }) => version !== back &&
      fs.lstatSync(path.join(root, name, MARK), { throwIfNoEntry: false })?.isFile());
    const running = old.length > 0 ? commandLines() : null;
    if (running === null) return;

    for (const { name } of old.filter((one) => !running.includes(one.name))) {
      // Renamed first, so that no launcher takes a half removed one for whole.
      const going = path.join(root, `.removing-${process.pid}-${name}`);
      fs.renameSync(path.join(root, name), going);
      discard(going);
    }
  } catch (error) {
    say(`tlruby: could not remove old installations in ${root}: ${error.message}`);
  }
}

// Installs into a folder of its own and renames that to `target` when all is
// there, so that `target` is never half done. False when a signal stopped it.
async function install(ruby, root, target) {
  const staging = stagingFolder(root);
  say(`tlruby: first run: installing tlruby ${VERSION} and the gems it needs into ${target} (Ruby ${ruby.version})`);
  const env = {
    ...rubyEnvironment(), GEM_HOME: staging, GEM_PATH: staging, GEM_SPEC_CACHE: path.join(staging, 'specs'),
  };
  const ended = await run(ruby.executable, [
    '--disable=rubyopt', '-e', INSTALL, '--',
    'install', GEM, '--install-dir', staging, '--no-document', '--no-user-install',
  ], { cwd: staging, env, stdio: ['ignore', 'pipe', 'pipe'] });

  if (interrupted || ended.code !== 0) {
    remove(staging);
    if (interrupted) {
      die(interrupted);
      return false;
    }
    fail(`${ended.written}tlruby: the installation failed and nothing was installed; gem says why above.\n` +
      'The folder gem names above is removed already. Check that the network reaches your gem sources,\n' +
      `that a C compiler and make are installed and that ${root} is writable, then run tlruby again.`);
  }

  remove(path.join(staging, 'specs'));
  fs.writeFileSync(path.join(staging, MARK), '');
  try {
    fs.renameSync(staging, target);
  } catch (error) {
    remove(staging);
    // Another first run was quicker.
    if (!fs.existsSync(target)) throw error;
  }
  return true;
}

async function main() {
  const ruby = findRuby();
  const root = dataFolder();
  const folder = path.join(root, `${VERSION}-ruby${ruby.version}-${ruby.arch}`);
  listen();
  if (!fs.existsSync(folder) && !(await install(ruby, root, folder))) return;

  const args = process.argv.slice(2);
  if (!args.includes('--version') && !args.includes('-v')) removeOld(root);
  const { RUBYLIB: lib, ...env } = process.env;
  const own = lib === undefined ? '' : `=${lib}`;
  const { code, signal } = await run(ruby.executable, [
    '--disable=rubyopt', '-e', START, '--', own, folder, VERSION, ...args,
  ], { env, stdio: 'inherit' });
  if (signal) die(signal);
  else process.exitCode = code;
}

main().catch((error) => fail(`tlruby: ${error.message}`));
