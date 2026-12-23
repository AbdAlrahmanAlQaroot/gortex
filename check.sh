#!/bin/bash
# A short trial of two load runs with a small part of this repository. It only shows that the scripts work.
set -uo pipefail
export TRIAL=1
work=${RUNNER_TEMP:-/tmp}/load
before=746e96d19785d982e2910d4c55bfa7d06675ab7d
mkdir -p "$work/part" "$work/retry" "$work/cleanup"
go mod download
go build -o "$work/new" ./cmd/gortex || exit 1
git worktree add -q --detach "$work/before" $before || exit 1
(cd "$work/before" && go build -o "$work/old" ./cmd/gortex) || exit 1
echo "built $("$work/new" version | head -1) from $(git rev-parse --short=9 HEAD) and $("$work/old" version | head -1) from ${before:0:9}"
small=$(go list -m -f '{{.Dir}}' github.com/spf13/cobra) || exit 1
git archive HEAD go.mod internal/config internal/search internal/query internal/analysis | tar -x -C "$work/part"
(cd "$work/part" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -q -m start) || exit 1
part=$(git -C "$work/part" rev-parse HEAD)
cat > "$work/retry.py" <<'PY'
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

    def __init__(self, daemon, places, pause):
        self.done, self.pause, self.seen, self.first, self.stale = threading.Event(), pause, collections.defaultdict(list), {}, 0
        self.threads = [threading.Thread(target=self.work, args=(Session(daemon, tree, f'agent-{tree.name}'), path, i)) for i, (tree, path) in enumerate(places)]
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


CALLS, ROUNDS, CLIENTS, TREES = 20 if TRIAL else 200, 5 if TRIAL else 40, 8, 8
SAME = ('timings_ms', 'coalesced', 'coalesced_age_ms', 'barrier_wait_ms')


def changes(s):
    return s.call('change', operation='detect', source={'scope': 'all'}, output={'format': 'json', 'max_bytes': 0})


class Answers:
    """What came back: times, outcomes, how many calls joined a running one, and how many different answers there were."""

    def __init__(self):
        self.lock, self.n, self.first, self.bodies, self.ages = threading.Lock(), collections.Counter(), {}, collections.Counter(), []
        self.sample = {}

    def add(self, outcome, body):
        with self.lock:
            self.n[outcome] += 1
            if outcome != 'ok' or not isinstance(body, dict):
                self.first.setdefault(outcome, str(body)[:500])
                return
            self.n['joined'] += body.get('coalesced') is True
            self.n['not complete'] += body.get('complete') is not True
            if body.get('coalesced'):
                self.ages.append(body.get('coalesced_age_ms', 0) / 1000)
            rest = {k: v for k, v in body.items() if k not in SAME}
            digest = hashlib.sha256(json.dumps(rest, sort_keys=True).encode()).hexdigest()[:12]
            self.bodies[digest] += 1
            self.sample.setdefault(digest, rest)

    def report(self):
        say('  answers:', dict(self.n))
        if self.ages:
            say('  a joined run was already', line('under way', self.ages))
        say('  different answers, times left out:', dict(self.bodies.most_common(8)))
        kinds = [d for d, _ in self.bodies.most_common(3)]
        for a, b in zip(kinds, kinds[1:]):
            say('    differ in:', [k for k in sorted(self.sample[a].keys() | self.sample[b].keys()) if self.sample[a].get(k) != self.sample[b].get(k)])
        if kinds:
            say('  most frequent one:', {k: len(v) if isinstance(v, (list, dict)) else v for k, v in self.sample[kinds[0]].items() if k not in ('repo_root', 'target_file')})
        for k, v in self.first.items():
            say(' ', k, 'for example:', v)


def phase(d, what, body):
    """Runs body(answers) and prints what it cost the daemon."""
    say(f'\n== {what}')
    answers, before, start = Answers(), d.cpu(), clock()
    body(answers)
    after, seconds = d.cpu(), clock() - start
    say(f'  took {seconds:.1f} s; processor seconds: daemon {after[0] - before[0]:.1f}, its Git processes {after[1] - before[1]:.1f}')
    answers.report()
    return answers


root = P(sys.argv[1]).resolve() / 'run'
root.mkdir()
d = Daemon(root, sys.argv[2])
primary = root / 'repo'
git(d, root, 'clone', '-q', '--no-hardlinks', sys.argv[3], str(primary))
git(d, primary, 'checkout', '-q', '--detach', sys.argv[4])
trees = [root / f'tree{i}' for i in range(1, TREES + 1)]
for t in trees:
    git(d, primary, 'worktree', 'add', '-q', '--detach', str(t), 'HEAD')
names = [n for n in git(d, primary, 'ls-files', 'internal').split('\n') if n.endswith('.go') and not n.endswith('_test.go') and 'testdata/' not in n]
names = sorted(n for n in names if (primary / n).read_bytes().count(b'\n') >= 80 and b'Code generated' not in (primary / n).read_bytes())
chosen = [names[i * len(names) // 20] for i in range(20)]
places = [(t, t / chosen[11 + i]) for i, t in enumerate(trees)]
for i, (_, path) in enumerate(places):
    add_function(path, i)

small = root / 'small'
small_repository(d, sys.argv[5], small)
d.start('--log-level', 'debug')
track(d, small)
self_check(d, small)
track(d, primary)
d.ready()
say(f'indexed after {clock() - d.began:.0f} s')
# 10 modified files with 4 separate hunks and 1 deleted file in the primary checkout, which nobody edits during the run
for n in chosen[:10]:
    rows = (primary / n).read_text(encoding='utf-8').split('\n')
    for k in (4, 3, 2, 1):
        rows.insert(k * len(rows) // 5, f'// load check {k}')
    (primary / n).write_text('\n'.join(rows), encoding='utf-8')
(primary / chosen[10]).unlink()
say('modified:', *chosen[:10], '| deleted:', chosen[10], '| the agents edit:', *chosen[11:11 + TREES])
for i, t in enumerate([primary, *trees]):
    s = Session(d, t, f'first{i}')
    for _ in range(60):
        seconds, outcome, body = s.tool('search', operation='symbols', query='detectChanges', output={'format': 'json'})
        if outcome == 'ok':
            break
        time.sleep(5)
    say(f'checkout {i}: first search {outcome} after {seconds:.2f} s', '' if outcome == 'ok' else body)
    if outcome != 'ok':
        d.fail('this checkout does not answer')
    s.close()
d.ready()
status = d.control('status') or {}
say('repositories:', [{k: r.get(k) for k in ('files', 'nodes', 'edges')} for r in status.get('tracked_repos') or []], 'memory', (status.get('memory_bytes') or 0) >> 20, 'MiB')
client = Session(d, primary, 'client')
clients = [client] + [Session(d, primary, f'client{i}') for i in range(1, CLIENTS)]
quiet = []


def alone(answers):
    for _ in range(20):
        start, i = clock(), changes(client)
        client.wait([i], 90)
        quiet.append(clock() - start)
        answers.add(*client.outcome(i))
    say(' ', line('change check', quiet))


phase(d, '20 change checks, one at a time, nothing else running', alone)
patience = max(.05, percentile(quiet, 50) / 2)
first = []


def retrying(answers):
    """The client asks again when it has waited for `patience`; the earlier calls go on. At most 4 calls for one question."""
    sent = 0
    for _ in range(CALLS):
        start, ids = clock(), []
        while True:
            ids.append(changes(client))
            got = client.wait(ids, patience if len(ids) < 4 else 90)
            if got or len(ids) == 4:
                break
        first.append((client.answers[got][0] if got else clock()) - start)
        for i in ids:
            client.wait([i], 90)
            answers.add(*client.outcome(i))
        sent += len(ids)
    say(' ', line('time until the first answer', first), f'| {sent} calls for {CALLS} questions, asked again after {patience:.2f} s')


together = []


def at_once(answers):
    """All clients ask the same question at the same moment."""
    gate = threading.Barrier(CLIENTS)

    def ask(s):
        for _ in range(ROUNDS):
            gate.wait()
            start, i = clock(), changes(s)
            s.wait([i], 90)
            together.append(clock() - start)
            answers.add(*s.outcome(i))
    ts = [threading.Thread(target=ask, args=(s,)) for s in clients]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    say(' ', line('change check', together))


def counters():
    last = None
    for e in d.events():
        if e.get('msg') == 'detect_changes answered' and 'flights_started' in e:
            last = e
    if last:
        say('  runs started so far:', last['flights_started'], '| calls that joined a run so far:', last['calls_coalesced'])


agents = Agents(d, places, 1.0)
time.sleep(5)
begin = clock()
a = phase(d, f'{CALLS} questions by a client that asks again, while {TREES} agents edit and search in their own worktrees', retrying)
counters()
agents.report(begin, clock())
say(f'RESULT retries: given up {a.n["given up"]}, errors {a.n["error"]}, busy {a.n["busy"]}, joined {a.n["joined"]}, first answer p95 {percentile(first, 95):.3f} s')
begin = clock()
a = phase(d, f'{ROUNDS} times {CLIENTS} clients at the same moment, while {TREES} agents edit and search', at_once)
counters()
agents.report(begin, clock())
say(f'RESULT at once: given up {a.n["given up"]}, errors {a.n["error"]}, busy {a.n["busy"]}, joined {a.n["joined"]}, p95 {percentile(together, 95):.3f} s')
status = d.control('status') or {}
say('  memory', (status.get('memory_bytes') or 0) >> 20, 'MiB; queue:', json.dumps(status.get('mcp_dispatch'))[:900])
agents.stop()
for s in clients:
    s.close()
say('  warnings in the log:', *d.warnings(), sep='\n    ')
say(f'  the daemon stopped within {d.stop():.1f} s')

say(f'\n== 20 times {CLIENTS} clients at the same moment with a limit of 100 ms for each call')
d = Daemon(root, sys.argv[2], GORTEX_MCP_TOOL_TIMEOUT='100ms').start('--log-level', 'debug')
d.ready()
clients = [Session(d, primary, f'short{i}') for i in range(CLIENTS)]
before, answers, left = (d.control('status') or {}).get('runtime'), Answers(), []
for _ in range(20):
    ids = [(s, changes(s)) for s in clients]
    for s, i in ids:
        s.wait([i], 90)
        answers.add(*s.outcome(i))
    start = clock()
    while clock() - start < 60:
        lanes = (((d.control('status') or {}).get('mcp_dispatch') or {}).get('lanes') or {}).values()
        if not any(x.get('draining') or x.get('cancelled_held') for x in lanes):
            break
        time.sleep(.01)
    left.append(clock() - start)
    time.sleep(.2)
answers.report()
say(' ', line('time until nothing was left running', left))
used = d.cpu()[0]
time.sleep(20)
say(f'  processor seconds in the next 20 s: {d.cpu()[0] - used:.2f}\n  before: {before}\n  after:  {(d.control("status") or {}).get("runtime")}')
counters()
say(f'RESULT short limit: errors {answers.n["error"]}, longest time until nothing was left running {max(left):.3f} s')
for s in clients:
    s.close()
say('  warnings in the log:', *d.warnings(), sep='\n    ')
say(f'  the daemon stopped within {d.stop():.1f} s')
PY
cat > "$work/cleanup.py" <<'PY'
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

    def __init__(self, daemon, places, pause):
        self.done, self.pause, self.seen, self.first, self.stale = threading.Event(), pause, collections.defaultdict(list), {}, 0
        self.threads = [threading.Thread(target=self.work, args=(Session(daemon, tree, f'agent-{tree.name}'), path, i)) for i, (tree, path) in enumerate(places)]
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


QUICK = .1


def stored():
    """Rows of the stopped daemon's store: {(table, repository): count}."""
    con, out = sqlite3.connect(f'file:{root}/store.sqlite?mode=ro', uri=True), {}
    for (t,) in con.execute("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name").fetchall():
        try:
            if 'repo_prefix' in [c[1] for c in con.execute(f'PRAGMA table_info("{t}")')]:
                for prefix, n in con.execute(f'SELECT repo_prefix, count(*) FROM "{t}" GROUP BY 1'):
                    out[t, prefix] = n
        except sqlite3.Error as e:
            say(f'  {t} not counted: {e}')
    for prefix, n in con.execute("SELECT substr(from_id, 1, max(0, instr(from_id, '/') - 1)), count(*) FROM edges GROUP BY 1"):
        if prefix in ('repo', 'small'):
            out['edges', prefix] = n
    con.close()
    return out


def compare(what, now, want):
    keys = sorted(now.keys() | want.keys())
    wrong = {f'{t} of {p or "none"}': (want.get((t, p), 0), now.get((t, p), 0)) for t, p in keys if want.get((t, p), 0) != now.get((t, p), 0)}
    say(f'  {what}: {len(keys)} counts compared, {len(wrong)} differ (wanted, found):', wrong)
    return wrong


def cold():
    subprocess.run(['sudo', 'sh', '-c', 'sync; echo 3 > /proc/sys/vm/drop_caches'], check=True)


class Watch:
    """Starts the daemon with an empty file cache and follows it: ready, first answer, progress of the cleanup."""

    def __init__(self, d):
        cold()
        self.d, self.rows, self.ready, self.done = d.start(), [], None, threading.Event()
        self.thread = threading.Thread(target=self.follow)
        self.thread.start()
        while True:
            s = Session(d, small, 'first')
            _, outcome, body = s.tool('search', operation='symbols', query=Agents.name(0, 0)[:-1], output={'format': 'json'})
            s.close()
            if outcome == 'ok' and f'command.go::{Agents.name(0, 0)[:-1]}' in json.dumps(body):
                break
            if clock() - d.began > 1800:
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
        steps = [(b[0] - a[0], b[1]['edges_removed'] - a[1]['edges_removed']) for a, b in zip(self.rows, self.rows[1:])]
        moving = [(s, n) for s, n in steps if n > 0]
        if moving:
            say(f'  edges removed per second while it removed edges: {sum(n for _, n in moving) / sum(s for s, _ in steps):.0f}; put off {sum(p["phase"] == "deferred" for _, p in self.rows)} of {len(self.rows)} times that the status was read')
        for e in self.d.events():
            if e.get('step') == 'orphan_prefix_purge':
                say('   ', {k: v for k, v in e.items() if k in ('msg', 'step', 'elapsed', 'elapsed_ms', 'outcome', 'error')})


root = P(sys.argv[1]).resolve() / 'run'
root.mkdir()
new, old = Daemon(root, sys.argv[2]), Daemon(root, sys.argv[3])
large, small = root / 'repo', root / 'small'
git(new, root, 'clone', '-q', '--no-hardlinks', sys.argv[4], str(large))
git(new, large, 'checkout', '-q', '--detach', sys.argv[5])
small_repository(new, sys.argv[6], small)
place = [(small, small / 'command.go')]


def untrack():
    """The documented way: with the daemon stopped, only the configuration changes."""
    r = new.run('untrack', str(large))
    say('  ', (r.stdout + r.stderr).strip()[-300:])


new.start()
track(new, small)
self_check(new, small)
say('\n== index both repositories')
track(new, large)
new.ready()
say(f'  indexed after {clock() - new.began:.0f} s;', [{k: r.get(k) for k in ('name', 'files', 'nodes', 'edges')} for r in (new.control('status') or {}).get('tracked_repos') or []])
new.stop()
whole = stored()
say('  store:', (root / 'store.sqlite').stat().st_size >> 20, 'MiB;', {f'{t} of {p}': n for (t, p), n in whole.items() if t in ('nodes', 'edges')})

say('\n== the large repository is removed; an agent edits the small one; the daemon is stopped in the middle')
untrack()
w = Watch(new)
agents, begin = Agents(new, place, QUICK), clock()
w.until(lambda p: p['edges_removed'] > whole['edges', 'repo'] // 3 or p['phase'] == 'completed')
end = clock()
agents.stop()
w.end()
agents.report(begin, end)
say(f'  the daemon stopped within {new.stop():.1f} s')
rest = stored()
say('  left in the store:', {f'{t} of {p}': n for (t, p), n in rest.items() if t in ('nodes', 'edges')})

say('\n== the next start goes on')
w = Watch(new)
agents, begin = Agents(new, place, QUICK), clock()
finished = w.until(lambda p: p['phase'] == 'completed')
end = clock()
w.end()
agents.report(begin, end)
xs = [s for (what, outcome), v in agents.seen.items() if what == 'edit' and outcome == 'ok' for t, s in v if begin <= t <= end]
new.ready(quiet=REST // 2)
say('  the same agent for a while after that:')
begin = clock()
time.sleep(15 if TRIAL else 60)
agents.report(begin, clock())
agents.stop()
say('  warnings in the log:', *new.warnings(), sep='\n    ')
new.stop()
rest = stored()
wrong = compare('after the cleanup', rest, {k: n for k, n in whole.items() if k[1] != 'repo'})
say(f'RESULT cleanup: finished {finished}, rows of the removed repository {sum(n for (t, p), n in rest.items() if p == "repo")}, '
    f'edits meanwhile p95 {percentile(xs, 95):.3f} s, longest {max(xs, default=0):.3f} s')

say('\n== the large repository is added again, removed, and added once more while its rows are being deleted')
new.start()
track(new, large)
new.ready()
new.stop()
again = stored()
compare('indexed again', again, whole)
untrack()
w = Watch(new)
w.until(lambda p: p['edges_removed'] > whole['edges', 'repo'] // 3 or p['phase'] == 'completed')
start = clock()
r = new.run('track', '--loading-wait', '90m', str(large), cwd=large)
say(f'  track ended with {r.returncode} after {clock() - start:.0f} s:', (r.stdout + r.stderr)[-400:])
new.ready()
w.end()
new.stop()
last = stored()
wrong = compare('added while the cleanup ran', last, again)
say(f'RESULT added again: nodes {last.get(("nodes", "repo"), 0)} of {again["nodes", "repo"]}, edges {last.get(("edges", "repo"), 0)} of {again["edges", "repo"]}')

say('\n== the same removal with the version before the change')
untrack()
w = Watch(old)
old.ready(quiet=REST // 2)
w.end()
say(f'RESULT before the change: first answer for the other repository after {w.answered:.1f} s')
old.stop()
compare('after the cleanup', stored(), {k: n for k, n in whole.items() if k[1] != 'repo'})
PY
python3 "$work/retry.py" "$work/retry" "$work/new" "$work/part" "$part" "$small"
a=$?
echo; echo "===== the second script"
python3 "$work/cleanup.py" "$work/cleanup" "$work/new" "$work/old" "$work/part" "$part" "$small"
b=$?
echo "RESULT trial: retries ended with $a, cleanup ended with $b"
[ $a = 0 ] && [ $b = 0 ]
