#!/bin/bash
# What a save in a linked worktree costs: the data the daemon writes and its processor time. And how soon the saved text
# is confirmed, the new name is found and its call is listed.
# Three linked worktrees with one agent each and 5 modified files each, picked as often as they were really edited since
# v0.64.14. An agent saves three of its files in turn, 40 times in all, with pauses of 1.5 to 50 seconds, spread as in
# real sessions. Every save adds a function that calls the one before it. Then nothing is saved until the daemon has no
# build and no clean-up left, for at most 10 minutes: work it has put off counts as well.
# Tested one after the other on the same machine, with default settings: v0.64.14, the first parent of the commit below
# this branch's own one, and that commit. Part 2 takes them in the opposite order. All index the same commit.
set -uo pipefail
space() { df -k --output=avail "$1" 2> /dev/null | tail -1 | tr -d ' ' | grep . || echo 0; }
work=/mnt/written
[ "$(space /)" -gt "$(space /mnt)" ] && work=/written
sudo mkdir -p "$work" && sudo chown "$(id -u)" "$work" || exit 1
py=python3
go mod download
git fetch -q --no-tags origin "refs/tags/v0.64.14:refs/tags/v0.64.14" 2> /dev/null
declare -A commit=([old]=v0.64.14 [without]=$(git rev-parse HEAD^^1) [with]=$(git rev-parse HEAD^))
declare -A label=([old]=v0.64.14 [without]='without the change' [with]='with the change')
order=(old without with); [ $((PART % 2)) = 0 ] && order=(with without old)
git log -1 --format='without the change: %H %s' "${commit[without]}"
git log -1 --format='with the change:    %H %s' "${commit[with]}"
git diff --stat "${commit[without]}" "${commit[with]}"
cat > "$work/load.py" <<'PY'
import atexit, collections, json, os, pathlib, queue, random, re, socket, subprocess, sys, threading, time

P, WINDOWS = pathlib.Path, os.name == 'nt'
QUIET = 6 if os.environ.get('MINI') else 45


def say(*a, **kw):
    print(*a, flush=True, **kw)


def percentile(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, len(xs) * p // 100)] if xs else float('nan')


class Session:
    """One agent: its own `gortex mcp` process, started in its worktree."""

    def __init__(self, daemon, cwd, name):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.errors = open(daemon.root / f'{name}.err', 'a')
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=self.errors, text=True, encoding='utf-8', bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        _, m = self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'load-check', 'version': '1'}}, 180)
        if 'result' not in m:
            sys.exit(f'{name}: no session: {m}')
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
        start = time.perf_counter()
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, limit - (time.perf_counter() - start)))
            except queue.Empty:
                return time.perf_counter() - start, {'error': {'code': 0, 'message': f'no answer in {limit} s'}}
            if m['id'] == self.n:
                return time.perf_counter() - start, m

    def tool(self, name, **arguments):
        """(seconds, outcome, body): outcome is ok, given up, busy or error."""
        # The folder is named in every call: this program is the parent of all sessions and sits in none of the worktrees.
        seconds, m = self.rpc('tools/call', {'name': name, 'arguments': arguments, '_meta': {'cwd': self.cwd}}, 90)
        if 'error' in m:
            e = m['error']
            return seconds, 'busy' if e.get('code') == -32002 else 'given up' if e.get('code') in (0, -32001) or 'abandoned' in str(e) else 'error', e
        r = m['result']
        text = '\n'.join(c.get('text', '') for c in r.get('content', []))
        if r.get('isError'):
            return seconds, 'given up' if 'was abandoned' in text else 'error', text[:600]
        try:
            return seconds, 'ok', json.loads(text)
        except ValueError:
            return seconds, 'ok', text

    def changes(self):
        return self.tool('change', operation='detect', source={'scope': 'all'}, output={'format': 'json', 'max_bytes': 0})

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary, **extra):
        self.root, self.binary = root, binary
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for name in ('GOCACHE', 'GOMODCACHE', 'GOPATH'):
            self.env[name] = subprocess.run(['go', 'env', name], capture_output=True, text=True, check=True).stdout.strip()
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        home, tmp = str(root / 'home'), str(root / 'tmp')
        self.env.update({k: home for k in ('HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update({k: tmp for k in ('TMPDIR', 'TMP', 'TEMP')})
        self.env.update(GORTEX_DAEMON_SOCKET=str(root / 'd.sock'), GORTEX_DAEMON_PIDFILE=str(root / 'd.pid'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'), **extra)
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[core]\n\tautocrlf = false\n\tlongpaths = true\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n')
        self.log = root / 'stdout.txt'
        self.out = open(self.log, 'a')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(root / 'store.sqlite')], cwd=root, env=self.env,
                                  stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        start = time.time()
        while self.status() is None:
            if time.time() - start > 600 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(1)

    def fail(self, why):
        say(why, '\n'.join(self.log.read_text(errors='replace').split('\n')[-25:]))
        sys.exit(1)

    def control(self, kind):
        if WINDOWS:
            return None
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(60)
        try:
            s.connect(str(self.root / 'd.sock'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'load-check'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def status(self):
        if not WINDOWS:
            return self.control('status')
        r = subprocess.run([self.binary, 'daemon', 'status', '--format', 'json'], cwd=self.root, env=self.env, capture_output=True, text=True, encoding='utf-8')
        try:
            return json.loads(r.stdout)
        except ValueError:
            return None

    def busy(self):
        """(processor seconds used so far, whether a child process runs)"""
        pid = self.p.pid
        if WINDOWS:
            ask = f"(Get-Process -Id {pid}).CPU; @(Get-CimInstance Win32_Process -Filter 'ParentProcessId={pid}').Count"
            r = subprocess.run(['powershell', '-NoProfile', '-Command', ask], capture_output=True, text=True).stdout.split()
            return (float(r[0].replace(',', '.')), int(r[1]) > 0) if len(r) == 2 else (0, True)
        ticks, children = 0, False
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = open(f'/proc/{x}/stat').read().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(x) == pid:
                ticks = int(f[11]) + int(f[12])
            children = children or (int(f[1]) == pid and f[0] != 'Z')
        return ticks / os.sysconf('SC_CLK_TCK'), children

    def ready(self, limit=5400, quiet=QUIET):
        """Waits until everything is indexed and the daemon has rested for a while."""
        start = rested = time.time()
        used, _ = self.busy()
        while time.time() - start < limit and self.p.poll() is None:
            time.sleep(3)
            before, (used, children) = used, self.busy()
            probe = {'ready': True, 'enriched': True} if WINDOWS else self.control('probe') or {}
            if used - before > .6 or children or not (probe.get('ready') and probe.get('enriched')):
                rested = time.time()
            if time.time() - rested > quiet:
                return
        self.fail('not ready in time')

    def used(self):
        """What the daemon has used so far, as Linux counts it: processor seconds, its own and those of the programs it started, and written bytes, handed to the disk and by all write calls."""
        io = dict(x.split(': ') for x in P(f'/proc/{self.p.pid}/io').read_text().splitlines())
        f = [int(x) / os.sysconf('SC_CLK_TCK') for x in P(f'/proc/{self.p.pid}/stat').read_text().rsplit(')', 1)[1].split()[11:15]]
        return {'cpu': f[0] + f[1], 'others': f[2] + f[3], 'written': int(io['write_bytes']), 'calls': int(io['wchar'])}

    def children(self):
        """The programs that the daemon has started and that still run."""
        found = set()
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = P(f'/proc/{x}/stat').read_text().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(f[1]) == self.p.pid and f[0] != 'Z':
                found.add(x)
        return found

    def backlog(self):
        """The replaced layers that are still to be removed, as the status tells it; None when it says nothing about them."""
        views = (self.status() or {}).get('views')
        return None if views is None else views.get('retirement_backlog') or {}

    def left(self):
        b = self.backlog()
        return -1 if b is None else b.get('eligible', b.get('generations', 0) - b.get('parked', 0))

    def rest(self, limit):
        """Waits until there was no build, no clean-up and nothing to write for a while: (seconds until then or None, layers left)."""
        start = busy = time.time()
        last, kids = self.used(), set()
        while time.time() - start < limit:
            time.sleep(3)
            now, running, left, probe = self.used(), self.children(), self.left(), self.control('probe') or {}
            if (now['cpu'] - last['cpu'] > .6 or now['written'] - last['written'] > 1 << 20 or left or kids & running
                    or not (probe.get('ready') and probe.get('enriched'))):
                busy = time.time()
            last, kids = now, running
            if time.time() - busy > CALM:
                return busy - start, left
        return None, self.left()

    def peak(self, reset=False):
        """The most memory in MiB that the daemon has used since the last reset."""
        if reset:
            P(f'/proc/{self.p.pid}/clear_refs').write_text('5')
        return int(re.search(r'VmHWM:\s+(\d+)', P(f'/proc/{self.p.pid}/status').read_text())[1]) >> 10

    def watch(self, stop, memory, log):
        """Every second: the memory of the daemon and the size of the store's log, in MiB."""
        while not stop.wait(1):
            memory.append(int(P(f'/proc/{self.p.pid}/statm').read_text().split()[1]) * os.sysconf('SC_PAGE_SIZE') >> 20)
            log.append(self.size()[1] >> 20)

    def size(self):
        """Bytes of the store and of its log."""
        return [(self.root / name).stat().st_size if (self.root / name).exists() else 0 for name in ('store.sqlite', 'store.sqlite-wal')]

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(300)
        except subprocess.TimeoutExpired:
            self.p.kill()
        self.out.close()


def git(daemon, cwd, *a):
    return subprocess.run(['git', *a], cwd=cwd, env=daemon.env, check=True, capture_output=True, text=True, encoding='utf-8').stdout


MINI = bool(os.environ.get('MINI'))
TREES, FILES, SAVES, CALM, PAUSES = (2, 3, 4, 20, (1, 3)) if MINI else (3, 5, 40, 75, (1.5, 3, 5, 7, 9, 12, 18, 25, 36, 50))
LATE = float('inf')


def prepare(daemon, primary, trees):
    """What the agents have done so far: some modified files in every worktree. They go on in the first three. No file is used twice."""
    def usable(name):
        if not name.endswith('.go') or name.endswith('_test.go') or 'testdata/' in name or not (primary / name).is_file():
            return False
        t = (primary / name).read_bytes()
        return t.count(b'\n') >= 80 and t.endswith(b'\n') and b'Code generated' not in t and b'//go:build' not in t

    # A file that was edited ten times is in this list ten times.
    edits = git(daemon, primary, 'log', '--no-merges', '--format=', '--name-only', 'v0.64.14..HEAD', '--', 'internal').split('\n')
    good = {n for n in set(edits) if usable(n)}
    edits, chosen, count = sorted(n for n in edits if n in good), [], len(trees) * FILES
    if len(good) < count:
        sys.exit(f'RESULT not valid: only {len(good)} files')
    for i in range(count):
        k = i * len(edits) // count
        while edits[k] in chosen:
            k = (k + 1) % len(edits)
        chosen.append(edits[k])
    for t, tree in enumerate(trees):
        mine = chosen[t::len(trees)]
        for n in mine[3:]:
            rows = (tree / n).read_text(encoding='utf-8').split('\n')
            for k in (4, 3, 2, 1):
                rows.insert(k * len(rows) // 5, f'// load check {k}')
            (tree / n).write_text('\n'.join(rows), encoding='utf-8', newline='\n')
        for f, n in enumerate(mine[:3]):
            with open(tree / n, 'a', encoding='utf-8', newline='\n') as out:
                out.write(f'\nfunc ProbeT{t}F{f}N0() int {{\n\treturn 0\n}}\n\n// agent {t} file {f} state 1\n')
    return [chosen[t::len(trees)][:3] for t in range(len(trees))]


def has(body, name):
    return re.search(rf'::{name}\b', json.dumps(body)) is not None


class Agent:
    """An agent in its own worktree: it saves its three files in turn. A second session asks for every new function and for its call."""

    def __init__(self, daemon, t, tree, files):
        self.t, self.tree, self.files, self.ids = t, tree, files, {}
        self.saves, self.asked, self.over, self.failed, self.bad, self.example = [], 0, None, [], collections.Counter(), {}
        self.editor, self.reader = (Session(daemon, tree, f'{what}{t}') for what in ('editor', 'reader'))

    def note(self, what, body):
        self.bad[what] += 1
        self.example.setdefault(what, str(body)[:300])

    def find(self, name):
        _, outcome, body = self.reader.tool('search', operation='symbols', query=name, output={'format': 'json'})
        return outcome, body.get('results', body) if isinstance(body, dict) else body

    def warm(self):
        """Waits until this worktree is answered and knows the first function of every file."""
        for f in range(len(self.files)):
            name, start = f'ProbeT{self.t}F{f}N0', time.time()
            while f not in self.ids and time.time() - start < 900:
                outcome, body = self.find(name)
                m = re.search(rf'"([^"]*)::{name}"', json.dumps(body))
                if outcome == 'ok' and m:
                    self.ids[f] = m[1]
                else:
                    time.sleep(3)
            if f not in self.ids:
                sys.exit(f'RESULT not valid: {name} is not found: {outcome} {str(body)[:600]}')

    def right(self, what, f, n):
        self.asked += 1
        probe = f'ProbeT{self.t}F{f}N'
        if what == 'found':
            outcome, body = self.find(f'{probe}{n}')
        else:
            _, outcome, body = self.reader.tool('relations', operation='callers', target={'symbol': f'{self.ids[f]}::{probe}{n - 1}'},
                                           options={'depth': 1, 'limit': 20}, output={'format': 'json'})
        if outcome != 'ok':
            self.note(f'{what} {outcome}', body)
        return outcome == 'ok' and has(body, f'{probe}{n}')

    def save(self, f):
        """One save, tried again every half second while it is refused: the time until the text is in the file and confirmed."""
        t, path, n = self.t, self.tree / self.files[f], 1 + sum(s['file'] == f for s in self.saves)
        new = f'func ProbeT{t}F{f}N{n}() int {{\n\treturn ProbeT{t}F{f}N{n - 1}() + 1\n}}\n\n// agent {t} file {f} state {n + 1}'
        start, refused = time.time(), 0
        while True:
            _, outcome, body = self.editor.tool('edit', operation='file', target={'file': str(path)}, match=f'// agent {t} file {f} state {n}', replacement=new)
            if f'// agent {t} file {f} state {n + 1}\n' in path.read_text(encoding='utf-8') + '\n':
                break
            self.note('save ' + outcome, body)
            refused += 1
            if time.time() - start > 120:
                raise RuntimeError(f'a save was refused for two minutes: {str(body)[:600]}')
            time.sleep(.5)
        self.saves.append({'agent': t, 'file': f, 'n': n, 'at': start, 'confirmed': time.time() - start, 'refused': refused})

    def write(self):
        rng = random.Random(self.t)
        try:
            for k, pause in enumerate(p for _ in range(SAVES // len(PAUSES)) for p in rng.sample(PAUSES, len(PAUSES))):
                time.sleep(pause)
                self.save(k % len(self.files))
        finally:
            self.over = time.time()

    def look(self):
        """Asks for what is not right yet. The newest save of a file first: when it is right, the ones before it are right as well."""
        while True:
            over = self.over
            waiting = [s for s in self.saves if 'linked' not in s]
            if over and (not waiting or time.time() - over > 180):
                return
            for f in sorted({s['file'] for s in waiting}):
                for what in ('found', 'linked'):
                    mine = [s for s in waiting if s['file'] == f and what not in s and (what == 'found' or 'found' in s)]
                    for i in dict.fromkeys((len(mine) - 1, 0)) if mine else ():
                        if self.right(what, f, mine[i]['n']):
                            now = time.time()
                            for s in mine[:i + 1]:
                                s[what] = now - s['at']
                            break
            time.sleep(.2 if waiting and time.time() - waiting[-1]['at'] < 3 else .5)

    def guard(self, work):
        try:
            work()
        except Exception as e:
            self.failed.append(f'{work.__name__}: {e!r}')


def numbers(saves, what):
    xs = [s.get(what, LATE) for s in saves]
    show = lambda x: f'{x:.2f}' if x < LATE else 'never'
    return f'{what} p50 {show(percentile(xs, 50))} p95 {show(percentile(xs, 95))} longest {show(max(xs))} s, over 2 s {sum(x > 2 for x in xs)}'


def report(r):
    n, gib, rest = len(r['saves']), 2**30, r['rest']
    say(f"RESULT {r['version']} | written {r['written'] / n / 2**20:.1f} MiB per save, {r['written'] / gib:.2f} GiB in all ({r['written_load'] / gib:.2f} during the saves, {(r['written'] - r['written_load']) / gib:.2f} after them; {r['calls'] / gib:.2f} by all write calls)"
        f" | processor {r['cpu'] / n:.1f} s per save ({r['cpu_load'] / n:.1f} during the saves, {(r['cpu'] - r['cpu_load']) / n:.1f} after them) and {r['others'] / n:.1f} s in programs it started | memory p95 {r['memory_p95']} MiB, up to {r['peak']}"
        f" | store {r['size'][0] / gib:.2f} GiB (before {r['size_before'][0] / gib:.2f}), its log {r['size'][1] / 2**20:.0f} MiB, up to {r['log_max']}"
        f" | at rest {f'{rest:.0f} s after the last answer' if rest is not None else 'NOT within 10 minutes'}, layers left to remove {r['left']}")
    say(f"RESULT {r['version']} | {n} saves in {r['seconds']:.0f} s, {sum(s['refused'] for s in r['saves'])} refusals, {r['asked']} questions | " + ' | '.join(numbers(r['saves'], k) for k in ('confirmed', 'found', 'linked')))


if sys.argv[1] == 'sum':
    runs = [json.loads(t) for t in open(sys.argv[2]) if t.strip()]
    say('\n######## together')
    for r in runs:
        report(r)
    old = next((r for r in runs if r['version'] == 'v0.64.14'), None)
    for r in runs:
        if old and r is not old:
            ratio = lambda k: r[k] / len(r['saves']) / (old[k] / len(old['saves']))
            say(f"RESULT {r['version']} against v0.64.14, per save: written x{ratio('written'):.2f}, processor x{ratio('cpu'):.2f} (limit 1.10)" + ('' if r['rest'] is not None and old['rest'] is not None else ' | not both were at rest in time'))
    sys.exit()

root, binary, label = P(sys.argv[1]).resolve() / 'run', sys.argv[2], sys.argv[3]
root.mkdir()
primary, trees = root / 'repo', [root / f'tree{i}' for i in range(TREES)]
d = Daemon(root, binary)
atexit.register(lambda: d.p.poll() is None and d.p.kill())
git(d, root, 'clone', '-q', '--no-hardlinks', os.getcwd(), str(primary))
if MINI:
    git(d, primary, 'rm', '-q', '-r', '--', '.', ':!go.mod', ':!internal/daemon', ':!internal/config')
    git(d, primary, 'commit', '-q', '-m', 'small')
for t in trees:
    git(d, primary, 'worktree', 'add', '-q', '--detach', str(t), 'HEAD')
start = time.time()
if subprocess.run([d.binary, 'track', '--loading-wait', '90m', str(primary)], cwd=primary, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out).returncode:
    d.fail('RESULT not valid: the repository could not be tracked')
d.ready()
say(f'{label}: indexed after {time.time() - start:.0f} s (the last {QUIET} s of it at rest)')
files = prepare(d, primary, trees)
agents = [Agent(d, t, tree, files[t]) for t, tree in enumerate(trees)]
for a in agents:
    a.warm()
rest, left = d.rest(90 if MINI else 1200)
say(f"  worktrees ready, {f'at rest after {rest:.0f} s' if rest is not None else 'NOT at rest in time'}, layers left to remove {left}; saved files:", *(n for fs in files for n in fs))
d.peak(reset=True)
before, size_before, began = d.used(), d.size(), time.time()
stop, memory, log = threading.Event(), [], []
threading.Thread(target=d.watch, args=(stop, memory, log), daemon=True).start()
threads = [threading.Thread(target=a.guard, args=(work,), daemon=True) for a in agents for work in (a.write, a.look)]
for t in threads:
    t.start()
for t in threads:
    t.join()
loaded, seconds = d.used(), time.time() - began
rest, left = d.rest(180 if MINI else 600)
after = d.used()
stop.set()
saves = sorted((s for a in agents for s in a.saves), key=lambda s: s['at'])
wrong = [f'agent {a.t}: {a.failed}' for a in agents if a.failed]
if wrong or len(saves) != TREES * SAVES:
    d.fail(f'RESULT not valid: {len(saves)} saves, {wrong}')
r = {'version': label, 'saves': saves, 'asked': sum(a.asked for a in agents), 'seconds': seconds, 'rest': rest, 'left': left, 'backlog': d.backlog(), 'began': began, 'ended': time.time(),
     'written': after['written'] - before['written'], 'written_load': loaded['written'] - before['written'], 'calls': after['calls'] - before['calls'],
     'cpu': after['cpu'] - before['cpu'], 'cpu_load': loaded['cpu'] - before['cpu'], 'others': after['others'] - before['others'],
     'peak': d.peak(), 'memory_p95': percentile(memory, 95), 'log_max': max(log), 'size': d.size(), 'size_before': size_before}
report(r)
for a in agents:
    for what, body in a.example.items():
        say(f'   agent {a.t}: {a.bad[what]} times {what}, for example {body}')
say('   ', ' '.join(f"{s['agent']}@{s['at'] - began:.0f}:{s['confirmed']:.2f}/{s.get('found', -1):.1f}/{s.get('linked', -1):.1f}" for s in saves))
if MINI and (any('linked' not in s for s in saves) or r['written'] <= 0 or left < 0):
    d.fail(f'RESULT not valid: a new function or its call was not found, or no numbers: written {r["written"]}, layers left {left}')
with open(sys.argv[4], 'a') as f:
    f.write(json.dumps(r) + '\n')
for a in agents:
    a.editor.close()
    a.reader.close()
d.stop()
PY
cat > "$work/pack.py" <<'PY'
import base64, gzip, sys
words = ('checkout coordinator', 'working-tree build', 'working-tree edit delta', 'pass stopped', 'slow build', 'publication', 'deferred retirement', 'retirement parked',
         'reclaim', 'package load', 'semantic enrichment', 'racily clean index', 'chain')
rows = [t for t in open(sys.argv[1], errors='replace') if len(sys.argv) > 2 or any(w in t for w in words) and 'chain fold step' not in t]
data = ''.join(rows).encode()
packed = base64.b64encode(gzip.compress(data)).decode()
print(f'PACKED {len(data)} {len(packed)}')
for k in range(0, len(packed), 8000):
    print('GZ ' + packed[k:k + 8000])
print('PACKED end')
PY
for v in "${order[@]}"; do
  git worktree add -q --detach "$work/src-$v" "${commit[$v]}" && (cd "$work/src-$v" && go mod download && go build -o "$work/gortex-$v" ./cmd/gortex 2> "$work/build.txt") || { tail -20 "$work/build.txt"; echo "RESULT BAD build of ${label[$v]}"; exit 1; }
done
# A small project first, so that a mistake of this script shows after a few minutes.
for v in old with; do
  echo "######## ${label[$v]}: small project ($(date -u +%T))"
  mkdir -p "$work/small-$v"
  MINI=1 "$py" "$work/load.py" "$work/small-$v" "$work/gortex-$v" "${label[$v]}" "$work/small.jsonl" || { echo "RESULT BAD self-test of ${label[$v]}"; exit 1; }
done
"$py" "$work/load.py" sum "$work/small.jsonl"
bad=0
for v in "${order[@]}"; do
  echo "######## ${label[$v]} ($(date -u +%T)), $(($(space "$work") >> 20)) GiB free"
  if [ $SECONDS -gt 7800 ] || [ "$(space "$work")" -lt 8388608 ]; then echo "RESULT ${label[$v]} left out: no time or no space"; bad=1; continue; fi
  mkdir -p "$work/$v"
  "$py" "$work/load.py" "$work/$v" "$work/gortex-$v" "${label[$v]}" "$work/runs.jsonl" || bad=1
  echo "daemon log: ${label[$v]}"
  "$py" "$work/pack.py" "$work/$v/run/stdout.txt"
done
"$py" "$work/load.py" sum "$work/runs.jsonl"
echo "all saves"
"$py" "$work/pack.py" "$work/runs.jsonl" all
exit $bad
