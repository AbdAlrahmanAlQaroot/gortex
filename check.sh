#!/bin/bash
# What an upgrade does to the links of two repositories: v0.64.13 and this commit (v0.64.14), each after an add at rest and after a whole re-read,
# and a store of v0.64.13 that this commit opens. The Go type checker judges which links are right.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/upgrade
here=$PWD
mkdir -p "$work/run"
go mod download
first=$(go list -m -f '{{.Dir}}' golang.org/x/tools) || exit 1
second=$(go list -m -f '{{.Dir}}' golang.org/x/text) || exit 1
go build -trimpath -o "$work/new" ./cmd/gortex || exit 1
git worktree add -q --detach "$work/released-tree" v0.64.13 || exit 1
cd "$work/released-tree" || exit 1
go build -trimpath -o "$work/released" ./cmd/gortex || exit 1
echo "built $(git rev-parse --short=9 HEAD) and $(git -C "$here" rev-parse --short=9 HEAD)"
for d in "$first" "$second"; do (cd "$d" && go mod download) || echo "the modules that $(basename "$d") needs could not be loaded"; done
cd "$here" || exit 1
cat > "$work/load.py" <<'PY'
import collections, hashlib, json, os, pathlib, queue, shutil, socket, sqlite3, subprocess, sys, threading, time

P = pathlib.Path
clock = time.perf_counter
TRIAL = bool(os.environ.get('TRIAL'))  # a short run with a small repository that only shows that the script works
REST = 10 if TRIAL else 45


def say(*a, sep=' '):
    print(*a, sep=sep, flush=True)


def percentile(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, len(xs) * p // 100)] if xs else float('nan')


def line(name, xs):
    return f'{name}: {len(xs)} calls, p50 {percentile(xs, 50):.3f} s, p95 {percentile(xs, 95):.3f} s, p99 {percentile(xs, 99):.3f} s, longest {max(xs, default=float("nan")):.3f} s'


class Session:
    """One agent: its own `gortex mcp` process. Several calls may be under way at once."""

    def __init__(self, daemon, cwd, name):
        self.n, self.answers, self.new = 0, {}, threading.Condition()
        self.errors = open(daemon.root / f'{name}.err', 'a')
        # A session belongs to the directory of the process that started it, so each one gets a shell in its own directory.
        self.p = subprocess.Popen(['sh', '-c', '"$0" mcp; exit $?', daemon.binary], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=self.errors, text=True, encoding='utf-8', bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        i = self.send('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'load-check', 'version': '1'}})
        if not self.wait([i], 180) or 'result' not in self.answers[i][1]:
            sys.exit(f'{name}: no session: {self.answers.get(i)}')
        self.write({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        for text in self.p.stdout:
            now = clock()
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                with self.new:
                    self.answers[m['id']] = (now, m)
                    self.new.notify_all()

    def write(self, m):
        self.p.stdin.write(json.dumps(m) + '\n')
        self.p.stdin.flush()

    def send(self, method, params):
        self.n += 1
        self.write({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        return self.n

    def call(self, name, **arguments):
        return self.send('tools/call', {'name': name, 'arguments': arguments})

    def wait(self, ids, limit):
        """The first of these calls that has an answer, or None after the limit."""
        end = clock() + limit
        with self.new:
            while True:
                done = [i for i in ids if i in self.answers]
                if done:
                    return min(done, key=lambda i: self.answers[i][0])
                if not self.new.wait(max(0, end - clock())) and clock() >= end:
                    return None

    def outcome(self, i):
        """(outcome, body): outcome is ok, given up, busy or error."""
        if i not in self.answers:
            return 'given up', 'no answer'
        m = self.answers.pop(i)[1]
        if 'error' in m:
            e = m['error']
            return 'busy' if e.get('code') == -32002 else 'given up' if e.get('code') in (0, -32001) or 'abandoned' in str(e) else 'error', e
        r = m['result']
        text = '\n'.join(c.get('text', '') for c in r.get('content', []))
        if r.get('isError'):
            return 'given up' if 'was abandoned' in text or 'deadline' in text else 'error', text[:600]
        try:
            return 'ok', json.loads(text)
        except ValueError:
            return 'ok', text

    def tool(self, name, **arguments):
        """(seconds, outcome, body)"""
        start = clock()
        i = self.call(name, **arguments)
        self.wait([i], 90)
        return clock() - start, *self.outcome(i)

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
        home = str(root / 'home')
        self.env.update({k: home for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 'd.sock'), GORTEX_DAEMON_PIDFILE=str(root / 'd.pid'),
                        GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'), GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1',
                        GIT_CONFIG_GLOBAL=str(root / 'gitconfig'), **extra)
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n')
        self.log = root / 'stdout.txt'

    def start(self, *flags):
        self.out = open(self.log, 'a')
        self.began, self.log_start = clock(), self.log.stat().st_size
        self.p = subprocess.Popen([self.binary, *flags, 'daemon', 'start', '--backend-path', str(self.root / 'store.sqlite')], cwd=self.root, env=self.env,
                                  stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        while self.control('probe') is None:
            if clock() - self.began > 600 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.05)
        return self

    def run(self, *a, cwd=None):
        return subprocess.run([self.binary, *a], cwd=cwd or self.root, env=self.env, capture_output=True, text=True, encoding='utf-8')

    def fail(self, why):
        say(why, '\n'.join(self.log.read_text(errors='replace').split('\n')[-25:]))
        sys.exit(1)

    def control(self, kind):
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

    def cpu(self):
        """(processor seconds of the daemon, processor seconds of its finished children, whether a child runs)"""
        own, children, running = 0, 0, False
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = open(f'/proc/{x}/stat').read().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(x) == self.p.pid:
                own, children = int(f[11]) + int(f[12]), int(f[13]) + int(f[14])
            running = running or (int(f[1]) == self.p.pid and f[0] != 'Z')
        tick = os.sysconf('SC_CLK_TCK')
        return own / tick, children / tick, running

    def ready(self, limit=5400, quiet=REST):
        """Waits until everything is indexed and the daemon has rested for a while."""
        start, rested, state = clock(), clock(), ''
        used = self.cpu()[0]
        while clock() - start < limit and self.p.poll() is None:
            time.sleep(3)
            before, (used, _, running) = used, self.cpu()
            probe = self.control('probe') or {}
            state = f'processor {used - before:.2f} s in the last 3 s, a child process runs: {running}, ready: {probe.get("ready")}, enriched: {probe.get("enriched")}'
            if used - before > .6 or running or not (probe.get('ready') and probe.get('enriched')):
                rested = clock()
            if clock() - rested > quiet:
                return
        self.fail(f'not ready in time ({state})')

    def stop(self):
        start = clock()
        self.run('daemon', 'stop')
        try:
            self.p.wait(300)
        except subprocess.TimeoutExpired:
            self.p.kill()
        self.out.close()
        return clock() - start

    def events(self):
        """The structured lines that the daemon has written since its last start."""
        with open(self.log, errors='replace') as f:
            f.seek(self.log_start)
            for t in f:
                if t.startswith('{'):
                    try:
                        yield json.loads(t)
                    except ValueError:
                        pass

    def warnings(self):
        return collections.Counter(e.get('msg') for e in self.events() if e.get('level') in ('warn', 'error')).most_common(20)


def git(daemon, cwd, *a):
    return subprocess.run(['git', *a], cwd=cwd, env=daemon.env, check=True, capture_output=True, text=True, encoding='utf-8').stdout


class Agents:
    """Each agent renames a function in its own checkout and at once searches for the new name, until stop()."""

    def __init__(self, daemon, places, pause, first=0):
        self.done, self.pause, self.seen, self.first, self.stale = threading.Event(), pause, collections.defaultdict(list), {}, 0
        self.threads = [threading.Thread(target=self.work, args=(Session(daemon, tree, f'agent-{tree.name}'), path, i)) for i, (tree, path) in enumerate(places, first)]
        for t in self.threads:
            t.start()

    @staticmethod
    def name(i, state):
        return f'loadAgent{i}State{state}'

    def note(self, what, seconds, outcome, body):
        self.seen[what, outcome].append((clock(), seconds))
        if outcome != 'ok':
            self.first.setdefault((what, outcome), str(body)[:400])

    def work(self, s, path, i):
        state = 1 if self.name(i, 1) in path.read_text(encoding='utf-8') else 0
        while not self.done.wait(self.pause):
            old, new = self.name(i, state), self.name(i, 1 - state)
            self.note('edit', *s.tool('edit', operation='file', target={'file': str(path)}, match=f'func {old}() {{}}', replacement=f'func {new}() {{}}'))
            if new not in path.read_text(encoding='utf-8'):
                continue
            state = 1 - state
            r = s.tool('search', operation='symbols', query=new, output={'format': 'json'})
            self.note('read back', *r)
            self.stale += r[1] == 'ok' and f'{path.name}::{new}' not in json.dumps(r[2])
        s.close()

    def stop(self):
        self.done.set()
        for t in self.threads:
            t.join()

    def report(self, since=0, until=float('inf')):
        for (what, outcome), xs in sorted(self.seen.items()):
            xs = [s for t, s in xs if since <= t <= until]
            if xs:
                say(' ', line(f'{what} {outcome}', xs))
        say('  searches that did not show the new name yet:', self.stale)
        for k, v in self.first.items():
            say(' ', *k, 'for example:', v)


def add_function(path, i):
    with open(path, 'a', encoding='utf-8') as f:
        f.write(f'\nfunc {Agents.name(i, 0)}() {{}}\n')


def small_repository(daemon, source, path):
    shutil.copytree(source, path)
    for f in [path, *path.rglob('*')]:
        f.chmod(f.stat().st_mode | 0o200)
    add_function(path / 'command.go', 0)
    add_function(path / 'args.go', 90)
    git(daemon, path, 'init', '-q')
    git(daemon, path, 'add', '-A')
    git(daemon, path, 'commit', '-q', '-m', 'start')


def track(d, path):
    r = d.run('track', '--loading-wait', '90m', str(path), cwd=path)
    if r.returncode:
        d.fail(f'{path.name} could not be tracked: {r.stderr[-800:]}')


def self_check(d, small):
    """Tries every kind of call once in the small repository, to stop early when a call does not work as expected here."""
    s, old, new = Session(d, small, 'self-check'), Agents.name(90, 0), Agents.name(90, 1)

    def until(what, right, name, **arguments):
        start = clock()
        while True:
            seconds, outcome, body = s.tool(name, **arguments)
            if outcome == 'ok' and right(json.dumps(body)):
                return say(f'  {what}: works, {seconds:.3f} s, after {clock() - start:.1f} s')
            if clock() - start > 120:
                d.fail(f'{what}: {outcome} {str(body)[:1500]}')
            time.sleep(.5)
    say('== every call once')
    until('search', lambda t: f'args.go::{old}' in t, 'search', operation='symbols', query=old, output={'format': 'json'})
    until('edit', lambda t: new in (small / 'args.go').read_text(), 'edit', operation='file', target={'file': str(small / 'args.go')},
          match=f'func {old}() {{}}', replacement=f'func {new}() {{}}')
    until('search after the edit', lambda t: f'args.go::{new}' in t, 'search', operation='symbols', query=new, output={'format': 'json'})
    until('change check', lambda t: 'args.go' in t and '"changed_files"' in t, 'change', operation='detect', source={'scope': 'all'},
          output={'format': 'json', 'max_bytes': 0})
    s.close()


import re

OPEN = 'unresolved::'


def short(target):
    """The bare name that a link points to, whether or not it has a target."""
    return re.split(r'::|[./*#]', target.rstrip('()'))[-1]


def every_link(store, prefix):
    """{(source, kind, file, line, target): origin} of all links from one repository's files in a stopped daemon's store."""
    con = sqlite3.connect(f'file:{store}?mode=ro', uri=True)
    area = (prefix + '/', prefix + '0')
    out = {(f, k, p, n, t): o or 'none' for f, k, p, n, t, o in con.execute(
        'SELECT from_id, kind, file_path, line, to_id, origin FROM edges WHERE from_id >= ? AND from_id < ? UNION SELECT from_id, kind, file_path, line, to_id, origin FROM edges WHERE file_path >= ? AND file_path < ?', area * 2)}
    con.close()
    return out


def checked(*states):
    """{(file, line, name): targets} as the Go type checker has found them."""
    out = collections.defaultdict(set)
    for s in states:
        for (f, k, p, n, t), o in s.items():
            if o == 'lsp_resolved' and OPEN not in t:
                out[p, n, short(t)].add(t)
    return out


def source_line(tree, prefix, path, n):
    try:
        return (tree / path[len(prefix) + 1:]).read_text(errors='replace').split('\n')[n - 1].strip()[:110]
    except (OSError, IndexError):
        return '?'


def compare(title, before, after, truth, tree, prefix, examples=3):
    """Prints what is open in `after` and wasn't in `before`, and what has become of it, by kind and origin, with examples."""
    def by_place(links):
        exact, near = collections.defaultdict(list), collections.defaultdict(list)
        for (f, k, p, n, t), o in links.items():
            if OPEN not in t:
                exact[f, k, p, n, short(t)].append((t, o))
                near[k, p, n, short(t)].append((t, o, f))
        return exact, near
    say(f'== {title}: {len(before)} links before, {len(after)} after; open {sum(OPEN in x[4] for x in before)} and {sum(OPEN in x[4] for x in after)}; '
        f'the same {sum(before.get(x) == o for x, o in after.items())}')
    for word, old, new in (('LOST (open after, not open before)', before, after), ('GAINED (open before, not open after)', after, before)):
        exact, near = by_place(old)
        groups, verdicts, shown = collections.Counter(), collections.defaultdict(collections.Counter), collections.defaultdict(list)
        for x, origin in new.items():
            f, k, p, n, t = x
            if OPEN not in t or x in old:
                continue
            name = short(t)
            found = exact.get((f, k, p, n, name)) or [(a, b) for a, b, _ in near.get((k, p, n, name), ())]
            group = (k, origin, 'had a target, ' + found[0][1] if found else 'no such link on the other side')
            groups[group] += 1
            right = truth.get((p, n, name))
            verdict = 'the type checker has no link there' if not right else 'open, although the type checker knows the target' if not found else 'RIGHT' if found[0][0] in right else 'WRONG'
            verdicts[group][verdict] += 1
            if sum(v == verdict for v, _ in shown[group]) < examples:
                shown[group].append((verdict, f'{verdict}: {p}:{n} `{source_line(tree, prefix, p, n)}` from {f}, open as {t}' + (f', other side {found[0][0]}' if found else '') + (f', type checker {sorted(right)[:2]}' if right else '')))
        total = collections.Counter()
        for v in verdicts.values():
            total.update(v)
        say(f'RESULT {title}, {word}: {sum(groups.values())} {dict(total)}')
        for g, n in groups.most_common(14):
            say(f'  {n:6d}  {" / ".join(g[:2])} ({g[2]}) {dict(verdicts[g])}')
            for _, text in shown[g][:examples * 2]:
                say('            ', text[:520])
    moved = collections.Counter()
    exact, _ = by_place(before)
    for (f, k, p, n, t), o in after.items():
        was = exact.get((f, k, p, n, short(t)))
        if OPEN not in t and was and t not in [a for a, _ in was]:
            right = truth.get((p, n, short(t)), ())
            moved[k, o, 'now RIGHT' if t in right else 'was RIGHT, now WRONG' if any(a in right for a, _ in was) else 'type checker: neither or no link there'] += 1
    say(f'RESULT {title}, another target than before: {sum(moved.values())} {dict((" / ".join(a), b) for a, b in moved.most_common(12))}')


import base64, gzip

root, released, given, source_first, source_second = P(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
REPOS = ('tools', 'text')
STATES = ('old, added at rest', 'old, read again as a whole', 'new, added at rest', 'new, read again as a whole', 'upgrade: the old store, opened by the new version')


def base(target):
    return re.split(r'#(?:param|local):', target)[0]


def measure(here, binary, version, later, out, notes):
    here.mkdir(parents=True)
    d = Daemon(here, binary)
    for repo, source in zip(REPOS, (source_first, source_second)):
        shutil.copytree(source, here / repo)
        for f in [here / repo, *(here / repo).rglob('*')]:
            f.chmod(f.stat().st_mode | 0o200)
        for a in (('init', '-q'), ('add', '-A'), ('commit', '-q', '-m', 'start')):
            git(d, here / repo, *a)

    def keep(state):
        d.stop()
        out[state] = {r: every_link(here / 'store.sqlite', r) for r in REPOS}
        notes.append(f'{state}: ' + ', '.join(f'{r} {len(x)} links, open {sum(OPEN in y[4] for y in x)}' for r, x in out[state].items()))

    def restart(state):
        d.start()
        d.ready(2400, 25)
        for e in d.events():
            if e.get('route') or e.get('phase') and 'start' in e.get('msg', '') or re.search('semantic enrichment (complete|result)|arguments|extractor|upgrade|migrat', e.get('msg', '')):
                notes.append(f'    {state}: ' + json.dumps({k: v for k, v in e.items() if k in ('msg', 'route', 'phase', 'repo', 'prefix', 'files', 'changed_files', 'stale', 'stale_files', 'full', 'elapsed', 'from', 'to', 'reason')})[:260])

    d.start()
    for repo in REPOS:
        r = d.run('track', '--loading-wait', '90m', str(here / repo), cwd=here / repo)
        notes.append(f'{version}: {repo} added, ended with {r.returncode}')
        d.ready(1500, 25)
    keep(version + ', added at rest')
    kept = here / 'kept'
    kept.mkdir()
    for p in here.glob('store.sqlite*'):
        shutil.copy2(p, kept / p.name)
    shutil.copytree(here / 'home', kept / 'home')
    d.env['GORTEX_WARMUP_FULL_RETRACK'] = '1'
    restart(version + ', read again as a whole')
    del d.env['GORTEX_WARMUP_FULL_RETRACK']
    keep(version + ', read again as a whole')
    if later:
        for p in here.glob('store.sqlite*'):
            p.unlink()
        shutil.rmtree(here / 'home')
        for p in kept.iterdir():
            (shutil.copytree if p.is_dir() else shutil.copy2)(p, here / p.name)
        d.binary = later
        restart(STATES[4])
        keep(STATES[4])


out, notes, failed = {}, {'old': [], 'new': []}, []


def guarded(version, *a):
    try:
        measure(root / version, *a, out, notes[version])
    except BaseException as e:
        failed.append(version)
        notes[version].append(f'STOPPED: {type(e).__name__} {e}')


threads = [threading.Thread(target=guarded, args=x) for x in (('old', released, 'old', given), ('new', given, 'new', None))]
for t in threads:
    t.start()
for t in threads:
    t.join()
for name in notes:
    for n in notes[name]:
        say(n)
if failed:
    sys.exit(f'stopped: {failed}')

for r in REPOS:
    tree, states = root / 'new' / r, [out[s][r] for s in STATES]
    truth = checked(*states)

    def judge(x):
        f, k, p, n, t = x
        if OPEN in t:
            return 'open'
        right = truth.get((p, n, short(base(t))))
        return 'not judged' if not right else 'right' if base(t) in right else 'wrong'
    verdicts = [{x: judge(x) for x in s} for s in states]
    say(f'\n######## {r}: the type checker knows {len(truth)} places')
    for s, v in zip(STATES, verdicts):
        say(f'RESULT {r}, {s}:', dict(collections.Counter(v.values())), '; without the type checker\'s own links:', dict(collections.Counter(w for x, w in v.items() if out[s][r][x] != 'lsp_resolved')))

    def spots(i, verdict):
        """{(kind, file, line, target)} of all links with that verdict"""
        found = {}
        for x, w in verdicts[i].items():
            if w == verdict:
                found.setdefault((x[1], x[2], x[3], base(x[4])), []).append((x[0], x[4], states[i][x]))
        return found
    for a, b in ((1, 3), (1, 4), (0, 2), (0, 4), (2, 3), (2, 4), (3, 4), (0, 1)):
        for verdict in ('right', 'wrong'):
            before, after = spots(a, verdict), spots(b, verdict)
            for word, x, y in (('gone', before, after), ('new', after, before)):
                lost = sorted(set(x) - set(y))
                groups = collections.defaultdict(list)
                for spot in lost:
                    groups[spot[0], '+'.join(sorted({o for _, _, o in x[spot]}))].append(spot)
                say(f'RESULT {r}: {STATES[a]} -> {STATES[b]}: {verdict} links {word}: {len(lost)}', {' / '.join(g): len(s) for g, s in sorted(groups.items(), key=lambda z: -len(z[1]))})
                if verdict == 'right' and word == 'gone':
                    index, whole = spots(2, 'right'), spots(3, 'right')
                    for g, s in groups.items():
                        say(f'    {" / ".join(g)}: {len(s)}, of them a new index of the new version has {sum(z in index for z in s)}, a whole re-read by the new version {sum(z in whole for z in s)}')
                        for k, p, n, t in s[:3]:
                            say(f'      {" / ".join(g)}: {p}:{n} `{source_line(tree, r, p, n)}` -> {t}')
    # Every place where the versions or states differ and the type checker knows the target, and a sample of the others, for sorting by hand.
    at = collections.defaultdict(set)
    for s in states:
        for x in s:
            at[x[2], x[3]].add(x)
    known, others = [], []
    judged_places = {(p, n) for p, n, _ in truth}
    for place, links_there in at.items():
        if any(len({s.get(x) for s in states}) > 1 for x in links_there):
            (known if place in judged_places else others).append(place)
    chosen = set(known)
    others = sorted(others, key=lambda q: hashlib.sha256(str(q).encode()).hexdigest())[:1500]
    rows = [[*x, *(s.get(x) for s in states)] for place in known + others for x in sorted(at[place])]
    lines = {f'{p}:{n}': source_line(tree, r, p, n) for p, n in known + others}
    packed = base64.b64encode(gzip.compress(json.dumps({'repo': r, 'states': STATES, 'rows': rows, 'lines': lines, 'truth': [[*k, sorted(v)] for k, v in truth.items() if (k[0], k[1]) in chosen]}).encode(), 9)).decode()
    say(f'{r}: {len(known)} places with and {len(others)} without a link from the type checker, {len(rows)} links, packed {len(packed)}')
    for i in range(0, len(packed), 6000):
        say(f'PACKED {r} {packed[i:i + 6000]}')
PY
python3 "$work/load.py" "$work/run" "$work/released" "$work/new" "$first" "$second"
