#!/bin/bash
# A second repository is added while the daemon is at rest, and while it is still starting. Expected: the same links both times.
# A try whose call didn't fall into the start is no pass. Part 1: this commit, fails if the links differ. Part 2: v0.64.14, only measured.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/late
here=$PWD
mkdir -p "$work/run"
go mod download
first=$(go list -m -f '{{.Dir}}' golang.org/x/tools) || exit 1
second=$(go list -m -f '{{.Dir}}' golang.org/x/text) || exit 1
if [ "${PART:-1}" = 2 ]; then
  git worktree add -q --detach "$work/released" v0.64.14 || exit 1
  cd "$work/released" || exit 1
fi
go build -trimpath -o "$work/gortex" ./cmd/gortex || exit 1
echo "part ${PART:-1}: built $("$work/gortex" version | head -1) from $(git rev-parse --short=9 HEAD)"
for d in "$first" "$second"; do (cd "$d" && go mod download) || echo "the modules that $(basename "$d") needs could not be loaded"; done
mode=strict; [ "${PART:-1}" = 2 ] && mode=measure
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


import re

WANTED = ('text/transform/transform.go::NewReader', 'text/language/tags.go::MustParse')
EVENTS = re.compile(r'warmup phase|queryable|semantic enrichment (starting|complete|failed|result)|enrichment (re-armed|skipped|withdrawn)|re-arming|recovering|still waits', re.I)


def repository(d, source, path):
    shutil.copytree(source, path)
    for f in [path, *path.rglob('*')]:
        f.chmod(f.stat().st_mode | 0o200)
    git(d, path, 'init', '-q')
    git(d, path, 'add', '-A')
    git(d, path, 'commit', '-q', '-m', 'start')


def links(prefix):
    """{(kind, origin): links} of one repository in the stopped daemon's store, and how many of them have no target yet."""
    con = sqlite3.connect(f'file:{root}/store.sqlite?mode=ro', uri=True)
    area = (prefix + '/', prefix + '0')
    out = {(k, o or 'none'): n for k, o, n in con.execute('SELECT kind, origin, count(*) FROM edges WHERE from_id >= ? AND from_id < ? GROUP BY 1, 2', area)}
    (open_ends,), = con.execute("SELECT count(*) FROM edges WHERE from_id >= ? AND from_id < ? AND instr(to_id, 'unresolved::') > 0", area)
    (outside,), = con.execute("SELECT count(*) FROM nodes WHERE id LIKE 'external::go:%'")
    con.close()
    return collections.Counter(out), open_ends, outside


def events(first):
    n = 0
    for e in d.events():
        if EVENTS.search(e.get('msg', '')) and n < 45:
            n += 1
            say('   ', {k: e[k] for k in ('ts', 'msg', 'phase', 'repo', 'provider', 'partial', 'degraded', 'degraded_reason', 'confirmed', 'added', 'coverage', 'duration_ms', 'elapsed', 'reason', 'passes', 'pending_repos', 'changed') if k in e})


def questions(whole=False):
    """What a user sees: the status, the list of repositories, and two answers."""
    st = d.control('status') or {}
    say('    status, work outstanding:', st.get('work_outstanding'))
    r = d.run('repos')
    say('    gortex repos:', re.sub(r'\s+', ' ', r.stdout + r.stderr)[:700])
    s = Session(d, large, 'question')
    for symbol in WANTED:
        seconds, outcome, body = s.tool('relations', operation='callers', target={'symbol': symbol}, options={'limit': 500}, output={'format': 'json'})
        nodes = body.get('nodes') if isinstance(body, dict) else None
        rest = {k: v for k, v in body.items() if k not in ('nodes', 'edges')} if isinstance(body, dict) else body
        if whole and symbol == WANTED[0]:
            say(f'    the complete answer to "who calls {symbol}":', json.dumps(body)[:14000])
        say(f'    who calls {symbol.split("::")[1]}: {outcome}, {len(nodes) if nodes is not None else "?"} symbols; the rest of the answer:', json.dumps(rest)[:900])
    s.close()


def against(found):
    now, open_ends, outside = found
    then, open_then, outside_then = reference
    gone = {f'{k} / {o}': (then[k, o], now[k, o]) for k, o in sorted(set(then) | set(now), key=lambda x: -abs(then[x] - now[x])) if then[k, o] != now[k, o]}
    # A whole start and an add at rest don't give exactly the same links. Only what lies outside both counts as different.
    odd = {}
    for x in set(then) | set(now) | set(whole_start[0]):
        low, high = sorted((then[x], whole_start[0][x]))
        spare = max(5, high // 100)
        if not low - spare <= now[x] <= high + spare:
            odd[' / '.join(x)] = (then[x], whole_start[0][x], now[x])
    total, wanted = sum(now.values()), sum(then.values())
    return gone, odd, f'{total} links of {wanted} ({100 * total / max(wanted, 1):.1f}%), without a target {open_ends} (at rest {open_then}), symbols of other modules {outside} (at rest {outside_then})'


def start_from_copy():
    for p in list(root.glob('store.sqlite*')):
        p.unlink()
    shutil.rmtree(root / 'home')
    for p in kept.iterdir():
        (shutil.copytree if p.is_dir() else shutil.copy2)(p, root / p.name)


def add(what):
    """Adds the second repository. Returns whether it worked and when, in seconds since 1970."""
    began, start, probe = time.time(), clock(), d.control('probe') or {}
    r = d.run('track', '--loading-wait', '90m', str(large), cwd=large)
    say(f'  {what}: the call began {start - d.began:.2f} s after the start (ready {probe.get("ready")}, enriched {probe.get("enriched")}), took {clock() - start:.1f} s, ended with {r.returncode}:',
        re.sub(r'\s+', ' ', r.stdout + r.stderr)[-300:])
    return r.returncode == 0, began, time.time()


def where(began, ended):
    """Which part of the daemon's start the call fell into, from the daemon's own log.
    The start's last phase (end_batch) switches the batch mode off, and it waits for every index that runs in that mode. So a call
    that was indexed in batch mode has ended, or nearly, when that phase ends; one that came too late has most of its time left."""
    at, zero = {}, time.time() - (clock() - d.began)
    for e in d.events():
        if e.get('msg') in ('daemon: warmup phase start', 'daemon: warmup phase done', 'daemon: graph queryable'):
            at.setdefault((e.get('phase', 'queryable'), e['msg'].split()[-1]), e['ts'])
    say('  the start, seconds after it began:', {' '.join(k): round(t - zero, 2) for k, t in at.items()}, f'; the call: {began - zero:.2f} to {ended - zero:.2f}')
    steps = {}
    for e in d.events():
        if e.get('msg') in ('daemon: warmup step start', 'daemon: warmup step complete') and e.get('step') in ('late_repositories', 'initial_base_first_copy', 'watcher_start'):
            steps[e['step'], e['msg'].split()[-1]] = round(e['ts'] - zero, 2)
    say('  the catch-up for late repositories, the first base copies and the file watching:', {' '.join(k): v for k, v in steps.items()})
    if ('late_repositories', 'complete') in steps:
        say(f"RESULT the catch-up took {steps['late_repositories', 'complete'] - steps['late_repositories', 'start']:.2f} s; file watching and base copies of all repositories began that much later")
    off = at.get(('end_batch', 'done'))
    shared = at.get(('deferred_passes_all', 'start'))
    if off is None:
        return 'unknown'
    if off < began + (ended - began) / 2:
        return 'after the start'
    return 'in the start, before the shared pass' if shared and ended < shared else 'in the start'


def settle():
    start = clock()
    d.ready(1500, 20)
    probe = d.control('probe') or {}
    say(f'  at rest after {clock() - start:.0f} s, ready {probe.get("ready")}, enriched {probe.get("enriched")}')


root, binary, source_first, source_second = P(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
strict = sys.argv[5] == 'strict'  # the new version has to pass, the released one is only measured
d = Daemon(root, binary)
first, large, kept = root / 'tools', root / 'text', root / 'kept'
repository(d, source_first, first)
repository(d, source_second, large)
sources = [p for p in sorted(first.rglob('*.go')) if 'testdata' not in p.parts and not p.name.endswith('_test.go')]

say('== the first repository alone')
d.start()
track(d, first)
settle()
d.stop()
kept.mkdir()
for p in root.glob('store.sqlite*'):
    shutil.copy2(p, kept / p.name)
shutil.copytree(root / 'home', kept / 'home')

say('== the second repository is added while the daemon is at rest')
d.start()
settle()
ok, *times = add('added at rest')
if not ok:
    d.fail('it could not be added')
settle()
say('  this call fell:', where(*times))
events('at rest')
questions(True)
d.stop()
reference = links('text')
rest_links = every_link(root / 'store.sqlite', 'text')
say(f'RESULT added at rest: {sum(reference[0].values())} links, without a target {reference[1]}, symbols of other modules {reference[2]}')
say('  links by kind and origin:', {f'{k} / {o}': n for (k, o), n in reference[0].most_common(60)})


say('== the same two repositories, both read again completely by a start')
d.env['GORTEX_WARMUP_FULL_RETRACK'] = '1'
d.start()
settle()
events('whole start')
d.stop()
del d.env['GORTEX_WARMUP_FULL_RETRACK']
whole_start = links('text')
whole_links = every_link(root / 'store.sqlite', 'text')
say(f'RESULT whole start: {sum(whole_start[0].values())} links, without a target {whole_start[1]}, symbols of other modules {whole_start[2]}')
say('  different from an add at rest, by kind and origin (at rest, whole start):',
    {f'{k} / {o}': (reference[0][k, o], whole_start[0][k, o]) for k, o in sorted(set(reference[0]) | set(whole_start[0])) if reference[0][k, o] != whole_start[0][k, o]})


def until_phase(name):
    """Waits until the start has reached this phase, at most two minutes."""
    end = clock() + 120
    while clock() < end:
        if any(e.get('phase') == name and e.get('msg') == 'daemon: warmup phase start' for e in d.events()):
            return
        time.sleep(.1)


red, hits, repeats = [], 0, 0
for i, (changed, wait) in enumerate(((0, None), (0, None), (400, None), (400, 'deferred_passes_all'), (400, 'deferred_passes_all'), (400, None)), 1):
    what = f'try {i} ({changed} files changed while stopped, added {"in the shared pass" if wait else "as soon as the daemon answered"})'
    say(f'== {what}')
    start_from_copy()
    for p in sources[:changed]:
        with open(p, 'a', encoding='utf-8') as f:
            f.write(f'\nfunc changedWhileStopped{i}{hashlib.sha256(str(p).encode()).hexdigest()[:8]}() {{}}\n')
    d.start()
    if wait:
        until_phase(wait)
    ok, *times = add(what)
    settle()
    place = where(*times)
    inside = place.startswith('in the start')
    events(what)
    questions(ok and inside and not hits)
    d.stop()
    if not ok:
        say(f'RESULT try {i}: the call was refused')
        continue
    compare(f'try {i}, both read again by a start -> added during the start', whole_links, every_link(root / 'store.sqlite', 'text'), checked(rest_links, whole_links), large, 'text', 1)
    gone, odd, text = against(links('text'))
    verdict = ('DIFFERENT' if odd else 'same') if inside else 'no answer, the call came too late' if not odd else 'DIFFERENT, although the call came after the start'
    say(f'RESULT try {i}, the call fell {place}: {verdict}; {text}')
    say('  outside both references, by kind and origin (at rest, whole start, now):', odd)
    say('  not as at rest, by kind and origin (at rest, now):', gone)
    hits += inside
    if odd:
        red.append(i)
        if repeats < 3:
            repeats += 1
            d.start()
            settle()
            events('next start')
            questions()
            d.stop()
            now_links = every_link(root / 'store.sqlite', 'text')
            truth = checked(rest_links, whole_links)
            compare(f'try {i}, both read again by a start -> after the next start', whole_links, now_links, truth, large, 'text')
            compare(f'try {i}, added at rest -> after the next start', rest_links, now_links, truth, large, 'text', 1)
            gone, odd, text = against(links('text'))
            say(f'RESULT try {i}, after the next start: {"DIFFERENT" if odd else "same"}; {text}')
            say('  outside both references, by kind and origin (at rest, whole start, now):', odd)
say(f'RESULT {hits} of 6 calls fell into the start; different links after {len(red)} of 6: {red}')
if strict and (red or not hits):
    sys.exit(1 if red else 2)
PY
python3 "$work/load.py" "$work/run" "$work/gortex" "$first" "$second" $mode
