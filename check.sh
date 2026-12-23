#!/bin/bash
# Removing a large repository (this one) while a small one (zap) is being edited. "main" is the main branch that the tested
# commit contains, "new" the tested commit itself, which is the commit below this branch's own one.
# Parts 1 and 2: the large one is a folder without .git, main and new in both orders. Part 3: it is a git clone.
# Part 4: the tests of the change, then the daemon is killed in the middle of the removal and started again (folder, clone).
# Every run starts from a copy of the same index.
set -uo pipefail
new=$(git rev-parse HEAD^)
git fetch -q origin main
main=$(git merge-base "$new" origin/main)
echo "main $main new $new"
W=/mnt/untrack
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/untrack
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -h $W | tail -1; nproc; free -m | sed -n 2p
for v in main new; do
  git worktree add -q --detach "$W/src-$v" "${!v}" && (cd "$W/src-$v" && go build -o "$W/gortex-$v" ./cmd/gortex) || { echo "RESULT BAD build of $v"; exit 1; }
done
(cd "$W/src-new" && go vet ./internal/indexer ./internal/graph/store_sqlite ./cmd/gortex ./internal/daemon ./internal/mcp) && echo "RESULT ok   go vet" || echo "RESULT BAD  go vet"
if [ "$PART" = 4 ]; then
  cd "$W/src-new"
  t() { # name, package, pattern, extra flags
    local out; out=$(go test ${4:-} -count=1 -timeout 25m -v -run "$3" "$2" 2>&1); local rc=$?
    local n; n=$(grep -c '^--- PASS' <<< "$out")
    [ $rc = 0 ] && [ "$n" -gt 0 ] && echo "RESULT ok   $1: $n passed" || { echo "RESULT BAD  $1: exit $rc, $n passed"; grep -vE '^=== |^--- PASS' <<< "$out" | grep -E -A12 -- '--- FAIL|panic|Error Trace|^FAIL|\.go:[0-9]+:' | head -80; }
  }
  go list -test ./... > /dev/null && echo "RESULT ok   every package loads" || echo "RESULT BAD  packages"
  for h in 1 2; do go vet -tags "gortex_indexer_sharded gortex_indexer_shard$h" ./internal/indexer && echo "RESULT ok   go vet of indexer half $h" || echo "RESULT BAD  go vet of indexer half $h"; done
  t "indexer, untrack" ./internal/indexer 'Untrack|Forget|RepoLoad|Teardown|Drain'
  t "indexer, checklist" ./internal/indexer '^TestDeltaWriterCapabilityChecklistIsComplete$'
  t "store, drain and log" ./internal/graph/store_sqlite 'Drain|Untrack|WALReclaim|Retirement|WriteGate'
  t "command" ./cmd/gortex 'Untrack|Track|Status|Probe'
  t "tools" ./internal/mcp 'Untrack|TestClosedTools|TestContractCoreCapabilityTable'
  t "reach" ./internal/reach .
  t "daemon" ./internal/daemon .
  cd - > /dev/null
fi
rm -rf "$W"/src-*
cat > $W/untrack.py <<'PY'
import collections, json, os, pathlib, queue, re, shutil, socket, sqlite3, subprocess, sys, threading, time

P, QUIET, AFTER = pathlib.Path, 45, 420


def say(*a):
    print(*a, flush=True)


def percentile(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, len(xs) * p // 100)] if xs else float('nan')


def line(xs):
    return f'{len(xs)}, median {percentile(xs, 50):.2f} s, p95 {percentile(xs, 95):.2f} s, longest {max(xs, default=float("nan")):.2f} s'


class Session:
    """One agent: its own `gortex mcp` process, started in its repository."""

    def __init__(self, daemon, cwd):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(daemon.root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'untrack-check', 'version': '1'}}, 300)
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

    def tool(self, name, **arguments):
        """(seconds, answered well, text)"""
        start = time.perf_counter()
        m = self.rpc('tools/call', {'name': name, 'arguments': arguments, '_meta': {'cwd': self.cwd}}, 180)
        text = json.dumps(m.get('error') or m['result'])
        return time.perf_counter() - start, 'result' in m and not m['result'].get('isError'), text

    def finds(self, name):
        seconds, good, text = self.tool('search', operation='symbols', query=name, output={'format': 'json'})
        return seconds, good and f'::{name}' in text, text

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary):
        self.root, self.binary, self.store = root, binary, root / 'store.sqlite'
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        self.env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        for name in ('GOCACHE', 'GOMODCACHE', 'GOPATH'):
            self.env[name] = subprocess.run(['go', 'env', name], capture_output=True, text=True, check=True).stdout.strip()
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n[advice]\n\tdetachedHead = false\n')
        self.outfile = root / f'out-{P(binary).name}.txt'
        self.out = open(self.outfile, 'a')
        start = time.time()
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store)], cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        while self.control('status') is None:
            if time.time() - start > 900 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.2)

    def fail(self, why):
        say(f'RESULT BAD {why}', '\n'.join(self.outfile.read_text(errors='replace').split('\n')[-20:]))
        os._exit(1)

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(120)
        try:
            s.connect(str(self.root / 's'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'untrack-check'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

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

    def ready(self, limit=3600):
        start = rested = time.time()
        used, _ = self.busy()
        while time.time() - start < limit and self.p.poll() is None:
            time.sleep(3)
            before, (used, children) = used, self.busy()
            probe = self.control('probe') or {}
            if used - before > .6 or children or not (probe.get('ready') and probe.get('enriched')):
                rested = time.time()
            if time.time() - rested > QUIET:
                return rested - start
        self.fail('not ready in time')

    def ask(self, query, *args):
        c = sqlite3.connect(f'file:{self.store}?mode=ro', uri=True, timeout=30)
        try:
            return c.execute(query, args).fetchone()[0]
        finally:
            c.close()

    def rows(self, prefix):
        """Nodes the store still holds for a repository."""
        return self.ask('SELECT count(*) FROM nodes WHERE repo_prefix = ?', prefix)

    def links(self, prefix):
        return self.ask('SELECT count(*) FROM edges WHERE from_id >= ? AND from_id < ?', prefix + '/', prefix + '0')

    def prefixes(self):
        return {r.get('prefix') or r.get('name') or '' for r in (self.control('status') or {}).get('tracked_repos') or []}

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(600)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Edits(threading.Thread):
    """Renames one function of the small repository again and again, and asks until the new name is found."""

    def __init__(self, daemon, small):
        super().__init__()
        self.s, self.path, self.done, self.seen, self.first = Session(daemon, small), small / 'untrack_check.go', threading.Event(), [], collections.Counter()
        self.start()

    def run(self):
        n = 0
        while not self.done.wait(1):
            at, start = time.time(), time.perf_counter()
            seconds, good, text = self.s.tool('edit', operation='file', target={'file': str(self.path)}, match=f'func untrackCheck{n}() ', replacement=f'func untrackCheck{n + 1}() ')
            if not good and f'untrackCheck{n + 1}()' not in self.path.read_text():
                self.first['refused edit: ' + text[:300]] += 1
                self.seen.append((at, seconds, None))
                continue
            n += 1
            found = False
            while not found and time.perf_counter() - start < 600 and not (self.done.is_set() and time.perf_counter() - start > 60):
                _, found, _ = self.s.finds(f'untrackCheck{n}')
                found or time.sleep(.05)
            self.seen.append((at, seconds, time.perf_counter() - start if found else None))
        self.s.close()


class Reads(threading.Thread):
    def __init__(self, daemon, small):
        super().__init__()
        self.s, self.done, self.seen, self.bad = Session(daemon, small), threading.Event(), [], collections.Counter()
        self.start()

    def run(self):
        while not self.done.wait(.5):
            at = time.time()
            seconds, good, text = self.s.finds('SugaredLogger')
            self.seen.append((at, seconds))
            if not good:
                self.bad[text[:200]] += 1
        self.s.close()


class Watch(threading.Thread):
    """Every 0.2 s: who holds the small repository's lane, size of the log, whether the large repository is still listed."""

    def __init__(self, daemon, small, large):
        super().__init__()
        self.d, self.small, self.large, self.done = daemon, small, large, threading.Event()
        self.holds, self.wal, self.gone, self.empty, self.phases, self.slow = {}, 0, None, None, [], []
        self.start()

    def run(self):
        counted = 0
        while not self.done.wait(.2):
            start = time.time()
            st = self.d.control('status') or {}
            self.slow.append(time.time() - start)
            for lane in st.get('repository_lanes') or []:
                if lane.get('repo') == self.small:
                    for t in (lane.get('holder'), lane.get('last')):
                        if t:
                            k = t['since_unix_ms']
                            self.holds[k] = max(self.holds.get(k, (0, ''))[0], t['held_for_ms']), t['kind']
            listed = [r for r in st.get('tracked_repos') or [] if (r.get('prefix') or r.get('name')) == self.large]
            state = listed and {k: v for k, v in listed[0].items() if k.startswith('untrack')} or None
            if listed and state and (not self.phases or self.phases[-1][1].get('untrack_phase') != state.get('untrack_phase')):
                self.phases.append((start, state))
            if not listed and self.gone is None:
                self.gone = start
            try:
                self.wal = max(self.wal, os.stat(f'{self.d.store}-wal').st_size)
            except OSError:
                pass
            if self.empty is None and time.time() - counted > 5:
                counted = time.time()
                try:
                    if self.d.rows(self.large) == 0:
                        self.empty = time.time()
                except sqlite3.Error:
                    pass


part, W = sys.argv[1], P(sys.argv[2])
kinds = {'1': ['folder'], '2': ['folder'], '3': ['clone'], '4': ['folder', 'clone']}[part]
binaries = {v: str(W / f'gortex-{v}') for v in ('main', 'new')}
def prepare(kind):
    """Indexes both repositories once with the main version and keeps a copy of the result."""
    global root, large, small, saved, L, S
    root = W / f'run-{kind}'
    root.mkdir()
    large, small, saved = root / 'large', root / 'small', root / 'saved'
    subprocess.run(['git', 'clone', '-q', '--no-hardlinks', os.getcwd(), str(large)], check=True)
    if kind == 'folder':
        shutil.rmtree(large / '.git')
    subprocess.run(['git', 'clone', '-q', 'https://github.com/uber-go/zap', str(small)], check=True)
    subprocess.run(['git', 'checkout', '-q', '5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f'], cwd=small, check=True)
    (small / 'untrack_check.go').write_text('package zap\n\nfunc untrackCheck0() int { return 1 }\n')
    d = Daemon(root, binaries['main'])
    start = time.time()
    for r in (small, large):
        if subprocess.run([d.binary, 'track', '--loading-wait', '60m', str(r)], cwd=r, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out).returncode:
            d.fail('a repository could not be tracked')
    d.ready()
    st = d.control('status') or {}
    repos = st.get('tracked_repos') or []
    say(f'\n#### the large repository is a {kind}; indexed after {time.time() - start:.0f} s:', [{k: r.get(k) for k in ('name', 'prefix', 'files', 'nodes', 'edges')} for r in repos], 'store', d.store.stat().st_size >> 20, 'MiB')
    names = {P(r.get('path') or '').name: r.get('prefix') for r in repos}
    L, S = names['large'], names['small']
    say('names:', names, 'nodes and links of the large one in the store:', d.rows(L), d.links(L))
    d.stop()
    saved.mkdir()
    shutil.copytree(root / 'home', saved / 'home', symlinks=True)
    for f in root.glob('store.sqlite*'):
        shutil.copy(f, saved / f.name)


def restore():
    shutil.rmtree(root / 'home')
    shutil.copytree(saved / 'home', root / 'home', symlinks=True)
    for f in root.glob('store.sqlite*'):
        f.unlink()
    for f in saved.glob('store.sqlite*'):
        shutil.copy(f, root / f.name)
    (small / 'untrack_check.go').write_text('package zap\n\nfunc untrackCheck0() int { return 1 }\n')


def remove(version, kill=False):
    restore()
    d = Daemon(root, binaries[version])
    d.ready()
    edits, reads = Edits(d, small), Reads(d, small)
    time.sleep(20)
    watch = Watch(d, S, L)
    start = time.time()
    r = subprocess.Popen([d.binary, 'untrack', str(large), '--confirm'], cwd=large, env=d.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if kill:
        time.sleep(15)
        say(f'  killed after {time.time() - start:.0f} s; rows left: {d.rows(L)}; phases', [(round(t - start, 1), p) for t, p in watch.phases])
        for t in (edits, reads, watch):
            t.done.set()
        d.p.kill()
        d.p.wait()
        begin = time.time()
        d = Daemon(root, binaries[version])
        listed, rows = L in d.prefixes(), d.rows(L)
        say(f'  started again after {time.time() - begin:.1f} s: large repository listed {listed}, rows left {rows}')
        while rows and time.time() - begin < 1200:
            time.sleep(5)
            rows = d.rows(L)
        gone = time.time() - begin
        d.ready()
        s = Session(d, small)
        good = s.finds('SugaredLogger')[1]
        s.close()
        say(f'RESULT {"ok " if rows == 0 and good and L not in d.prefixes() else "BAD"} killed in the middle: rows gone {gone:.0f} s after the new start, listed {L in d.prefixes()}, rows {rows}, the small one answers {good}')
        d.stop()
        return
    text, code = r.communicate()[0], r.returncode
    returned = time.time() - start
    while time.time() - start < AFTER and not (watch.gone and watch.empty and time.time() - max(watch.gone, watch.empty) > 20):
        time.sleep(1)
    end = time.time()
    for t in (edits, reads, watch):
        t.done.set()
    for t in (edits, reads, watch):
        t.join()
    during = [x for x in edits.seen if x[0] >= start - 1]
    before = [x for x in edits.seen if x[0] < start - 1]
    holds = sorted(((ms, kind) for since, (ms, kind) in watch.holds.items() if since >= start * 1000 - 1000), reverse=True)
    after = lambda t: f'{t - start:.0f} s' if t else f'not within {AFTER} s'
    say(f'\n== {version}, {root.name}')
    say(f'  the command returned after {returned:.1f} s with {code}: {text.strip()[-500:]}')
    say('  phases:', [(round(t - start, 1), p) for t, p in watch.phases])
    say('  before: answer to an edit', line([x[1] for x in before]), '| found', line([x[2] for x in before if x[2]]))
    say('  during: answer to an edit', line([x[1] for x in during]), '| found', line([x[2] for x in during if x[2]]), '| never found', sum(x[2] is None for x in during), dict(edits.first.most_common(3)))
    say('  during: search', line([x[1] for x in reads.seen if x[0] >= start - 1]), '| without the symbol', dict(reads.bad.most_common(2)))
    say('  during: status', line(watch.slow))
    say('  longest holds of the small repository:', [(round(ms), kind) for ms, kind in holds[:6]])
    done = watch.gone is not None and watch.empty is not None
    say(f'RESULT {version}: command {returned:.1f} s; no longer listed after {after(watch.gone)}; rows gone after {after(watch.empty)}; longest hold of the other repository {holds[0][0] / 1000 if holds else 0:.2f} s, '
        f'of 2 s or more {sum(ms >= 2000 for ms, _ in holds)}; edit found, longest {max((x[2] for x in during if x[2]), default=float("nan")):.1f} s; log up to {watch.wal >> 20} MiB')
    d.ready()
    d.stop()
    begin = time.time()
    d = Daemon(root, binaries[version])
    took = d.ready()
    s = Session(d, small)
    good = s.finds('SugaredLogger')[1]
    s.close()
    say(f'RESULT {version}, new start: ready after {took:.0f} s; large repository listed {L in d.prefixes()}, nodes {d.rows(L)}, links {d.links(L)}; the small one answers {good}')
    d.stop()


for kind in kinds:
    prepare(kind)
    for v in {'1': ('main', 'new'), '2': ('new', 'main'), '3': ('main', 'new'), '4': ()}[part]:
        remove(v)
    if part == '4':
        remove('new', kill=True)
    with open(W / 'warnings.txt', 'a') as f:
        for log in [*root.glob('out-*.txt'), root / 'daemon.log']:
            for t in open(log, errors='replace') if log.exists() else []:
                if re.search('untrack|wal bound missed|reindex writer gate contended|panic|abandon|cleanup', t, re.I):
                    f.write(t)
    shutil.rmtree(root)
PY
python3 $W/untrack.py "$PART" "$W"; rc=$?
cat $W/warnings.txt 2>/dev/null | sed -E 's/"ts":[0-9.]+//; s/[0-9.]+(ms|s|µs)\b/T/g; s/[0-9]{3,}/N/g; s/[0-9a-f]{8}-[0-9a-f-]{27}/ID/g' | cut -c1-200 | sort | uniq -c | sort -rn | head -16
exit $rc
