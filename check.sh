#!/bin/bash
# A large TypeScript project (the source of VS Code, two releases), v0.64.14 against the commit below this branch's own one.
# Part 1: v0.64.14. Part 2: the new version. Each: first index, a linked worktree on the older release, then the main
# checkout switches to the older release. Every two seconds one agent in that checkout searches for a class that only the
# older release has, one that only the newer one has, and one that both have; every change of the answers is printed.
set -uo pipefail
PART=2 # only the new version; the released one was measured before
new=$(git rev-parse HEAD^)
W=/mnt/big
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/big
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -h $W | tail -1; nproc; free -m | sed -n 2p
for v in v0.64.14 "$new"; do
  [ "$PART" = 1 ] && [ $v != v0.64.14 ] && continue
  [ "$PART" = 2 ] && [ $v = v0.64.14 ] && continue
  git worktree add -q --detach "$W/src-$v" "$v" && (cd "$W/src-$v" && go build -o "$W/gortex-$v" ./cmd/gortex) || { echo "RESULT BAD build of $v"; exit 1; }
done
rm -rf "$W"/src-*; go clean -cache
cat > $W/big.py <<'PY'
import base64, gzip, json, os, pathlib, queue, re, socket, subprocess, sys, threading, time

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
        """'yes', 'no', or the text of a refusal."""
        m = self.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': name, 'output': {'format': 'json'}}, '_meta': {'cwd': self.cwd}}, 90)
        if 'result' in m and not m['result'].get('isError'):
            texts = [c.get('text', '') for c in m['result'].get('content') or []]
            hits = [t for t in texts if re.search(r'::' + name + r'\b', t)]
            return 'yes' if hits else 'no'
        text = json.dumps(m.get('error') or m['result'].get('content'))
        return 'refused: ' + re.sub(r'[0-9]+(\.[0-9]+)?', 'N', text)[:260]

    def follow(self, d, names, right, limit):
        """Asks for the three names until all answers have been right for 30 s; prints every change."""
        last, since, first_any = None, None, None
        while time.time() - d.t0 < limit:
            asked = time.time() - d.t0
            now = tuple(self.finds(n) for n in names)
            took = time.time() - d.t0 - asked
            if now != last:
                say(f'  {asked:7.1f} s (took {took:.2f} s) only older: {now[0]} | only newer: {now[1]} | both: {now[2]}')
                last = now
            if now[2] == 'yes' and first_any is None:
                first_any = asked
            since = (since or asked) if now == right else None
            if since is not None and asked - since > 30:
                break
            time.sleep(2)
        shown = lambda x: 'never' if x is None else f'{x:.0f} s'
        say(f'RESULT {d.name}, {self.cwd.rsplit("/", 1)[-1]}: first hit for the class both releases have after {shown(first_any)}; all three answers right from {shown(since)} on')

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


part, W, new = sys.argv[1], P(sys.argv[2]), sys.argv[3]
root, repo = W / 'run', W / 'run' / 'vscode'
root.mkdir()
old = str(W / 'gortex-v0.64.14')
binary, name = (str(W / f'gortex-{new}'), 'new version') if part == '2' else (old, 'v0.64.14')
d = Daemon(root, binary, name)
repo.mkdir()
d.git(repo, 'init', '-q')
d.git(repo, 'remote', 'add', 'origin', 'https://github.com/microsoft/vscode')
for t in (NEWER, OLDER):
    d.git(repo, 'fetch', '-q', '--depth', '1', 'origin', f'refs/tags/{t}:refs/tags/{t}')
d.git(repo, 'checkout', '-q', '-b', 'main', NEWER)
count = lambda *a: len(subprocess.run(['git', *a], cwd=repo, env=d.env, capture_output=True, text=True).stdout.split('\n')) - 1
say(f'{count("ls-files")} files, {count("ls-files", "*.ts")} of them TypeScript; {count("diff", "--name-only", NEWER, OLDER)} differ between the two releases')


def classes(tag):
    out = subprocess.run(['git', 'grep', '-hoE', '^export class [A-Z][A-Za-z0-9]{11,}', tag, '--', 'src/vs/*.ts'], cwd=repo, env=d.env, capture_output=True, text=True).stdout
    return {x.split()[2] for x in out.split('\n') if x}


a, b = classes(OLDER), classes(NEWER)
text = {t: subprocess.run(['git', 'grep', '-hoE', r'\b[A-Z][A-Za-z0-9]{11,}\b', t, '--', '*.ts', '*.js', '*.tsx'], cwd=repo, env=d.env, capture_output=True, text=True).stdout for t in (OLDER, NEWER)}
words = {t: set(x.split('\n')) for t, x in text.items()}
del text
names = (sorted(x for x in a - b if x not in words[NEWER])[0], sorted(x for x in b - a if x not in words[OLDER])[0], 'CodeEditorWidget')
say('classes asked for: only older, only newer, both:', names)
d.begin()
r = subprocess.run([binary, 'track', '--loading-wait', '90m', str(repo)], cwd=repo, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out)
if r.returncode:
    d.fail('the repository could not be tracked')
d.end('first index')
say('  ', [{k: r.get(k) for k in ('files', 'nodes', 'edges')} for r in (d.control('status') or {}).get('tracked_repos') or []])
main = Session(d, repo)
before = [main.finds(n) for n in names]
say('  before, main checkout:', before)
if before != ['no', 'yes', 'yes']:
    m = main.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': names[2], 'output': {'format': 'json'}}, '_meta': {'cwd': main.cwd}}, 90)
    d.fail('the search does not answer as expected before anything changed: ' + json.dumps(m)[:1500])
d.begin()
marks = [('worktree', time.time())]
tree = root / 'tree'
d.git(repo, 'worktree', 'add', '-q', '--detach', str(tree), OLDER)
s = Session(d, tree)
s.follow(d, names, ('yes', 'no', 'yes'), 3000)
d.end('linked worktree on the older release')
say('  main checkout meanwhile:', [main.finds(n) for n in names])
d.begin()
marks.append(('switch', time.time()))
d.git(repo, 'checkout', '-q', '-b', 'older', OLDER)
main.follow(d, names, ('yes', 'no', 'yes'), 3000)
d.end('main checkout switched to the older release')
marks.append(('end', time.time()))
s.close()
main.close()
d.stop()
lines = []
for f in sorted(root.glob('*.txt')) + [root / 'daemon.log']:
    if f.exists():
        lines += open(f, errors='replace').read().split('\n')
data = json.dumps({'marks': marks}) + '\n' + '\n'.join(lines)
packed = base64.b64encode(gzip.compress(data.encode(), 9)).decode()
say('PACKED', len(data), len(packed))
for i in range(0, len(packed), 4000):
    say('GZ', packed[i:i + 4000])
say('PACKED end')
PY
python3 $W/big.py "$PART" "$W" "$new"; rc=$?
grep -iE 'wal bound missed|reindex writer gate contended|warmup resolve failed|panic|control request exceeded' $W/run/*.txt $W/run/daemon.log 2>/dev/null | sed -E 's/^[^:]*://; s/[0-9]{4}.[0-9]{2}.[0-9]{2}[T ][0-9:.]+Z?//; s/[0-9.]+(ms|s|µs)\b/T/g; s/[0-9]{5,}/N/g' | cut -c1-170 | sort | uniq -c | sort -rn | head -12
exit $rc
