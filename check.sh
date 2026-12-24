#!/bin/bash
# How long does it take to remove a large folder without git (a copy of this repository), and what does another repository
# (zap) notice of it? Measured on the commit below the tested one, which only changes what the status shows:
#   1. "gortex untrack" while the daemon runs    2. the same, cancelled after 45 s
#   3. daemon stopped, "gortex untrack", daemon started again
# Every run starts from a copy of the same index. That is part 2; part 1 runs the tests of the tested commit, also without its change.
set -uo pipefail
shown=$(git rev-parse HEAD^); base=$(git rev-parse HEAD^^)
echo "status change $shown, measured $base"
W=/mnt/removal
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/removal
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -h $W | tail -1; nproc; free -m | sed -n 2p
if [ "$PART" = 2 ]; then
git worktree add -q --detach $W/src "$base" && (cd $W/src && go build -o $W/gortex ./cmd/gortex) || { echo "RESULT BAD build"; exit 1; }
git worktree remove --force $W/src
else
git worktree add -q --detach $W/shown "$shown" && cd $W/shown || exit 1
go vet ./cmd/gortex ./internal/daemon ./internal/indexer && echo "RESULT ok   go vet" || echo "RESULT BAD  go vet"
t() { # name, package, pattern
  local out rc n
  out=$(go test -count=1 -timeout 25m -v -run "$3" "$2" 2>&1); rc=$?; n=$(grep -c '^--- PASS' <<< "$out")
  if [ $rc = 0 ] && [ "$n" -gt 0 ]; then echo "RESULT ok   $1: $n passed"; else echo "RESULT BAD  $1: exit $rc, $n passed"; grep -vE '^=== |^--- PASS' <<< "$out" | grep -E -A12 -- '--- FAIL|panic|Error Trace|^FAIL|\.go:[0-9]+:' | head -80; fi
}
fails() { # name, test: has to fail now, by its own check and not by a build error
  local out; out=$(go test -count=1 -timeout 10m -v -run "^$2\$" ./cmd/gortex 2>&1)
  if grep -q -- "^--- FAIL: $2" <<< "$out"; then echo "RESULT ok   without $1, $2 fails"; else echo "RESULT BAD  without $1, $2 doesn't fail"; tail -20 <<< "$out"; fi
  grep -m6 -E '_test\.go:[0-9]+|Error:|expected|actual|does not contain' <<< "$out"
  git checkout -q -- .
}
t "command and status" ./cmd/gortex 'Untrack|Status|Label|Repos|Inventory|Warmup'
t "removal" ./internal/indexer 'Admission|RepositoryCleanup|Untrack'
t "protocol" ./internal/daemon 'Status|Budget|Lifetime|LaunchRequest'
sed -i '/resp.TrackedRepos\[i\].Removing = removing/s/= removing.*/= len(removing) < 0/' cmd/gortex/daemon_controller.go
git diff --stat | tail -1; fails "the status field" TestWarmupSkipsHeldUntrackAndLeavesNoLoadRecord
git checkout -q HEAD^ -- cmd/gortex/track.go; git reset -q
git diff --stat | tail -1; fails "the sentence" TestUntrackReportsAPendingCleanup
exit 0
fi
cat > $W/removal.py <<'PY'
import collections, json, os, pathlib, queue, re, shutil, signal, socket, sqlite3, subprocess, sys, threading, time

P, QUIET = pathlib.Path, 45
W = P(sys.argv[1])
BINARY, NORMAL = str(W / 'gortex'), 256 << 20
root = W / 'run'
large, small, saved = root / 'large', root / 'small', root / 'saved'
L, S = 'large', 'small'
FILES = {
    'removal_check.go': 'package zap\n\nfunc removalCheck0() int { return removalTarget() }\n\nfunc removalStable() int { return 2 }\n',
    'removal_target.go': 'package zap\n\nfunc removalTarget() int { return 1 }\n',
    'removal_user.go': 'package zap\n\nfunc removalUser() int { return removalStable() }\n',
}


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
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'removal-check', 'version': '1'}}, 300)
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

    def callers(self, file, name):
        return self.tool('relations', operation='callers', target={'symbol': f'{S}/{file}::{name}'}, output={'format': 'json'})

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
            for m in ({'version': 1, 'mode': 'control', 'client': 'removal-check'}, {'kind': kind}):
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


class Worker(threading.Thread):
    def __init__(self, daemon, pause):
        super().__init__()
        self.d, self.pause, self.done = daemon, pause, threading.Event()
        self.s = Session(daemon, small)
        self.setup()
        self.start()

    def run(self):
        while not self.done.wait(self.pause):
            self.step()
        self.s.close()


class Edits(Worker):
    """Renames one function of the small repository again and again, and asks until the new name is found."""

    def setup(self):
        self.n, self.seen, self.bad, self.path = 0, [], collections.Counter(), small / 'removal_check.go'

    def step(self):
        at, start = time.time(), time.perf_counter()
        seconds, good, text = self.s.tool('edit', operation='file', target={'file': str(self.path)}, match=f'func removalCheck{self.n}() ', replacement=f'func removalCheck{self.n + 1}() ')
        if not good:
            self.bad['refused edit: ' + text[:300]] += 1
            if f'removalCheck{self.n + 1}()' not in self.path.read_text():
                self.seen.append((at, seconds, None, None))
                return
        self.n += 1
        found = False
        while not found and time.perf_counter() - start < 60:
            _, found, _ = self.s.finds(f'removalCheck{self.n}')
            found or time.sleep(.05)
        self.seen.append((at, seconds, time.perf_counter() - start if found else None, self.n))


class Reads(Worker):
    def setup(self):
        self.seen, self.bad = [], collections.Counter()

    def step(self):
        at = time.time()
        seconds, good, text = self.s.finds('SugaredLogger')
        self.seen.append((at, seconds))
        if not good:
            self.bad[text[:200]] += 1


class Callers(Worker):
    """Asks who calls removalTarget (the edited function does, under its newest name) and removalStable (defined in the edited file)."""

    def setup(self):
        self.names, self.stable, self.seconds, self.first = [], [], [], {}

    def step(self):
        at = time.time()
        seconds, good, text = self.s.callers('removal_target.go', 'removalTarget')
        names = [int(x) for x in re.findall(r'removalCheck(\d+)', text)] if good else []
        self.names.append((time.time(), max(names, default=None)))
        self.first.setdefault('ok' if names else 'none', text[:700])
        self.seconds.append((at, seconds))
        at = time.time()
        seconds, good, text = self.s.callers('removal_check.go', 'removalStable')
        self.stable.append((time.time(), good and 'removalUser' in text))
        if not (good and 'removalUser' in text):
            self.first.setdefault('stable missing', text[:700])
        self.seconds.append((at, seconds))

    def lag(self, at, n):
        """Seconds from an edit until an answer names its function or a later one."""
        return next((t - at for t, name in self.names if t >= at and name is not None and name >= n), None)


class Watch(threading.Thread):
    """Every 0.2 s: who holds the small repository's lane and the size of the log; every 5 s the rows of the large one."""

    def __init__(self, daemon):
        super().__init__()
        self.d, self.done, self.holds, self.wal, self.gone, self.empty, self.slow, self.held = daemon, threading.Event(), {}, [], None, None, [], 0
        self.start()

    def run(self):
        counted = 0
        while not self.done.wait(.2):
            start = time.time()
            st = self.d.control('status') or {}
            self.slow.append(time.time() - start)
            for lane in st.get('repository_lanes') or []:
                if lane.get('repo') == S:
                    self.held = (lane.get('holder') or {}).get('held_for_ms', 0)
                    for t in (lane.get('holder'), lane.get('last')):
                        if t:
                            k = t['since_unix_ms']
                            self.holds[k] = max(self.holds.get(k, (0, ''))[0], t['held_for_ms']), t['kind']
            if st and not any((r.get('prefix') or r.get('name')) == L for r in st.get('tracked_repos') or []) and self.gone is None:
                self.gone = start
            try:
                self.wal.append((time.time(), os.stat(f'{self.d.store}-wal').st_size))
            except OSError:
                pass
            if self.empty is None and time.time() - counted > 5:
                counted = time.time()
                try:
                    if self.d.rows(L) == 0:
                        self.empty = time.time()
                except sqlite3.Error:
                    pass


def write_files():
    for name, text in FILES.items():
        (small / name).write_text(text)


def prepare():
    """Indexes both repositories once and keeps a copy of the result."""
    global rows0, links0, env
    root.mkdir()
    subprocess.run(['git', 'clone', '-q', '--no-hardlinks', os.getcwd(), str(large)], check=True)
    shutil.rmtree(large / '.git')
    subprocess.run(['git', 'clone', '-q', 'https://github.com/uber-go/zap', str(small)], check=True)
    subprocess.run(['git', 'checkout', '-q', '5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f'], cwd=small, check=True)
    write_files()
    d = Daemon(root, BINARY)
    start = time.time()
    for r in (small, large):
        if subprocess.run([d.binary, 'track', '--loading-wait', '60m', str(r)], cwd=r, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out).returncode:
            d.fail('a repository could not be tracked')
    d.ready()
    rows0, links0, env = d.rows(L), d.links(L), d.env
    say(f'\n#### indexed after {time.time() - start:.0f} s; listed {sorted(d.prefixes())}; store {d.store.stat().st_size >> 20} MiB; the large one has {rows0} symbols and {links0} links; the small one {d.rows(S)} and {d.links(S)}')
    if d.prefixes() != {L, S} or not rows0:
        d.fail('the repositories have other names here')
    s = Session(d, small)
    for file, name, caller in (('removal_target.go', 'removalTarget', 'removalCheck0'), ('removal_check.go', 'removalStable', 'removalUser')):
        text = s.callers(file, name)[2]
        say(f'callers of {name}:', text[:700])
        if caller not in text:
            d.fail(f'{caller} is not among the callers of {name}')
    s.close()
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
    write_files()


def started(text):
    """Starts the daemon: seconds until the control socket answers, until ready, until the small repository answers, until the large one's rows are gone."""
    begin = time.time()
    d = Daemon(root, BINARY)
    at = {'socket': time.time() - begin}
    answered = {}

    def ask():
        while time.time() - begin < 1200 and 'answer' not in answered:
            try:
                s = Session(d, small)
                while time.time() - begin < 1200 and 'answer' not in answered:
                    if s.finds('SugaredLogger')[1]:
                        answered['answer'] = time.time() - begin
                    else:
                        time.sleep(.2)
                s.close()
            except OSError:
                time.sleep(1)

    asking = threading.Thread(target=ask)
    asking.start()
    top = 0
    while time.time() - begin < 1200 and not ('ready' in at and 'gone' in at and answered):
        if 'ready' not in at and (d.control('probe') or {}).get('ready'):
            at['ready'] = time.time() - begin
        if 'gone' not in at:
            try:
                if d.rows(L) == 0:
                    at['gone'] = time.time() - begin
            except sqlite3.Error:
                pass
            if text == 'normal' and 'ready' in at:
                at['gone'] = None
        try:
            top = max(top, os.stat(f'{d.store}-wal').st_size)
        except OSError:
            pass
        time.sleep(.1)
    asking.join()
    at.update(answered)
    say(f'RESULT {text} start, seconds after it:', {k: v and round(v, 1) for k, v in at.items()}, f'; log up to {top >> 20} MiB; load {os.getloadavg()[0]:.1f}')
    return d, at


def untrack(d):
    return subprocess.Popen([BINARY, 'untrack', str(large), '--confirm'], cwd=large, env=d.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def remove(cancel):
    restore()
    d, _ = started('normal')
    d.ready()
    workers = edits, reads, callers = Edits(d, .5), Reads(d, .5), Callers(d, .1)
    watch = Watch(d)
    time.sleep(60)
    start = time.time()
    r = untrack(d)
    code = None
    if cancel:
        time.sleep(45)
        code, held = r.poll(), watch.held
        r.send_signal(signal.SIGINT)
        cancelled = time.time()
        text = r.communicate()[0]
        while time.time() - cancelled < 300 and watch.held > 2000:
            time.sleep(.2)
        end = time.time()
        time.sleep(60)
    else:
        try:
            text = r.communicate(timeout=1000)[0]
        except subprocess.TimeoutExpired:
            r.kill()
            text = r.communicate()[0]
        end = time.time()
    returned = end - start
    # The log counts as normal again once it has stayed at or below 256 MiB (or its size before) for a minute.
    limit = max([NORMAL] + [x for t, x in watch.wal if t < start])
    above = lambda: max([t for t, x in watch.wal if t >= start and x > limit], default=start)
    while time.time() - end < 660 and time.time() - max(above(), end) < 60:
        time.sleep(1)
    stop = time.time()
    for t in (*workers, watch):
        t.done.set()
    for t in (*workers, watch):
        t.join()
    calm = max(0, above() - end) if stop - above() >= 59 else None
    top = max(x for t, x in watch.wal if t >= start)
    say(f'\n== {"cancelled after 45 s" if cancel else "removed while the daemon runs"}; load {os.getloadavg()[0]:.1f}')
    say(f'  exit code {r.returncode}, output: {text.strip()[-600:]}')
    parts = {'before': (0, start), 'during': (start, end), 'after': (end, stop)}
    worst = {}
    for name, (a, b) in parts.items():
        e = [x for x in edits.seen if a <= x[0] < b]
        lags = [(x[0], callers.lag(x[0], x[3])) for x in e if x[3]]
        known = [x for _, x in lags if x is not None]
        worst[name] = (max([x[1] for x in e], default=float('nan')), max([x[2] if x[2] else 999 for x in e], default=float('nan')), max(known, default=float('nan')))
        say(f'  {name}: answer to an edit', line([x[1] for x in e]), '| found', line([x[2] for x in e if x[2]]), '| never found', sum(x[2] is None for x in e))
        say(f'  {name}: new caller shown after', line(known), '| never shown', len(lags) - len(known), '| answers', line([x[1] for x in callers.seconds if a <= x[0] < b]),
            '| without any caller', sum(n is None for t, n in callers.names if a <= t < b), 'of', sum(a <= t < b for t, _ in callers.names),
            '| known caller missing', sum(not ok for t, ok in callers.stable if a <= t < b), 'of', sum(a <= t < b for t, _ in callers.stable))
        say(f'  {name}: search', line([x[1] for x in reads.seen if a <= x[0] < b]))
        if name == 'during':
            say('    new caller by time of the edit (s after the start: s until shown):', [(round(t - start), x and round(x, 1)) for t, x in lags][::max(1, len(lags) // 25)])
    say('  refused edits', dict(edits.bad.most_common(3)), '| searches without the symbol', dict(reads.bad.most_common(2)))
    say('  callers, first answers:', json.dumps(callers.first)[:2400])
    holds = sorted(((ms, kind) for since, (ms, kind) in watch.holds.items() if since >= start * 1000 - 1000), reverse=True)
    say('  longest holds of the small repository:', [(round(ms), kind) for ms, kind in holds[:6]], '| status', line(watch.slow))
    marks = [(t, x >> 20) for t, x in watch.wal if t >= start - 10]
    say('  log in MiB, every 10 s from the start of the command:', [x for i, (t, x) in enumerate(marks) if i == 0 or int((t - start) // 10) != int((marks[i - 1][0] - start) // 10)])
    rows, links = d.rows(L), d.links(L)
    hold = holds[0][0] / 1000 if holds else 0
    shown = f'longest hold of the small repository {hold:.1f} s; during it an edit was answered in {worst["during"][0]:.2f} s and found in {worst["during"][1]:.2f} s at most; a new caller shown in {worst["during"][2]:.1f} s at most (before {worst["before"][2]:.1f} s); log up to {top >> 20} MiB, normal again (<= {limit >> 20} MiB) {"not within the time" if calm is None else f"{calm:.0f} s"} after the command'
    if cancel:
        s = Session(d, large)
        good = s.finds('NewCheckoutLifecycle')[1]
        s.close()
        whole = rows == rows0 and links == links0 and L in d.prefixes() and good
        on = [x for x in edits.seen if x[0] >= end]
        fine = code is None and held > 10000 and whole and on and all(x[2] for x in on)
        say(f'RESULT {"ok " if fine else "BAD"} cancelled: it had been holding the small repository for {held / 1000:.0f} s, released {returned - 45:.1f} s after the cancel; symbols {rows} of {rows0}, links {links} of {links0}, still listed {L in d.prefixes()}, still searchable {good}; {len(on)} edits afterwards, all found {all(x[2] for x in on)}; {shown}')
    else:
        done = r.returncode == 0 and rows == 0 and links == 0 and L not in d.prefixes()
        rule = {'removed within 5 minutes': done and returned <= 300, 'edits answered and found within 1 s': max(worst['during'][:2]) <= 1,
                'log at most 6 GiB': top <= 6 << 30, 'log normal within 10 minutes': calm is not None and calm <= 600}
        say(f'RESULT {"ok " if all(rule.values()) else "BAD"} removed while the daemon runs: finished {done} after {returned:.0f} s; {shown}')
        say('RESULT rule', rule)
    d.ready()
    d.stop()


def remove_offline():
    restore()
    r = subprocess.run([BINARY, 'untrack', str(large)], cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    say('\n== daemon stopped, untrack, start\n  exit code', r.returncode, (r.stdout + r.stderr).strip()[-600:])
    d, at = started('after the removal from the configuration, the')
    s = Session(d, small)
    say(f'RESULT {"ok " if d.rows(L) == 0 and d.links(L) == 0 and L not in d.prefixes() and s.finds("removalCheck0")[1] else "BAD"} removed while the daemon was stopped: rows {d.rows(L)}, links {d.links(L)}, listed {L in d.prefixes()}, the small one answers')
    s.close()
    d.ready()
    d.stop()


prepare()
for step in (lambda: remove(False), lambda: remove(True), remove_offline):
    step()
PY
python3 $W/removal.py $W; rc=$?
grep -hiE 'untrack|wal bound|panic|purge|abandon' $W/run/out-*.txt $W/run/daemon.log 2>/dev/null | sed -E 's/"ts":[0-9.]+//; s/[0-9.]+(ms|s|µs)\b/T/g; s/[0-9]{3,}/N/g; s/[0-9a-f]{8}-[0-9a-f-]{27}/ID/g' | cut -c1-260 | sort | uniq -c | sort -rn | head -20
exit $rc
