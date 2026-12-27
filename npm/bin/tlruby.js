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
// An installation being removed, under the number of the process removing it.
const REMOVING = /^\.removing-(\d+)-(.+)$/;
// How long a start waits for another launcher that is removing its installation.
const SETTLE_MS = 2000;
// Node has no flock, so Ruby takes it on the descriptor the launcher passes as
// number 3. The lock stays with that descriptor after this Ruby has ended.
const LOCK = 'exit(File.new(3).flock(File.const_get(ARGV[0]) | File::LOCK_NB) ? 0 : 3)';
const BUSY = 3;
// What would let the folder tlruby is started in, or the user's own Ruby
// settings, into the search for Ruby and into the installation.
const RUBY_SETTINGS = /^(RUBYOPT|RUBYLIB|RUBYGEMS_GEMDEPS|GEM_.*|BUNDLE_.*)$/;
const ASK = 'require "rbconfig"; puts RUBY_ENGINE, RUBY_VERSION, RbConfig::CONFIG["arch"], RbConfig.ruby';
// What the `gem` command does, without looking for that command.
const INSTALL = 'require "rubygems/gem_runner"; Gem::GemRunner.new.run(ARGV)';
// ps writes what it cannot show as `?`, a space, an escape or U+FFFD, so a path
// shown with one of these may stand for another than the one it reads as.
const LOSSY = /[ ?\\\uFFFD]/;
// How a text may differ from the path it stands for: as a program was given it,
// only where its bytes are no UTF-8; as ps lists it, where it was written
// otherwise.
const AS_GIVEN = { unclear: /\uFFFD/, stood: /(\uFFFD)/ };
const AS_LISTED = { unclear: LOSSY, stood: /(\\[0-7]{3}|\\[tnr]|[ ?\uFFFD])/ };
// What a path in a command line can start after.
const BOUNDARY = /(?:^|[\s=:'"]|-I)$/;
// ps axww -o pid= -o args= prints a process number and a nonempty command.
const PROCESS = /^[ \t]*(\d+)[ \t]+\S/;
// The longest path that is looked up, and how many paths, and how many texts
// that may hold one, a cleanup looks into at most.
const PATH_LIMIT = 4096;
const LOOKUP_LIMIT = 16384;
// The most read of a program's arguments, and the most folders that one text
// may stand for.
const ARGUMENTS_LIMIT = 1024 * 1024;
const READINGS_LIMIT = 16;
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

// Whether the launcher's mark is in `folder`: a file, not a link to one.
function isMarked(folder) {
  return fs.lstatSync(path.join(folder, MARK), { throwIfNoEntry: false })?.isFile() === true;
}

function openMark(folder) {
  const { O_RDONLY, O_NOFOLLOW, O_NONBLOCK } = fs.constants;
  try {
    // O_NONBLOCK: what is no file is not waited for.
    return fs.openSync(path.join(folder, MARK), O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  } catch (error) {
    if (['ENOENT', 'ENOTDIR', 'ELOOP'].includes(error.code)) return null;
    throw error;
  }
}

// Whether two looks at the file system found the same file or folder.
function sameFile(one, other) {
  return one?.ino === other.ino && one.dev === other.dev;
}

// Whether the mark at `folder` is still the file `descriptor` was opened on.
function stillThere(folder, descriptor) {
  const now = fs.lstatSync(path.join(folder, MARK), { throwIfNoEntry: false });
  const held = fs.fstatSync(descriptor);
  return held.isFile() && sameFile(now, held);
}

// The folder and the mark in it that are at `folder` now, or null when it is not
// a folder (a link to one is none) that holds the launcher's mark.
function identify(folder) {
  const own = fs.lstatSync(folder, { throwIfNoEntry: false });
  if (!own?.isDirectory()) return null;

  const mark = fs.lstatSync(path.join(folder, MARK), { throwIfNoEntry: false });
  return mark?.isFile() ? { own, mark } : null;
}

function unchanged(folder, checked) {
  const now = identify(folder);
  return now !== null && sameFile(now.own, checked.own) && sameFile(now.mark, checked.mark);
}

// Whether `folder` is an installation without a mark, and the same one before
// and after the mark was looked for: a folder that went away has none either.
function isUnmarked(folder) {
  const before = fs.statSync(folder, { throwIfNoEntry: false });
  if (!before?.isDirectory() || isMarked(folder)) return false;

  return sameFile(fs.statSync(folder, { throwIfNoEntry: false }), before);
}

function flock(ruby, descriptor, mode) {
  const result = spawnSync(ruby.executable, ['--disable=gems,rubyopt', '-e', LOCK, '--', mode], {
    cwd: '/', env: rubyEnvironment(), stdio: ['ignore', 'ignore', 'pipe', descriptor], encoding: 'utf8', timeout: 10000,
  });
  if (result.status === 0) return true;
  if (result.status === BUSY) return false;
  throw new Error(`cannot lock an installation: ${result.error?.message || result.stderr.trim() || result.signal}`);
}

// Locks the installation at `folder` through its mark: LOCK_SH for a launcher
// that starts from it, LOCK_EX for one that removes it. Returns the descriptor
// that holds the lock until it is closed or this process ends, or null when
// there is no mark, another holds the lock, or the folder has been replaced.
function lock(ruby, folder, mode) {
  const descriptor = openMark(folder);
  if (descriptor === null) return null;

  let locked = false;
  try {
    locked = flock(ruby, descriptor, mode) && stillThere(folder, descriptor);
  } finally {
    if (!locked) fs.closeSync(descriptor);
  }
  return locked ? descriptor : null;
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

// The command lines of the programs that run, each after its process number, or
// null when they cannot be had.
function commandLines() {
  const ps = onPath('ps');
  if (!ps) return null;

  // In a locale of ASCII, ps does not write other letters of a path as they are.
  const locale = process.platform === 'darwin' ? 'en_US.UTF-8' : 'C.UTF-8';
  const listed = spawnSync(ps, ['axww', '-o', 'pid=', '-o', 'args='], {
    env: { ...process.env, LC_ALL: locale }, encoding: 'utf8', timeout: 5000, maxBuffer: 64 * 1024 * 1024,
  });
  if (listed.error || listed.status !== 0 || listed.stderr) return null;
  return wholeList(listed.stdout) ? listed.stdout : null;
}

// A diagnostic on stdout is not a list, even when ps succeeded or reported
// some processes. Never use a partial observation to retire an installation.
function wholeList(list) {
  if (!list.endsWith('\n') || list.includes('\0')) return false;

  const lines = list.slice(0, -1).split('\n');
  if (lines.every((line) => PROCESS.test(line))) {
    // The launcher itself cannot have ended before this snapshot.
    return lines.some((line) => line.match(PROCESS)[1] === String(process.pid));
  }

  // An arguments-only listing can identify the Rubies of installations by
  // absolute path. Do not mix it with numbered records or other output.
  return lines.every((line) => line.startsWith('ruby /') && line.includes('/tlruby/npm/')
    && INSTALLATION.test(path.basename(line)));
}

// The mark goes last, so that what an interrupted removal leaves is still known
// as the launcher's. A failure to remove is told and never stops the start.
// Nothing is listed or removed once the folder or its mark is not the one that
// was `checked`; what is gone already was removed by another launcher.
function discard(folder, checked) {
  try {
    if (!unchanged(folder, checked)) return;

    for (const name of fs.readdirSync(folder)) {
      if (name === MARK) continue;
      if (!unchanged(folder, checked)) return;
      remove(path.join(folder, name));
    }
    if (!unchanged(folder, checked)) return;
    fs.unlinkSync(path.join(folder, MARK));
    // Not recursive: what was put there meanwhile is not the launcher's.
    fs.rmdirSync(folder);
  } catch (error) {
    if (error.code !== 'ENOENT') say(`tlruby: could not remove ${folder}: ${error.message}`);
  }
}

// Removes what a removal that did not end left: only a folder of the launcher's.
function discardRetired(folder) {
  const name = path.basename(folder).match(REMOVING)[2];
  const checked = INSTALLATION.test(name) ? identify(folder) : null;
  if (checked) discard(folder, checked);
}

// Where a path leads: null when nothing is there, undefined when that cannot be
// told.
function leadsTo(file) {
  try {
    return fs.realpathSync(file);
  } catch (error) {
    return ['ENOENT', 'ENOTDIR', 'ENAMETOOLONG', 'ELOOP'].includes(error.code) ? null : undefined;
  }
}

// The arguments a running program was given, or null where they cannot be had
// or are not those that were listed: the caller then goes by the list.
function givenArguments(pid, listed) {
  if (process.platform !== 'linux' || !pid) return null;

  const solid = (text) => text.replace(/[\s\x00-\x1f\x7f?]/g, '');
  const bytes = Buffer.alloc(ARGUMENTS_LIMIT);
  let length = 0;
  let descriptor;
  try {
    descriptor = fs.openSync(`/proc/${pid}/cmdline`, 'r');
    let read;
    do {
      read = fs.readSync(descriptor, bytes, length, bytes.length - length, null);
      length += read;
    } while (read > 0 && length < bytes.length);
  } catch {
    // The program has ended, or is another user's.
    return null;
  } finally {
    if (descriptor !== undefined) fs.closeSync(descriptor);
  }
  if (length === 0 || length === bytes.length) return null;

  const given = bytes.toString('utf8', 0, length).replace(/\0$/, '').split('\0');
  return solid(given.join(' ')) === solid(listed) ? given : null;
}

// The names in a folder: none when it is not there, undefined when they cannot
// be read.
function entriesOf(folder) {
  try {
    return fs.readdirSync(folder);
  } catch (error) {
    return ['ENOENT', 'ENOTDIR', 'ENAMETOOLONG', 'ELOOP'].includes(error.code) ? [] : undefined;
  }
}

// Where the paths lead that `shown` may stand for: what `stood` matches in it
// may be how another character was written, so the folder is searched for names
// that fit. An undefined among them says that it cannot be told.
function readings(shown, stood, listings) {
  const literal = (text) => text.replace(/[\\^$.*+?()[\]{}|]/g, '\\$&');
  let reached = [''];
  for (const part of shown.split('/').slice(1)) {
    const pieces = part.split(stood);
    if (pieces.length === 1) {
      reached = reached.map((folder) => `${folder}/${part}`);
      continue;
    }

    // The odd pieces are those `stood` matched.
    const fits = new RegExp(`^${pieces.map((piece, index) => {
      if (index % 2 === 0) return literal(piece);
      return piece === '\uFFFD' ? '.+?' : `(?:${literal(piece)}|[\\x00-\\x20\\x7f?])`;
    }).join('')}$`, 'su');
    const next = [];
    for (const folder of reached) {
      if (!listings.has(folder)) listings.set(folder, entriesOf(folder || '/'));
      const entries = listings.get(folder);
      if (entries === undefined) return [undefined];
      for (const entry of entries) if (fits.test(entry)) next.push(`${folder}/${entry}`);
    }
    if (next.length > READINGS_LIMIT) return [undefined];
    reached = next;
  }
  return reached.map(leadsTo);
}

// Whether the line stops before or inside the name of one of `names`, which lie
// in the folder `within`: the list was clipped there.
function clipped(line, within, names) {
  const at = line.lastIndexOf(within);
  if (at < 0) return false;

  const rest = line.slice(at + within.length);
  return names.some((name) => name !== rest && name.startsWith(rest));
}

// Which of the installations `folders` the running programs may name, by their
// path or by another that leads there. A path may hold spaces and folders named
// as an installation, so each place where one could begin is tried, and one that
// leads to the installation names it. Where ps may have written the path as
// something else and nothing it may stand for is there, an installation shown
// with its whole path inside the data folder counts as named. All of them do
// when the list is clipped or there is too much to look up.
function namedAmong(commands, folders) {
  const wanted = new Map(folders.map((folder) => [path.basename(folder), {
    folder, real: fs.realpathSync(folder), suffix: `/${folder.split(path.sep).slice(-3).join('/')}`,
  }]));
  const within = `/${folders[0].split(path.sep).slice(-3, -1).join('/')}/`;
  const names = [...wanted.keys()].map((name) => name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|');
  const mention = new RegExp(`/(${names})(?=$|[\\s/:'"])`, 'g');
  const found = new Map();
  const listings = new Map();
  const named = new Set();
  // What was looked into: the same text before a name reads the same.
  const seen = new Set();
  let lookups = 0;

  // False when the text takes more looking up than a start may spend.
  const look = (text, { unclear, stood }) => {
    for (const match of text.matchAll(mention)) {
      const { folder, real, suffix } = wanted.get(match[1]);
      const end = match.index + match[0].length;
      if (named.has(folder)) continue;

      // With the two characters that tell whether a path can begin at its start.
      const before = `${stood.source}\0${text.slice(Math.max(0, end - PATH_LIMIT - 2), end)}`;
      if (seen.has(before)) continue;
      if (seen.size === LOOKUP_LIMIT) return false;
      seen.add(before);

      let lossy = false;
      let elsewhere = false;
      for (let from = match.index; from >= 0 && end - from <= PATH_LIMIT;
        from = from > 0 ? text.lastIndexOf('/', from - 1) : -1) {
        if (!BOUNDARY.test(text.slice(Math.max(0, from - 2), from))) continue;

        const shown = text.slice(from, end);
        const key = `${stood.source}\0${shown}`;
        if (!found.has(key)) {
          if (++lookups > LOOKUP_LIMIT) return false;
          found.set(key, readings(shown, stood, listings));
        }
        const targets = found.get(key);
        if (targets.includes(real) || targets.includes(undefined)) {
          named.add(folder);
          break;
        }
        elsewhere = elsewhere || targets.some((target) => target !== null);
        lossy = lossy || unclear.test(shown);
      }
      if (lossy && !elsewhere && text.slice(0, end).endsWith(suffix)) named.add(folder);
    }
    return true;
  };

  for (const line of commands.split('\n')) {
    const [, pid, listed] = line.match(/^ *(?:(\d+) )?(.*)$/s);
    if (clipped(listed, within, [...wanted.keys()])) return new Set(folders);
    if (listed.search(mention) < 0) continue;

    const given = givenArguments(pid, listed);
    const read = given ? given.every((argument) => look(argument, AS_GIVEN)) : look(listed, AS_LISTED);
    if (!read) return new Set(folders);
  }
  return named;
}

// Takes away those of `folders` that no launcher holds and no running program
// names. The programs are listed once the locks are held: a tlruby whose
// launcher has ended is then in the list.
function retire(ruby, root, folders) {
  const locks = new Map();
  const retired = [];
  try {
    for (const folder of folders) {
      const descriptor = lock(ruby, folder, 'LOCK_EX');
      if (descriptor !== null) locks.set(folder, descriptor);
    }
    const running = locks.size > 0 ? commandLines() : null;
    if (running === null) return retired;

    const used = namedAmong(running, [...locks.keys()]);
    if (!PROCESS.test(running) && used.size === 0) return retired;

    for (const folder of locks.keys()) {
      if (used.has(folder)) continue;

      const checked = identify(folder);
      if (!checked || !sameFile(checked.mark, fs.fstatSync(locks.get(folder)))) continue;

      // Renamed first, so that no launcher takes a half removed one for whole.
      const going = path.join(root, `.removing-${process.pid}-${path.basename(folder)}`);
      fs.renameSync(folder, going);
      retired.push({ going, checked });
    }
    return retired;
  } finally {
    for (const descriptor of locks.values()) fs.closeSync(descriptor);
  }
}

// Removes the installations of versions before this one that the launcher
// made, except the newest of those versions, to go back to, those a launcher
// holds, and those a running program names: tlruby runs with its installation
// among its arguments.
function removeOld(ruby, root) {
  try {
    removeLeftovers(root, REMOVING, discardRetired);
    const earlier = installations(root).filter(({ version }) => compareVersions(version, VERSION) < 0);
    const back = earlier.map(({ version }) => version).sort(compareVersions).pop();
    const old = earlier.filter(({ version }) => version !== back)
      .map(({ name }) => path.join(root, name))
      .filter(isMarked);
    retire(ruby, root, old).forEach(({ going, checked }) => discard(going, checked));
  } catch (error) {
    say(`tlruby: could not remove old installations in ${root}: ${error.message}`);
  }
}

// Installs into a folder of its own and renames that to `target` when all is
// there, so that `target` is never half done. Returns the descriptor of its
// shared lock, taken before it gets that name; null when another first run was
// quicker; false when a signal stopped it.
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
  const descriptor = lock(ruby, staging, 'LOCK_SH');
  try {
    fs.renameSync(staging, target);
  } catch (error) {
    fs.closeSync(descriptor);
    remove(staging);
    // Another first run was quicker.
    if (!fs.existsSync(target)) throw error;
    return null;
  }
  return descriptor;
}

// Makes `folder` safe to start from until this process ends, installing it when
// it is not there. A folder without a mark is never removed and needs no lock.
// False when a signal stopped the installation.
async function claim(ruby, root, folder) {
  const until = Date.now() + SETTLE_MS;
  for (;;) {
    if (!fs.existsSync(folder)) {
      const installed = await install(ruby, root, folder);
      if (installed !== null) return installed !== false;
    }
    if (lock(ruby, folder, 'LOCK_SH') !== null) return true;
    if (isUnmarked(folder)) return true;
    if (Date.now() >= until) {
      return fail(`tlruby: ${folder} is being removed or replaced by another tlruby; run tlruby again.`);
    }
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
}

async function main() {
  const ruby = findRuby();
  const root = dataFolder();
  const name = `${VERSION}-ruby${ruby.version}-${ruby.arch}`;
  const folder = path.join(root, name);
  listen();
  if (!(await claim(ruby, root, folder))) return;

  const args = process.argv.slice(2);
  if (!args.includes('--version') && !args.includes('-v')) removeOld(ruby, root);
  const { RUBYLIB: lib, ...env } = process.env;
  const own = lib === undefined ? '' : `=${lib}`;
  const { code, signal } = await run(ruby.executable, [
    '--disable=rubyopt', '-e', START, '--', own, folder, VERSION, ...args,
  ], { env, stdio: 'inherit' });
  if (signal) die(signal);
  else process.exitCode = code;
}

main().catch((error) => fail(`tlruby: ${error.message}`));
