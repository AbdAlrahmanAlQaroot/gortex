#!/bin/bash
# The deletion of a removed repository's rows, with a real daemon.
#
# The rule for the decision, written before the run:
#  - This repository removed, eight agents in eight worktrees of a small second one, a save every 5 s each:
#    the deletion ends within 45 minutes, or its remaining rows fall steadily so that it would clearly end.
#  - Without saves it takes at most twice as long as the deletion in v0.64.14, which blocks the start there.
#  - Saves during the deletion: p95 at most 10% above the p95 with the version before these changes and without a
#    deletion, on the same machine; no save above 2 s because of the deletion.
#  - A step holds the writer for at most 1 s, and no step is repeated at the same size over and over.
#  - After a stop in the middle the next start finishes the deletion, and the small repository then has the same rows
#    as when it is indexed alone. Rows that the version before these changes leaves as well don't count.
#  - Adding the repository again gives the same rows as a fresh index.
#  - v0.64.14 can't open a store of this version, so the commit before these changes stands in for it. It also deletes
#    before the first answer.
#  - If constant saves (about five per second) stall the deletion, that alone is no reason against it while the store stays correct and
#    the deletion goes on once there are gaps.
set -uo pipefail
began=$SECONDS
work=${RUNNER_TEMP:-/tmp}/load
before=746e96d19785d982e2910d4c55bfa7d06675ab7d
here=$PWD
sed -n '4,17p' "$0"
mkdir -p "$work/builds" "$work/run"
go mod download
# Two of the builds write one line for each step of the deletion.
cat > "$work/measure.py" <<'PY'
import re, sys
d = 'internal/graph/store_sqlite/'
def change(name, pairs):
    s = open(d + name).read()
    for pattern, new, want in pairs:
        s, n = re.subn(pattern, new, s, flags=re.M)
        assert n == want, (name, pattern, n)
    open(d + name, 'w').write(s)
def step(kind, removed):
    return (r'^\tdefer s\.writeMu\.Unlock\(\)\n(\t.*\n\t\treturn (?!fmt).*bulk window active)', '\tdefer s.writeMu.Unlock()\n\tcleanupLocked := time.Now()\n\tdefer func() { cleanupStep("%s", ctx, %s, cleanupWant, cleanupLocked) }()\n' % (kind, removed) + r'\1', 1)
lock = r'^(\tif err :?= s\.writeMu\.LockContext\((?:ctx|step)\); err != nil \{\n\t\treturn cursor)'
want = '\tcleanupWant := time.Now()\n' + r'\1'
change('startup_orphan_advance.go', [
    (lock, want, 1), step('sidecars', 'n'),
    (r'^\ts\.yieldToEditWriters\(ctx\)\n', '\tcleanupFrom := time.Now()\n\ts.yieldToEditWriters(ctx)\n\tcleanupGave = time.Since(cleanupFrom)\n\tdefer func() { cleanupLog = time.Since(cleanupFrom) - cleanupGave }()\n', 1),
])
change('startup_orphan_fts.go', [(lock, want, 1), step('search', 'deleted')])
s = open(d + 'startup_orphan_graph.go').read()
at = s.index('func (s *Store) advanceStartupOrphanPlaceholderChunk(')
parts = []
for text, kind in ((s[:at], 'graph'), (s[at:], 'scan')):
    text, n = re.subn(r'^(\tif err := s\.writeMu\.LockContext\(ctx\); err != nil \{)', want, text, flags=re.M)
    assert n == 1, (kind, 'lock', n)
    p, new, _ = step(kind, 'n')
    text, n = re.subn(p, new, text, flags=re.M)
    assert n == 1, (kind, 'unlock', n)
    parts.append(text)
open(d + 'startup_orphan_graph.go', 'w').write(''.join(parts))
open(d + 'cleanup_step_line.go', 'w').write('''package store_sqlite

import (
	"context"
	"fmt"
	"os"
	"time"
)

var cleanupGave, cleanupLog time.Duration

func cleanupStep(kind string, ctx context.Context, removed int, want, locked time.Time) {
	end := time.Now()
	fmt.Fprintf(os.Stderr, "cleanup step kind=%s at=%d rows=%d removed=%d gave=%.4f log=%.4f waited=%.4f held=%.4f\\n",
		kind, end.UnixMilli(), sweepBatchFrom(ctx), removed, cleanupGave.Seconds(), cleanupLog.Seconds(), locked.Sub(want).Seconds(), end.Sub(locked).Seconds())
	cleanupGave, cleanupLog = 0, 0
}
''')
PY
build() { # name commit measured
  git worktree add -q --detach "$work/src-$1" "$2" || return 1
  cd "$work/src-$1" || return 1
  if [ -n "${3:-}" ]; then
    python3 "$work/measure.py" && git diff | grep '^[+-]' && go build -trimpath -o "$work/builds/$1" ./cmd/gortex || {
      echo "FAIL $1: the lines for single steps don't work, built without them"
      git checkout -q -- . && git clean -qfd internal && go build -trimpath -o "$work/builds/$1" ./cmd/gortex; }
  else
    go build -trimpath -o "$work/builds/$1" ./cmd/gortex
  fi
  local rc=$?
  cd "$here" && echo "built $1: $("$work/builds/$1" version | head -1), ${2:0:9}"
  return $rc
}
build new "$(git rev-parse HEAD)" measured || exit 1
small=$(go list -m -f '{{.Dir}}' github.com/spf13/cobra) || exit 1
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
        start = rested = clock()
        used = self.cpu()[0]
        while clock() - start < limit and self.p.poll() is None:
            time.sleep(3)
            before, (used, _, running) = used, self.cpu()
            probe = self.control('probe') or {}
            if used - before > .6 or running or not (probe.get('ready') and probe.get('enriched')):
                rested = clock()
            if clock() - rested > quiet:
                return
        self.fail('not ready in time')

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

QUICK, SAVE = .1, 1 if TRIAL else 5


def stored():
    """Rows of the stopped daemon's store: {(table, repository): count}. Rows of worktrees count for the large repository only."""
    con, out = sqlite3.connect(f'file:{root}/store.sqlite?mode=ro', uri=True), {}
    for (t,) in con.execute("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name").fetchall():
        try:
            columns = [c[1] for c in con.execute(f'PRAGMA table_info("{t}")')]
            if 'repo_prefix' in columns:
                where = "WHERE view_gen = 0 OR repo_prefix = 'repo'" if 'view_gen' in columns else ''
                for prefix, n in con.execute(f'SELECT repo_prefix, count(*) FROM "{t}" {where} GROUP BY 1'):
                    out[t, prefix] = n
        except sqlite3.Error as e:
            say(f'  {t} not counted: {e}')
    where = "WHERE view_gen = 0 OR from_id >= 'repo/' AND from_id < 'repo0'" if 'view_gen' in [c[1] for c in con.execute('PRAGMA table_info(edges)')] else ''
    for prefix, n in con.execute(f"SELECT substr(from_id, 1, max(0, instr(from_id, '/') - 1)), count(*) FROM edges {where} GROUP BY 1"):
        if prefix in ('repo', 'small'):
            out['edges', prefix] = n
    con.close()
    return out


def contents(prefix):
    """Per column of nodes and edges a sum over the rows of one repository's base that doesn't depend on their order or on row numbers."""
    con, out = sqlite3.connect(f'file:{root}/store.sqlite?mode=ro', uri=True), {}
    for t, key, skip in (('nodes', ['id'], set()), ('edges', ['from_id', 'to_id', 'kind'], {'id'})):
        columns = [c[1] for c in con.execute(f'PRAGMA table_info("{t}")') if c[1] not in skip]
        rest = [c for c in columns if c not in key]
        sums = [0] * (len(rest) + 1)
        for row in con.execute(f"SELECT {', '.join(key + rest)} FROM {t} WHERE view_gen = 0 AND {key[0]} >= ? AND {key[0]} < ?", (prefix + '/', prefix + '0')):
            k = row[:len(key)]
            sums[0] += hash(k)
            for i, v in enumerate(row[len(key):], 1):
                sums[i] += hash((k, v))
        out[t] = dict(zip(['key'] + rest, sums))
    con.close()
    return out


def differing(what, a, b):
    say(f'  {what}: columns whose contents differ:', {t: [c for c in a[t] if a[t][c] != b[t].get(c)] for t in a})


def size():
    con = sqlite3.connect(f'file:{root}/store.sqlite?mode=ro', uri=True)
    page, pages, free = (con.execute(f'PRAGMA {n}').fetchone()[0] for n in ('page_size', 'page_count', 'freelist_count'))
    con.close()
    return f'store file {page * pages >> 20} MiB, {page * free >> 20} MiB of it free'


def compare(what, now, want):
    keys = sorted(now.keys() | want.keys())
    wrong = {f'{t} of {p or "none"}': (want.get((t, p), 0), now.get((t, p), 0)) for t, p in keys if want.get((t, p), 0) != now.get((t, p), 0)}
    say(f'  {what}: {len(keys)} counts compared, {len(wrong)} differ (wanted, found):', wrong)
    return wrong


def cold():
    subprocess.run(['sudo', 'sh', '-c', 'sync; echo 3 > /proc/sys/vm/drop_caches'], check=True)


class Watch:
    """Starts the daemon with an empty file cache and follows it: ready, first answer, progress of the cleanup."""

    def __init__(self, d, patience=1800):
        cold()
        self.logs = {p: p.stat().st_size if p.exists() else 0 for p in (d.log, d.root / 'daemon.log')}
        self.d, self.rows, self.ready, self.done = d.start(), [], None, threading.Event()
        self.thread = threading.Thread(target=self.follow)
        self.thread.start()
        while True:
            s = Session(d, small, 'first')
            _, outcome, body = s.tool('search', operation='symbols', query=Agents.name(0, 0)[:-1], output={'format': 'json'})
            s.close()
            if outcome == 'ok' and f'command.go::{Agents.name(0, 0)[:-1]}' in json.dumps(body):
                break
            if clock() - d.began > patience:
                d.fail(f'no answer for the other repository: {outcome} {str(body)[:600]}')
            time.sleep(.2)
        self.answered = clock() - d.began

    def follow(self):
        while not self.done.wait(.2):
            if self.ready is None and (self.d.control('probe') or {}).get('ready'):
                self.ready = clock() - self.d.began
            p = (self.d.control('status') or {}).get('orphan_purge')
            if p:
                self.rows.append((clock() - self.d.began, p))

    def until(self, test, limit=2400):
        start = clock()
        while clock() - start < limit:
            if self.rows and test(self.rows[-1][1]):
                return True
            if self.d.p.poll() is not None:
                self.d.fail('the daemon ended')
            if not self.rows and self.ready is not None and clock() - self.d.began - self.ready > 300:
                break
            time.sleep(.1)
        say(f'  not reached within {clock() - start:.0f} s:', self.rows[-1:] or 'no cleanup seen')
        return False

    def end(self):
        self.done.set()
        self.thread.join()
        ready = 'not seen' if self.ready is None else f'{self.ready:.1f} s'
        say(f'  ready after {ready}, first answer for the other repository after {self.answered:.1f} s')
        phase = None
        for i, (t, p) in enumerate(self.rows):
            if p['phase'] != phase or i == len(self.rows) - 1:
                phase = p['phase']
                say(f'    {t:7.1f} s {phase}: {p["edges_removed"]} edges, {p["nodes_removed"]} nodes, {p["sidecars_removed"]} other rows')
        if len(self.rows) > 1:
            first, last = self.rows[0][0], self.rows[-1][0]
            marks, k = [], 0
            for t, p in self.rows:
                if t >= first + (last - first) * k / 15 or t == last:
                    marks.append(f'{t:.0f} s: {p["edges_removed"] + p["nodes_removed"] + p["sidecars_removed"]}')
                    k += 1
            say('    rows removed over time:', '; '.join(marks))
        reclaim = (self.d.control('status') or {}).get('wal_reclaim') or {}
        say('    steps of cleanup and retirement that gave way to a save, and those that waited the full 5 s:',
            reclaim.get('retirement_edit_yields'), reclaim.get('retirement_edit_yield_timeouts'))
        steps = [(b[0] - a[0], b[1]['edges_removed'] - a[1]['edges_removed']) for a, b in zip(self.rows, self.rows[1:])]
        moving = [(s, n) for s, n in steps if n > 0]
        if moving:
            say(f'  edges removed per second while it removed edges: {sum(n for _, n in moving) / sum(s for s, _ in steps):.0f}; put off {sum(p["phase"] == "deferred" for _, p in self.rows)} of {len(self.rows)} times that the status was read')
        for e in self.d.events():
            if e.get('step') == 'orphan_prefix_purge':
                say('   ', {k: v for k, v in e.items() if k in ('msg', 'step', 'elapsed', 'elapsed_ms', 'outcome', 'error')})
        self.steps()

    def steps(self):
        """The steps of the cleanup, from the lines that this check adds to the build before it compiles it."""
        text = ''
        for p, start in self.logs.items():
            if p.exists():
                with open(p, errors='replace') as f:
                    f.seek(start)
                    text += f.read()
        names = ('at', 'rows', 'removed', 'gave', 'log', 'waited', 'held')
        found = [dict(zip(names, map(float, m[1:])), kind=m[0]) for m in dict.fromkeys(
                 re.findall(r'cleanup step kind=(\w+) at=(\d+) rows=(\d+) removed=(\d+) gave=([\d.]+) log=([\d.]+) waited=([\d.]+) held=([\d.]+)', text))]
        self.holds = [x['held'] for x in found]
        if not found:
            return say('    no line for a single step in the log')
        for name, what in (('held', 'time that a step held the writer'), ('waited', "a step's wait for the writer"),
                           ('gave', 'time that a step gave way to saves'), ('log', "a step's wait for the write-ahead log")):
            xs = [x[name] for x in found]
            say(' ', line(what, xs).replace('calls', 'steps'), f'| {sum(xs):.0f} s together')
        for kind in dict.fromkeys(x['kind'] for x in found):
            xs = [x for x in found if x['kind'] == kind]
            say(f'    {kind}: {len(xs)} steps, {sum(x["removed"] == 0 for x in xs)} of them removed nothing, {sum(x["removed"] for x in xs):.0f} rows, writer held {sum(x["held"] for x in xs):.1f} s')
        say('    the longest holds:', ', '.join(f'{x["held"]:.3f} s for {x["removed"]:.0f} rows ({x["kind"]})' for x in sorted(found, key=lambda x: -x['held'])[:6]))
        late, row, most = 0, 0, 0
        for x in found:
            row = row + 1 if x['waited'] + x['held'] >= 1 else 0
            late, most = late + (row > 0), max(most, row)
        say(f'RESULT steps that ran out of their second and were repeated: {late} of {len(found)}, most in a row {most}; holds above 1 s: {sum(x["held"] > 1 for x in found)}; first sizes:', [int(x['rows']) for x in found[:10]])
        say('    over time:     steps    rows removed   rows allowed (smallest, median, largest)   writer held   waited for it   gave way')
        first, last = found[0]['at'] / 1000, found[-1]['at'] / 1000
        width = max(2, (last - first) / 15)
        for i in range(int((last - first) // width) + 1):
            xs = [x for x in found if i * width <= x['at'] / 1000 - first < (i + 1) * width]
            if xs:
                sizes = [int(x['rows']) for x in xs]
                say(f'    {i * width:6.0f} s {len(xs):8} {sum(x["removed"] for x in xs):15.0f} {min(sizes):13} {percentile(sizes, 50):6} {max(sizes):6} '
                    f'{sum(x["held"] for x in xs) / width:25.0%} {sum(x["waited"] for x in xs) / width:14.0%} {sum(x["gave"] for x in xs) / width:10.0%}')


FULL = os.environ.get('MODE') != 'compare'
LIMIT = float(os.environ.get('SECONDS_LEFT', 9000))
born = clock()
root = P(sys.argv[1]).resolve() / 'run'
root.mkdir()
builds = {n: Daemon(root, sys.argv[2] + '/' + n) for n in ('new', 'larger', 'before', 'released')}
new = builds['new']
large, small = root / 'repo', root / 'small'
git(new, root, 'clone', '-q', '--no-hardlinks', sys.argv[3], str(large))
git(new, large, 'checkout', '-q', '--detach', sys.argv[4])
small_repository(new, sys.argv[5], small)
place, trees = [(small, small / 'command.go')], []
for i in range(1, 9):
    tree = root / f'small{i}'
    git(new, small, 'worktree', 'add', '-q', '--detach', str(tree), 'HEAD')
    add_function(tree / 'command.go', i)
    trees.append((tree, tree / 'command.go'))


def state(place):
    return [x for x in place.iterdir() if x.name == 'home' or x.name.startswith(('small', 'store.sqlite'))]


def keep():
    (root / 'kept').mkdir()
    for x in state(root):
        subprocess.run(['cp', '-a', str(x), str(root / 'kept')], check=True)


def restore():
    for x in state(root):
        subprocess.run(['rm', '-rf', str(x)], check=True)
    for x in state(root / 'kept'):
        subprocess.run(['cp', '-a', str(x), str(root)], check=True)


def untrack():
    """The documented way: with the daemon stopped, only the configuration changes."""
    r = new.run('untrack', str(large))
    if r.returncode:
        new.fail('untrack: ' + (r.stdout + r.stderr)[-300:])


def scenario(title, needed, run, *a):
    """Runs one part from the kept state. A part that fails or has no time left doesn't end the others."""
    say(f'\n== {title}')
    if clock() - born + needed > LIMIT:
        return say(f'RESULT left out, {LIMIT - (clock() - born):.0f} s are left and it can need {needed} s')
    start = clock()
    restore()
    try:
        run(*a)
    except (Exception, SystemExit) as e:
        say(f'RESULT this part failed: {type(e).__name__} {e}')
    for d in builds.values():
        if getattr(d, 'p', None) and d.p.poll() is None:
            d.stop()
    say(f'  this part took {clock() - start:.0f} s')


def edits(agents, begin, end):
    return [s for (what, outcome), v in agents.seen.items() if what == 'edit' and outcome == 'ok' for t, s in v if begin <= t <= end]


def windows(agents, begin, end, width):
    out = []
    while begin < end:
        xs = edits(agents, begin, begin + width)
        out.append(f'{percentile(xs, 95):.3f} ({len(xs)})')
        begin += width
    say(f'    saves, p95 in s and number for every {width} s:', ', '.join(out))


def longest(holds):
    return f'{max(holds):.3f} s' if holds else 'not measured'


done = lambda p: p['phase'] == 'completed'
without = lambda: {k: n for k, n in whole.items() if k[1] != 'repo'}
BASELINE = 20 if TRIAL and not FULL else 300


def purge_time(d):
    return sum(e.get('elapsed') or 0 for e in d.events() if e.get('step') == 'orphan_prefix_purge')


reference, baseline = {}, []


def against(what, d):
    """Compares the rows left with those of the small repository alone and with those that the earlier version leaves."""
    now, rows = contents('small'), stored()
    reference[what] = rows, now
    out = []
    for name in ('small alone', 'earlier version'):
        if name in reference and name != what:
            wrong = compare(f'{what}, against {name}', rows, reference[name][0])
            differing(f'{what}, against {name}', now, reference[name][1])
            out.append(f'{len(wrong)} counts differ from "{name}"')
    say('  rows of the removed repository left:', {t: n for (t, p), n in rows.items() if p == 'repo'})
    return ', '.join(out)


def earlier(d, saves):
    """The version that deletes the rows before its first answer."""
    untrack()
    w = Watch(d, 1200)
    say(f'RESULT earlier version: first answer for the other repository after {w.answered:.1f} s, the deletion took {purge_time(d):.1f} s')
    if saves:
        agents, begin = Agents(d, trees, SAVE, 1), clock()
        time.sleep(BASELINE)
        end = clock()
        agents.stop()
        agents.report(begin, end)
        windows(agents, begin, end, 60)
        baseline.extend(edits(agents, begin, end))
        say(f'RESULT earlier version, saves of the eight agents without a deletion: {len(baseline)} saves, p95 {percentile(baseline, 95):.3f} s, longest {max(baseline, default=0):.3f} s, above 2 s: {sum(x > 2 for x in baseline)}')
    w.end()
    d.ready(quiet=REST // 2)
    d.stop()
    say(' ', size())
    if not saves:
        say('RESULT earlier version:', against('earlier version', d))


def quiet(d, limit):
    """Nobody saves. The daemon is stopped in the middle and goes on after the next start."""
    untrack()
    total, holds = 0, []
    for part in ('until it is stopped in the middle', 'after the next start'):
        w = Watch(d)
        half = part.startswith('until')
        reached = w.until((lambda p: p['edges_removed'] > whole['edges', 'repo'] // 3 or done(p)) if half else done, limit)
        rows = w.rows[-1][0] - w.rows[0][0] if w.rows else 0
        total += rows
        say(f'  {part}: {rows:.0f} s of cleanup')
        w.end()
        holds += w.holds
        if not half:
            d.ready(quiet=REST // 2)
        say(f'  the daemon stopped within {d.stop():.1f} s;', size())
    result = against('stop and resume', d)
    say(f'RESULT without saves: finished {reached}, {total:.0f} s of cleanup in both halves, longest hold of the writer {longest(holds)}; {result}')


def busy(d, places, pause, first, limit, rest, width):
    """Agents save during the whole cleanup, and for a while after it."""
    untrack()
    w = Watch(d)
    agents, begin = Agents(d, places, pause, first), clock()
    finished = w.until(done, limit)
    end = clock()
    say(f'  the saves went on for {end - begin:.0f} s of cleanup, it finished meanwhile: {finished}')
    agents.report(begin, end)
    windows(agents, begin, end, width)
    during = edits(agents, begin, end)
    if finished and rest:
        begin = clock()
        time.sleep(rest)
        after = edits(agents, begin, clock())
        say('  the same agents after the cleanup:')
        agents.report(begin, clock())
        windows(agents, begin, clock(), 60)
        say(f'RESULT saves after the cleanup: p95 {percentile(after, 95):.3f} s, longest {max(after, default=0):.3f} s')
    agents.stop()
    if not finished:
        rows = w.rows[-1:]
        start = clock()
        ended = w.until(done, 1200)
        say(f'  without saves from here: finished {ended} after {clock() - start:.0f} s more; before that:', rows)
    w.end()
    say(f'RESULT with saves: finished during the saves {finished} after {end - w.d.began:.0f} s; saves p95 {percentile(during, 95):.3f} s, longest {max(during, default=0):.3f} s; '
        f'longest hold of the writer {longest(w.holds)}')
    say(f'RESULT saves during the deletion: {len(during)}, above 2 s: {sum(x > 2 for x in during)}; p95 against the earlier version without a deletion: {percentile(during, 95) / percentile(baseline, 95) - 1:+.1%}')
    say('  warnings in the log:', *d.warnings(), sep='\n    ')
    d.stop()
    say(' ', size())
    left = stored()
    say(f'RESULT rows of the removed repository left: {sum(n for (t, p), n in left.items() if p == "repo")}')
    compare('after the cleanup', left, without())


def add_again(d):
    """The repository is added again while its rows are being deleted, and once more after they are gone."""
    untrack()
    w = Watch(d)
    w.until(lambda p: p['edges_removed'] > whole['edges', 'repo'] // 3 or done(p))
    start = clock()
    r = d.run('track', '--loading-wait', '90m', str(large), cwd=large)
    say(f'  adding it ended with {r.returncode} after {clock() - start:.0f} s:', (r.stdout + r.stderr)[-300:])
    d.ready()
    w.end()
    d.stop()
    during, rows = contents('repo'), stored()
    restore()
    untrack()
    w = Watch(d)
    w.until(done)
    w.done.set()
    w.thread.join()
    track(d, large)
    d.ready()
    d.stop()
    later, clean = contents('repo'), stored()
    wrong = compare('added during the deletion, against the first index', rows, whole)
    noise = compare('added after the deletion, against the first index', clean, whole)
    differing('added during the deletion, against the first index', during, fresh['repo'])
    differing('added after the deletion, against the first index', later, fresh['repo'])
    say(f'RESULT added during the deletion: {len(wrong)} counts differ from the first index; added after it: {len(noise)}')


say('== index both repositories')
new.start()
track(new, small)
self_check(new, small)
new.ready()
new.stop()
reference['small alone'] = stored(), contents('small')
new.start()
track(new, large)
new.ready()
say(f'  indexed after {clock() - new.began:.0f} s;', [{k: r.get(k) for k in ('files', 'nodes', 'edges')} for r in (new.control('status') or {}).get('tracked_repos') or []])
new.stop()
whole = stored()
fresh = {p: contents(p) for p in ('repo', 'small')}
say(f'  {size()};', {f'{t} of {p}': n for (t, p), n in whole.items() if t in ('nodes', 'edges')})
keep()
if FULL:
    scenario('the version before these changes, nobody saves', 600, earlier, builds['before'], False)
    scenario('the version before these changes, eight agents in eight worktrees after the deletion, a save every 5 s each', 700, earlier, builds['before'], True)
    scenario('this commit, nobody saves, one stop in the middle', 1500, quiet, new, 1800)
    scenario('this commit, eight agents in eight worktrees, a save every 5 s each', 4200, busy, new, trees, SAVE, 1, 2700, 300, 300)
    scenario('this commit, the repository is added again', 2400, add_again, new)
PY
build before $before || exit 1
export MODE=full
source=$here commit=$before
df -h "$work" | tail -1
export SECONDS_LEFT=$((180 * 60 - 500 - (SECONDS - began)))
echo "part ${PART:-1}: $SECONDS_LEFT s left for the measurements"
python3 "$work/load.py" "$work/run" "$work/builds" "$source" "$commit" "$small"
