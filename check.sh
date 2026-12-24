#!/bin/bash
# A linked worktree of a large TypeScript project (the source of VS Code, two releases): which writers interrupt the copy
# of the common base, and what a different order would change.
# Part 1: v0.64.14. Part 2: the commit below this branch's own one. Part 3: the same with two trial changes: the base is
# asked for once the worktree's own layer is stored, and the record of a checkout's last use does not wait for the writer.
# All three print the callers that queue for the writer while the copy runs.
set -uo pipefail
new=$(git rev-parse HEAD^)
v=$new; [ "$PART" = 1 ] && v=v0.64.14
W=/mnt/big
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/big
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -h $W | tail -1; nproc; free -m | sed -n 2p
git worktree add -q --detach "$W/src" "$v" || exit 1
cat > "$W/src/internal/graph/store_sqlite/writer_names.go" <<'GO'
package store_sqlite

import (
	"fmt"
	"os"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var (
	namesCopying atomic.Bool
	namesMu      sync.Mutex
	namesSeen    = map[string]int{}
	namesSince   = time.Now()
)

func writerName(deep int) string {
	pc := make([]uintptr, 40)
	frames := runtime.CallersFrames(pc[:runtime.Callers(4, pc)])
	var out []string
	for {
		f, more := frames.Next()
		name := f.Function[strings.LastIndex(f.Function, "/")+1:]
		if !strings.HasPrefix(name, "runtime.") && !strings.Contains(name, "sqliteWriteGate") {
			out = append(out, name)
		}
		if !more || len(out) >= deep {
			return strings.Join(out, " < ")
		}
	}
}

func namesLine(kind, text string) {
	fmt.Fprintf(os.Stderr, "{\"ts\":%.3f,\"msg\":\"%s\",\"text\":%q}\n", float64(time.Now().UnixMilli())/1000, kind, text)
}

func namesCount(foreground bool) {
	name := writerName(3)
	if !foreground {
		name = "log reset: " + name
	}
	namesMu.Lock()
	namesSeen[name]++
	namesMu.Unlock()
}

func namesQueued(foreground bool) {
	if foreground && namesCopying.Load() {
		namesLine("WRITER queued behind the copy", writerName(12))
	}
}

func namesReport(why string) {
	namesMu.Lock()
	seen, since := namesSeen, namesSince
	namesSeen, namesSince = map[string]int{}, time.Now()
	namesMu.Unlock()
	keys := make([]string, 0, len(seen))
	for k := range seen {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool { return seen[keys[i]] > seen[keys[j]] })
	var b strings.Builder
	for i, k := range keys {
		if i == 12 {
			fmt.Fprintf(&b, " | %d other callers", len(keys)-i)
			break
		}
		fmt.Fprintf(&b, " | %dx %s", seen[k], k)
	}
	namesLine("WRITERS "+why, fmt.Sprintf("in %.1f s%s", time.Since(since).Seconds(), b.String()))
}

func namesCopy() func() {
	namesReport("before this copy")
	namesCopying.Store(true)
	started := time.Now()
	return func() {
		namesCopying.Store(false)
		namesReport(fmt.Sprintf("during this copy of %.1f s", time.Since(started).Seconds()))
	}
}
GO
python3 - "$W/src" "$PART" <<'PY' || { echo "RESULT BAD the reporting code does not fit"; exit 1; }
import pathlib, sys
root, part = pathlib.Path(sys.argv[1]), sys.argv[2]


def change(name, *pairs):
    f = root / name
    s = f.read_text()
    for old, new in pairs:
        assert s.count(old) == 1, (name, old, s.count(old))
        s = s.replace(old, new)
    f.write_text(s)


change('internal/graph/store_sqlite/write_gate.go',
       ('\twaiters.Add(1)\n\tdefer waiters.Add(-1)\n', '\tnamesQueued(foreground)\n\twaiters.Add(1)\n\tdefer waiters.Add(-1)\n'),
       ('func (g *sqliteWriteGate) lockContext(ctx context.Context, foreground bool) error {\n\tg.init()\n',
        'func (g *sqliteWriteGate) lockContext(ctx context.Context, foreground bool) error {\n\tg.init()\n\tnamesCount(foreground)\n'))
change('internal/graph/store_sqlite/initial_copy_yield.go',
       ('\tdefer s.writeMu.Unlock()\n\tstep, cancel := context.WithCancelCause(ctx)\n',
        '\tdefer s.writeMu.Unlock()\n\tdefer namesCopy()()\n\tstep, cancel := context.WithCancelCause(ctx)\n'))
if part == '3':
    change('internal/indexer/checkout_coordinator.go',
           ('\t\tc.demandCommittedBase()\n', '\t\tbaseOwedByTrial.Store(c, true)\n'),
           ('func (c *CheckoutCoordinator) reconcile(ctx context.Context) CheckoutCycle {\n',
            'var baseOwedByTrial sync.Map\n\nfunc (c *CheckoutCoordinator) reconcile(ctx context.Context) CheckoutCycle {\n'
            '\tdefer func() {\n\t\tif _, owed := baseOwedByTrial.LoadAndDelete(c); owed {\n\t\t\tc.demandCommittedBase()\n\t\t}\n\t}()\n'))
    change('internal/graph/store_sqlite/catalog_checkout_use.go',
           ('\tids := make([]string, 0, len(uses))\n',
            '\tif c.store.writeMu.held() {\n\t\treturn 0, fmt.Errorf("the writer is busy")\n\t}\n\tids := make([]string, 0, len(uses))\n'))
PY
(cd "$W/src" && git diff --stat && go vet ./internal/graph/store_sqlite ./internal/indexer && go build -o "$W/gortex" ./cmd/gortex) || { echo "RESULT BAD build of $v"; exit 1; }
rm -rf "$W/src"; git worktree prune; go clean -cache
cat > $W/big.py <<'PY'
import json, os, pathlib, queue, socket, subprocess, sys, threading, time

P, QUIET = pathlib.Path, 45
NEWER, OLDER = '1.96.0', '1.93.0'


def say(*a):
    print(*a, flush=True)


class Session:
    """One agent: its own `gortex mcp` process, started in its checkout."""

    def __init__(self, daemon, cwd):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(daemon.root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'big-check', 'version': '1'}}, 300)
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
                return {'error': {'message': f'no answer in {limit} s'}}
            if m['id'] == self.n:
                return m

    def finds(self, name):
        m = self.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': name, 'output': {'format': 'json'}}, '_meta': {'cwd': self.cwd}}, 90)
        return 'result' in m and not m['result'].get('isError') and name in json.dumps(m['result'])

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary, name):
        self.root, self.binary, self.name = root, binary, name
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        self.env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n[advice]\n\tdetachedHead = false\n')
        self.store, self.out = root / 'store.sqlite', open(root / f'{name}.txt', 'a')
        self.log, self.rss, self.calls = 0, 0, []
        start = time.time()
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store)], cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        threading.Thread(target=self.watch, daemon=True).start()
        while self.control('status') is None:
            if time.time() - start > 3600 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.2)
        self.answers = time.time() - start

    def fail(self, why):
        say(f'RESULT BAD {self.name}: {why}', '\n'.join((self.root / f'{self.name}.txt').read_text(errors='replace').split('\n')[-15:]))
        os._exit(1)

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(120)
        try:
            s.connect(str(self.root / 's'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'big-check'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def watch(self):
        """Once a second: size of the log, memory. Every fifth time: how long `status` takes."""
        i = 0
        while self.p.poll() is None:
            try:
                self.log = max(self.log, os.stat(f'{self.store}-wal').st_size)
            except OSError:
                pass
            try:
                self.rss = max(self.rss, int(next(x for x in open(f'/proc/{self.p.pid}/status') if x.startswith('VmRSS')).split()[1]) >> 10)
            except (OSError, StopIteration):
                pass
            i += 1
            if i % 5 == 0:
                threading.Thread(target=self.ask, daemon=True).start()
            time.sleep(1)

    def ask(self):
        start = time.perf_counter()
        answered = self.control('status') is not None
        self.calls.append((time.perf_counter() - start, answered))

    def written(self):
        try:
            return int(next(x for x in open(f'/proc/{self.p.pid}/io') if x.startswith('write_bytes')).split()[1])
        except (OSError, StopIteration):
            return 0

    def busy(self):
        pid, ticks, children = self.p.pid, 0, False
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = open(f'/proc/{x}/stat').read().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(x) == pid:
                ticks = int(f[11]) + int(f[12])
            children = children or (int(f[1]) == pid and f[0] != 'Z')
        return ticks / os.sysconf('SC_CLK_TCK'), children

    def begin(self):
        self.log, self.rss, self.calls, self.w0, self.t0 = 0, 0, [], self.written(), time.time()

    def end(self, what, limit=3600):
        """Waits until everything is indexed and the daemon has rested for a while, then prints one line."""
        rested = time.time()
        used, _ = self.busy()
        late = True
        while time.time() - self.t0 < limit and self.p.poll() is None:
            time.sleep(3)
            before, (used, children) = used, self.busy()
            probe = self.control('probe') or {}
            if used - before > .6 or children or not (probe.get('ready') and probe.get('enriched')):
                rested = time.time()
            if time.time() - rested > QUIET:
                late = False
                break
        calls = sorted(s for s, _ in self.calls)
        text = f'ready after {rested - self.t0:.0f} s' if not late else f'NOT READY after {limit} s'
        say(f'RESULT {self.name}, {what}: {text}; log up to {self.log >> 20} MiB; memory up to {self.rss} MiB; written {(self.written() - self.w0) / 2**30:.1f} GiB; '
            f'store {self.store.stat().st_size >> 20} MiB; status {len(calls)} calls, median {calls[len(calls) // 2] if calls else 0:.3f} s, longest {calls[-1] if calls else 0:.3f} s, '
            f'{sum(not a for _, a in self.calls)} without answer')
        if self.p.poll() is not None:
            self.fail('the daemon ended')

    def git(self, cwd, *a):
        subprocess.run(['git', *a], cwd=cwd, env=self.env, check=True, capture_output=True)

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(600)
        except subprocess.TimeoutExpired:
            self.p.kill()


part, W = sys.argv[1], P(sys.argv[2])
root, repo = W / 'run', W / 'run' / 'vscode'
root.mkdir()
name = {'1': 'v0.64.14', '2': 'new version', '3': 'new version with the trial changes'}[part]
d = Daemon(root, str(W / 'gortex'), 'daemon')
repo.mkdir()
d.git(repo, 'init', '-q')
d.git(repo, 'remote', 'add', 'origin', 'https://github.com/microsoft/vscode')
for t in (NEWER, OLDER):
    d.git(repo, 'fetch', '-q', '--depth', '1', 'origin', f'refs/tags/{t}:refs/tags/{t}')
d.git(repo, 'checkout', '-q', '-b', 'main', NEWER)
d.begin()
r = subprocess.run([d.binary, 'track', '--loading-wait', '90m', str(repo)], cwd=repo, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out)
if r.returncode:
    d.fail('the repository could not be tracked')
d.end(f'{name}, first index')


def events(since):
    rows, seen = [], set()
    for f in (root / 'daemon.txt', root / 'daemon.log'):
        if not f.exists():
            continue
        for line in open(f, errors='replace'):
            if line in seen or not line.startswith('{'):
                continue
            seen.add(line)
            try:
                j = json.loads(line)
            except ValueError:
                continue
            if isinstance(j.get('ts'), (int, float)) and j['ts'] >= since:
                rows.append(j)
    return sorted(rows, key=lambda j: j['ts'])


KEEP = ('WRITER', 'initial committed base copy', 'claimed dedicated base', 'indexer: full index started', 'indexer: drain start', 'indexer: parse subphases',
        'checkout coordinator: commit layer', 'checkout coordinator: dirty slot plan', 'indexer: sparse generation closure', 'daemon: committed base published', 'graph view: route prewarmed')
limit = 2700 if part == '3' else 660
d.begin()
since = d.t0
tree = root / 'tree'
d.git(repo, 'worktree', 'add', '-q', '--detach', str(tree), OLDER)
s = Session(d, tree)
answered = published = None
while time.time() - since < limit:
    ok = s.finds('CodeEditorWidget')
    if ok and answered is None:
        answered = time.time() - since
        say(f'  the worktree answered after {answered:.0f} s')
    published = next((j['ts'] - since for j in events(since) if j.get('msg') == 'daemon: committed base published'), None)
    if answered and published:
        break
    time.sleep(20 if ok else 2)
for j in events(since):
    m = j.get('msg', '')
    if m.startswith(KEEP):
        rest = ' '.join(f'{k}={str(x)[:900 if k == "text" else 90]}' for k, x in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'repo', 'graph', 'checkout'))
        say(f'{j["ts"] - since:8.1f}  {m}  {rest[:1500]}')
text = lambda x: 'not yet' if x is None else f'{x:.0f} s'
say(f'RESULT {name}: stopped after {time.time() - since:.0f} s; worktree answers after: {text(answered)}; base published after: {text(published)}; '
    f'written {(d.written() - d.w0) / 2**30:.1f} GiB; log up to {d.log >> 20} MiB; memory up to {d.rss} MiB')
s.close()
d.stop()
PY
python3 $W/big.py "$PART" "$W"
