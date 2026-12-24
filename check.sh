#!/bin/bash
# What an ordinary commit costs a linked worktree of a large project: how many files the worktree's layer stores, how long the build
# takes and how much is written. The project is the source of VS Code. The main checkout is at 1.96.0, the worktree at 1.96.2, 18 files
# apart. Each part runs the same steps on its own machine:
# Part 1: the commit below this branch's own one; the base of the worktrees is copied from the main index.
# Part 2: the same version; the base is read again from Git, because the main checkout has an uncommitted change.
# Part 3: v0.64.14; the base is read again from Git.
# Steps: 1. the new worktree. 2. A commit that takes one of the changed files back. 3. A commit that adds a function to five much-used files.
# No limit is set here: the numbers are for a decision, they pass or fail nothing.
set -uo pipefail
PART=${PART:-1}
W=/mnt/one
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/one
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -h $W | tail -1; nproc; free -m | sed -n 2p
version=$(git rev-parse HEAD^); [ "$PART" = 3 ] && version=v0.64.14
git worktree add -q --detach $W/src "$version" && (cd $W/src && git log -1 --format='version: %h %s' && go build -o $W/gortex ./cmd/gortex) || { echo "RESULT BAD build"; exit 1; }
rm -rf $W/src; go clean -cache
cat > $W/one.py <<'PY'
import json, os, pathlib, queue, socket, sqlite3, subprocess, sys, threading, time
P = pathlib.Path
part, W = sys.argv[1], P(sys.argv[2])
QUIET, MIB, OWN = 15, 2**20, 'vscode/'
NEWER, OLDER = '1.96.2', '1.96.0'
KIND = {'1': 'new version, base copied', '2': 'new version, base read again', '3': 'v0.64.14, base read again'}[part]
MUCH_USED = [f'src/vs/base/common/{n}.ts' for n in ('lifecycle', 'event', 'uri', 'strings', 'cancellation')]


def say(*a):
    print(*a, flush=True)


class Session:
    """One agent: its own `gortex mcp` process, started in the worktree."""

    def __init__(self, daemon, cwd):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(daemon.root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'check', 'version': '1'}}, 300)
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        for text in self.p.stdout:
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                self.replies.put(m)

    def send(self, m):
        self.p.stdin.write(json.dumps(m) + '\n')
        self.p.stdin.flush()

    def rpc(self, method, params, limit):
        self.n += 1
        end = time.time() + limit
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, end - time.time()))
            except queue.Empty:
                return {'error': {'message': f'no answer in {limit} s'}}
            if m['id'] == self.n:
                return m

    def search(self, name):
        return self.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': name, 'output': {'format': 'json'}}, '_meta': {'cwd': self.cwd}}, 90)


class Daemon:
    def __init__(self, root, binary):
        self.root, self.binary = root, binary
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        self.env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n[advice]\n\tdetachedHead = false\n')
        self.store, self.out = root / 'store.sqlite', open(root / 'daemon.txt', 'a')
        self.rows = {}
        start = time.time()
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store)], cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        while self.control('status') is None:
            if time.time() - start > 300 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.2)
        threading.Thread(target=self.watch, daemon=True).start()

    def fail(self, why):
        say(f'RESULT BAD {KIND}: {why}', '\n'.join((self.root / 'daemon.txt').read_text(errors='replace').split('\n')[-40:]))
        os._exit(1)

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(120)
        try:
            s.connect(str(self.root / 's'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'check'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def written(self):
        try:
            x = dict(line.split(': ') for line in open(f'/proc/{self.p.pid}/io').read().split('\n') if line)
            return int(x['write_bytes'])
        except (OSError, KeyError):
            return 0

    def processor(self):
        try:
            f = open(f'/proc/{self.p.pid}/stat').read().rsplit(')', 1)[1].split()
            return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')
        except OSError:
            return 0

    def watch(self):
        """Four times a second: which layers and bases the store lists, when each state began, and what was written by then."""
        db = None
        while True:
            time.sleep(.25)
            try:
                db = db or sqlite3.connect(f'file:{self.store}?mode=ro', uri=True, timeout=1, check_same_thread=False)
                for i, kind, base, state in db.execute('SELECT generation_id, generation_kind, base_generation_id, state FROM view_generations').fetchall():
                    row = self.rows.setdefault(i, {'kind': kind, 'base': base or 0, 'states': []})
                    if not row['states'] or row['states'][-1][1] != state:
                        row['states'].append((time.time(), state, self.written()))
            except sqlite3.Error:
                pass

    def building(self):
        return any(r['states'][-1][1] == 'building' for r in list(self.rows.values()) if r['kind'] != 'contract_analysis')

    def rest(self, limit):
        """Waits until the daemon is ready and has done almost nothing for a while. Returns when the rest began, or None."""
        start, marks = time.time(), []
        while time.time() - start < limit and self.p.poll() is None:
            probe = self.control('probe') or {}
            calm = probe.get('ready') and probe.get('enriched') and not self.building()
            marks = marks + [(time.time(), self.processor(), self.written())] if calm else []
            while marks and marks[-1][0] - marks[0][0] >= QUIET:
                if marks[-1][1] - marks[0][1] < 2 and marks[-1][2] - marks[0][2] < 4 * MIB:
                    return marks[0][0]
                marks.pop(0)
            time.sleep(1)
        if self.p.poll() is not None:
            self.fail('the daemon ended')
        return None

    def git(self, cwd, *a):
        r = subprocess.run(['git', *a], cwd=cwd, env=self.env, capture_output=True, text=True)
        if r.returncode:
            self.fail('git ' + ' '.join(a)[:80] + ': ' + r.stderr[-300:])
        return r.stdout

    def events(self, start):
        rows, seen = [], set()
        for f in (self.root / 'daemon.txt', self.root / 'daemon.log'):
            for line in open(f, errors='replace') if f.exists() else ():
                if start in line and line not in seen and line.startswith('{'):
                    seen.add(line)
                    rows.append(json.loads(line))
        return rows


def stored(layer):
    db = sqlite3.connect(f'file:{d.store}?mode=ro', uri=True, timeout=120)
    files = {r[0].removeprefix(OWN) for r in db.execute("SELECT DISTINCT file_path FROM nodes WHERE view_gen = ? AND kind = 'file'", (layer,))}
    nodes, edges = (db.execute(f'SELECT count(*) FROM {t} WHERE view_gen = ?', (layer,)).fetchone()[0] for t in ('nodes', 'edges'))
    db.close()
    return files, nodes, edges


def step(name, begun, put, used, last):
    """Waits for the layer over the published base and until everything rests, then says what it cost."""
    end, newest = time.time() + 3600, None
    while newest is None:
        if time.time() > end or d.p.poll() is not None:
            d.fail(f'{name}: no layer over the base; ' + str({i: (r['kind'], r['base'], r['states'][-1][1]) for i, r in d.rows.items()}))
        d.rest(300)
        newest = max((i for i, r in d.rows.items() if i > last and r['kind'] == 'commit' and r['base'] and r['states'][-1][1] == 'ready'), default=None)
    rested = d.rest(1800)
    newest = max(i for i, r in d.rows.items() if i > last and r['kind'] == 'commit' and r['base'] and r['states'][-1][1] == 'ready')
    changed = set(d.git(tree, 'diff', '--name-only', 'main', 'HEAD').split())
    say(f'\n{KIND}, {name}: everything rests {f"{rested - begun:.0f} s" if rested else "NOT"} after the start; {d.processor() - used:.0f} s of processor time; {(d.written() - put) / MIB:.0f} MiB written')
    for i, r in sorted(d.rows.items()):
        if i <= last:
            continue
        start, done = r['states'][0], next((s for s in r['states'] if s[1] != 'building'), None)
        text = f"  {i}: {r['kind']} over {r['base']}, {' '.join(f'{s} at {t - begun:.1f} s' for t, s, _ in r['states'])}"
        if done:
            text += f'; built in {done[0] - start[0]:.1f} s, {(done[2] - start[2]) / MIB:.0f} MiB written meanwhile'
        say(text)
    files, nodes, edges = stored(newest)
    r = d.rows[newest]
    start, done = r['states'][0], next(s for s in r['states'] if s[1] != 'building')
    say(f'RESULT {KIND} | {name} | {len(changed)} files changed | {len(files)} files stored, {len(files - changed)} of them not changed | {nodes} symbols, {edges} links | '
        f'built in {done[0] - start[0]:.1f} s | {(done[2] - start[2]) / MIB:.0f} MiB written while it was built, {(d.written() - put) / MIB:.0f} MiB until everything rests | ready {done[0] - begun:.0f} s after the start')
    say('  stored and not changed:', ' '.join(sorted(files - changed)[:40]))
    return max(d.rows)


root = W / 'run'
root.mkdir()
repo, tree = root / 'vscode', root / 'tree'
d = Daemon(root, str(W / 'gortex'))
repo.mkdir()
d.git(repo, 'init', '-q')
d.git(repo, 'remote', 'add', 'origin', 'https://github.com/microsoft/vscode')
for t in (OLDER, NEWER):
    d.git(repo, 'fetch', '-q', '--depth', '1', 'origin', f'refs/tags/{t}:refs/tags/{t}')
d.git(repo, 'checkout', '-q', '-b', 'main', OLDER)
say(f"{len(d.git(repo, 'ls-files').split())} files, {len(d.git(repo, 'ls-files', '*.ts').split())} of them TypeScript")
for f in MUCH_USED:
    name = f.rsplit('/', 1)[1][:-3]
    say(f'  {f}: about', len(subprocess.run(['git', 'grep', '-lE', f"common/{name}(\\.js)?'", '--', '*.ts'], cwd=repo, env=d.env, capture_output=True, text=True).stdout.split()), 'files import it')
begun, used, put = time.time(), d.processor(), d.written()
if subprocess.run([d.binary, 'track', '--loading-wait', '90m', str(repo)], cwd=repo, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out).returncode:
    d.fail('the repository could not be tracked')
rested = d.rest(3600)
say(f'{KIND}, first index: {rested - begun if rested else -1:.0f} s, {d.processor() - used:.0f} s of processor time, {(d.written() - put) / MIB:.0f} MiB written (the measure for the speed of this machine)')
if part != '1':
    with open(repo / 'README.md', 'a') as f:
        f.write('\nchanged\n')
    time.sleep(3)
    d.rest(600)
last = max(d.rows, default=0)
begun, used, put = time.time(), d.processor(), d.written()
d.git(repo, 'worktree', 'add', '-q', '-b', 'work', str(tree), NEWER)
agent = Session(d, tree)


def ask():
    while True:
        time.sleep(10)
        agent.search('nothingHasThisName')


threading.Thread(target=ask, daemon=True).start()
last = step('1. new worktree', begun, put, used, last)
for j in d.events('claimed dedicated base source plan'):
    say('  base:', j.get('route'), j.get('reason', ''))
back = sorted(f for f in d.git(tree, 'diff', '--name-only', '--diff-filter=M', 'main', 'HEAD', '--', '*.ts').split())[-1]
begun, used, put = time.time(), d.processor(), d.written()
(tree / back).write_text(d.git(tree, 'show', f'main:{back}'))
d.git(tree, 'commit', '-q', '-a', '-m', f'take {back} back')
last = step('2. a commit that takes one file back', begun, put, used, last)
begun, used, put = time.time(), d.processor(), d.written()
for k, f in enumerate(MUCH_USED):
    with open(tree / f, 'a') as out:
        out.write(f'\nexport function addedForThisCheck{k}(value: number): number {{\n\treturn value + {k};\n}}\n')
d.git(tree, 'commit', '-q', '-a', '-m', 'add a function to five files')
step('3. a commit that adds a function to five much-used files', begun, put, used, last)
d.p.terminate()
d.p.wait(300)
os._exit(0)
PY
python3 $W/one.py "$PART" "$W"
