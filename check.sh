#!/bin/bash
# A large TypeScript project (the source of VS Code, two releases), v0.64.14 against the commit below this branch's own one.
# Both versions run one after the other on the same machine, part 1 with v0.64.14 first, part 2 with the new version first.
# Each: first index, then a linked worktree on the older release. Every two seconds one agent in the worktree searches for a
# class that only the older release has, one that only the newer one has, and one that both have; every change is printed.
# Layer ready: when the store lists the worktree's commit layer as ready.
# Time A: the first round with three right answers, however long it took. Time B: from when on the rounds are right and take at most
# 15 seconds for all three, for 30 seconds. The questions go on until then.
# Both versions are watched for the same length of time. A value that was not reached by then is a lower limit.
# First of all both versions run through the same steps with a tiny project, which must give every value.
set -uo pipefail
export END_AT=$(($(date +%s) + 60 * 168))
new=$(git rev-parse HEAD^)
W=/mnt/big
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/big
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -h $W | tail -1; nproc; free -m | sed -n 2p
for v in v0.64.14 "$new"; do
  git worktree add -q --detach "$W/src-$v" "$v" && (cd "$W/src-$v" && go build -o "$W/gortex-$v" ./cmd/gortex) || { echo "RESULT BAD build of $v"; exit 1; }
done
rm -rf "${W:?}"/src-*; go clean -cache
cat > $W/big.py <<'PY'
import base64, gzip, json, os, pathlib, queue, re, shutil, socket, sqlite3, subprocess, sys, threading, time

MINI = os.environ.get('MINI') == '1'
P, QUIET, HOLD, QUICK = pathlib.Path, 5 if MINI else 45, 5 if MINI else 30, 15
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
        """'yes', 'no' or the text of a refusal, and whether the answer says that the worktree's own index is not ready."""
        m = self.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': name, 'output': {'format': 'json'}}, '_meta': {'cwd': self.cwd}}, 90)
        if 'result' not in m or m['result'].get('isError'):
            text = json.dumps(m.get('error') or m['result'].get('content'))
            return 'refused: ' + re.sub(r'[0-9]+(\.[0-9]+)?', 'N', text)[:260], ''
        note, todo = {}, [m['result']]
        while todo:
            x = todo.pop()
            if isinstance(x, dict):
                if 'requested_view' in x:
                    note = x
                todo += x.values()
            elif isinstance(x, list):
                todo += x
            elif isinstance(x, str) and x[:1] in '{[':
                try:
                    todo.append(json.loads(x))
                except ValueError:
                    pass
        texts = [c.get('text', '') for c in m['result'].get('content') or []]
        hits = [t for t in texts if re.search(r'::' + name + r'\b', t)]
        return 'yes' if hits else 'no', '' if not note or note.get('exact') else str(note.get('fallback_reason') or 'not exact')[:80]

    def follow(self, d, names, right, limit, layers):
        """Asks for the three names until all answers have been right and quick for a while; prints every change."""
        last = since = first_any = first = first_right = None
        while time.time() - d.t0 < limit:
            asked = time.time() - d.t0
            got = [self.finds(n) for n in names]
            end = time.time() - d.t0
            now, took = tuple(v for v, _ in got), end - asked
            what = kind(got, right)
            if layers.ready(d.t0) is None:
                d.rounds.append((what, took))
            state = got, took <= QUICK
            if state != last:
                shown = [v + (f' [says: {note}]' if note else '') for v, note in got]
                say(f'  {asked:7.1f} s (took {took:.2f} s), {what}: only older: {shown[0]} | only newer: {shown[1]} | both: {shown[2]}')
                last = state
            if now[2] == 'yes' and first_any is None:
                first_any = asked
            if now[0] == 'yes' and first is None:
                first = asked, end
            if now == right and first_right is None:
                first_right = asked, end
            since = (asked if since is None else since) if now == right and took <= QUICK else None
            if since is not None and end - since > HOLD:
                break
            time.sleep(.5 if MINI else 2)
        shown = lambda x: 'never' if x is None else f'{x:.0f} s'
        both = lambda x: 'never' if x is None else f'{x[1]:.0f} s (asked at {x[0]:.0f} s)'
        say(f'RESULT {d.name}, answers in the worktree: first hit for the class both releases have after {shown(first_any)}; first right answer for the class only this release has after {both(first)}; '
            f'A, all three right for the first time after {both(first_right)}; B, all three right within {QUICK} s from {shown(since)} on')
        d.values.update(A=first_right and first_right[1], B=since)

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


KINDS = ('all right', 'partly right', 'refused', 'not right but said so', 'wrong')


def kind(got, right):
    """One round. Wrong: an answer names a class that is not in the worktree or misses one, and does not say that the view is not ready."""
    each = ['right' if v == r else 'refused' if v.startswith('refused') else 'said so' if note else 'wrong' for (v, note), r in zip(got, right)]
    if 'wrong' in each:
        return 'wrong'
    if 'said so' in each:
        return 'not right but said so'
    return 'all right' if set(each) == {'right'} else 'refused' if set(each) == {'refused'} else 'partly right'


class Layers:
    """Four times a second: which layers and bases the store lists, when each one appeared and in which state it was."""
    def __init__(self, store):
        self.store, self.rows, self.stop = store, {}, threading.Event()
        threading.Thread(target=self.watch, daemon=True).start()
    def watch(self):
        db = None
        while not self.stop.wait(.25):
            try:
                db = db or sqlite3.connect(f'file:{self.store}?mode=ro', uri=True, timeout=1, check_same_thread=False)
                listed = db.execute('SELECT generation_id, generation_kind, checkout_id, base_generation_id, state FROM view_generations').fetchall()
                gone = set(self.rows) - {r[0] for r in listed}
                for i, kind, checkout, base, state in listed + [(i, '', '', 0, 'removed') for i in gone]:
                    row = self.rows.setdefault(i, {'kind': kind, 'checkout': checkout or '', 'base': base or 0, 'states': []})
                    if not row['states'] or row['states'][-1][1] != state:
                        row['states'].append((time.time(), state))
            except sqlite3.Error:
                pass
        if db:
            db.close()
    def building(self):
        return any(r['states'][-1][1] == 'building' for r in list(self.rows.values()) if r['kind'] != 'contract_analysis')
    def ready(self, since):
        """Seconds until the first commit layer that was begun after `since` was ready."""
        times = [t for r in self.commits(since) for t, state in r['states'] if state == 'ready']
        return min(times) - since if times else None
    def commits(self, since):
        return [r for i, r in sorted(self.rows.items()) if r['kind'] == 'commit' and r['states'][0][0] >= since - 1]
    def show(self, since):
        for i, r in sorted(self.rows.items()):
            if r['kind'] != 'contract_analysis' and r['states'][-1][0] >= since - 1:
                over = f' over base {r["base"]}' if r['base'] else ' over the main index' if r['kind'] != 'dedicated' else ''
                say(f'          {r["kind"]} layer {i}{over}: ' + ', '.join(f'{state} {t - since:.1f}' for t, state in r['states']))


class Progress:
    """Prints the steps of the base and the layers as they happen, and every few minutes what is written so far."""
    WORDS = ('initial committed base copy', 'claimed dedicated base source plan', 'checkout coordinator: commit layer', 'daemon: committed base publi')

    def __init__(self, d, layers):
        self.d, self.layers, self.stop, self.published, self.failed, self.amounts = d, layers, threading.Event(), None, 0, []
        self.at, self.seen = {d.root / f'{d.name}.txt': 0, d.root / 'daemon.log': 0}, set()
        for f in self.at:
            self.at[f] = f.stat().st_size if f.exists() else 0
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def look(self):
        for f, start in list(self.at.items()):
            if not f.exists():
                continue
            with open(f, 'rb') as h:
                h.seek(start)
                new = h.read()
            new = new[:new.rfind(b'\n') + 1]
            self.at[f] = start + len(new)
            for line in new.decode(errors='replace').split('\n'):
                if line in self.seen or not line.startswith('{') or not any(w in line for w in self.WORDS):
                    continue
                self.seen.add(line)
                try:
                    j = json.loads(line)
                except ValueError:
                    continue
                m, t = j.get('msg', ''), j.get('ts', 0) - self.d.t0
                if not m.startswith(self.WORDS) or 'publication released' in m:
                    continue
                if m.startswith('daemon: committed base published') and self.published is None:
                    self.published = t
                self.failed += 'publication failed' in m
                say(f'{t:9.1f} s  {m} ' + ' '.join(f'{k}={str(j[k])[:110]}' for k in ('route', 'reason', 'attempt', 'yield', 'waited', 'error') if k in j))

    def run(self):
        listed, n = {}, 0
        while not self.stop.wait(1):
            t = time.time() - self.d.t0
            self.amounts.append((t, self.d.written() - self.d.w0))
            self.look()
            for i, r in sorted(list(self.layers.rows.items())):
                if r['kind'] in ('commit', 'dedicated', 'dirty') and r['states'][-1][0] >= self.d.t0 - 1 and listed.get(i) != r['states'][-1]:
                    listed[i] = r['states'][-1]
                    say(f"{listed[i][0] - self.d.t0:9.1f} s  {r['kind']} layer {i}: {listed[i][1]}")
            if t // 300 > n:
                n = t // 300
                say(f'{t:9.1f} s  so far: written {self.amounts[-1][1] / 2**30:.1f} GiB, log up to {self.d.log >> 20} MiB, {rounds(self.d.rounds)}')

    def end(self):
        self.stop.set()
        self.thread.join(30)
        self.look()


def rounds(rows):
    """How the rounds before the layer was ready ended."""
    took = sorted(t for _, t in rows)
    return f'{len(rows)} rounds before the layer was ready: ' + ', '.join(f'{sum(k == x for k, _ in rows)} {x}' for x in KINDS) + (f'; a round took {took[len(took) // 2]:.0f} s in the middle, {took[-1]:.0f} s at most' if took else '')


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
        self.log, self.rss, self.calls, self.rounds, self.values = 0, 0, [], [], {}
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

    def end(self, what, limit=3600, unfinished=lambda: False):
        """Waits until everything is indexed, nothing is unfinished and the daemon has rested for a while, then prints one line."""
        rested = time.time()
        used, _ = self.busy()
        late = True
        while time.time() - self.t0 < limit and self.p.poll() is None:
            time.sleep(1 if MINI else 3)
            before, (used, children) = used, self.busy()
            probe = self.control('probe') or {}
            if used - before > (.2 if MINI else .6) or children or unfinished() or not (probe.get('ready') and probe.get('enriched')):
                rested = time.time()
            if time.time() - rested > QUIET:
                late = False
                break
        calls = sorted(s for s, _ in self.calls)
        text = f'ready after {rested - self.t0:.0f} s' if not late else f'NOT READY after {limit:.0f} s'
        say(f'RESULT {self.name}, {what}: {text}; log up to {self.log >> 20} MiB; memory up to {self.rss} MiB; written {(self.written() - self.w0) / 2**30:.1f} GiB; '
            f'store {self.store.stat().st_size >> 20} MiB; status {len(calls)} calls, median {calls[len(calls) // 2] if calls else 0:.3f} s, longest {calls[-1] if calls else 0:.3f} s, '
            f'{sum(not a for _, a in self.calls)} without answer')
        self.values.update(rest=None if late else rested - self.t0, written=(self.written() - self.w0) / 2**30)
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
if MINI:
    (repo / 'src/vs').mkdir(parents=True)
    for t, own in ((OLDER, 'OnlyInTheOlderRelease'), (NEWER, 'OnlyInTheNewerRelease')):
        for i in range(60):
            k, n = (i + 1) % 60, i if t == OLDER else i + 1
            (repo / f'src/vs/part{i}.ts').write_text(f"import {{ StableHelperPart{k} }} from './part{k}';\nexport class StableHelperPart{i} {{\n  size(n: number): number {{ return n > {n} ? n : new StableHelperPart{k}().size(n + 1); }}\n}}\n")
        (repo / 'src/vs/widget.ts').write_text(f"export class CodeEditorWidget {{ open(): number {{ return 1; }} }}\nexport class {own} {{ run(): number {{ return new CodeEditorWidget().open(); }} }}\n")
        d.git(repo, 'add', '-A')
        d.git(repo, 'commit', '-q', '-m', t)
        d.git(repo, 'tag', t)
else:
    d.git(repo, 'remote', 'add', 'origin', 'https://github.com/microsoft/vscode')
    for t in (NEWER, OLDER):
        d.git(repo, 'fetch', '-q', '--depth', '1', 'origin', f'refs/tags/{t}:refs/tags/{t}')
d.git(repo, 'checkout', '-q', '-B', 'main', NEWER)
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
index_began = time.time()
d.begin()
r = subprocess.run([binary, 'track', '--loading-wait', '90m', str(repo)], cwd=repo, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out)
if r.returncode:
    d.fail('the repository could not be tracked')
d.end('first index')
say('  ', [{k: r.get(k) for k in ('files', 'nodes', 'edges')} for r in (d.control('status') or {}).get('tracked_repos') or []])
main = Session(d, repo)
before = [main.finds(n)[0] for n in names]
say('  before, main checkout:', before)
if before != ['no', 'yes', 'yes']:
    m = main.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': names[2], 'output': {'format': 'json'}}, '_meta': {'cwd': main.cwd}}, 90)
    d.fail('the search does not answer as expected before anything changed: ' + json.dumps(m)[:1500])
# How long both versions are watched. The first one decides, so that the second one fits into the time that is left, too.
shared = W / 'watch-seconds'
left = float(os.environ['END_AT']) - time.time()
if shared.exists():
    watch = min(float(shared.read_text()), left - 60)
else:
    watch = 240 if MINI else min(3600, (left - 1.2 * (time.time() - index_began) - 240) / 2)
    shared.write_text(str(watch))
say(f'  the worktree is watched for {watch:.0f} s at most')
layers = Layers(d.store)
d.begin()
marks = [('worktree', time.time())]
progress = Progress(d, layers)
tree = root / 'tree'
d.git(repo, 'worktree', 'add', '-q', '--detach', str(tree), OLDER)
s = Session(d, tree)
s.follow(d, names, ('yes', 'no', 'yes'), watch, layers)
d.end('linked worktree on the older release', watch, lambda: layers.building() or progress.published is None)
watched = time.time() - d.t0
progress.end()
d.values.update(layer=layers.ready(d.t0), published=progress.published, watched=watched, amounts=progress.amounts)
shown = lambda x: f'not within {watched:.0f} s' if x is None else f'{x:.0f} s'
say(f'RESULT {name}, the worktree: layer ready after {shown(d.values["layer"])}; base published after {shown(progress.published)}, {progress.failed} failed publications; everything at rest after {shown(d.values["rest"])}; written {d.values["written"]:.1f} GiB; watched for {watched:.0f} s')
say(f'RESULT {name}, {rounds(d.rounds)}')
if d.values['rest'] is None:
    building = [f"{r['kind']} layer {i}" for i, r in sorted(layers.rows.items()) if r['kind'] != 'contract_analysis' and r['states'][-1][1] == 'building']
    say('  STILL TO DO when the time was over: ' + (', '.join(building) or 'no layer in the making') + ('' if progress.published else ', the base is not published'))
say('  WRITTEN after seconds: ' + ', '.join(f'{t:.0f}: {b / 2**30:.1f}' for t, b in progress.amounts[::max(60, len(progress.amounts) // 40)]))
(W / f'values-{part}.json').write_text(json.dumps(d.values))
say('  main checkout meanwhile:', [main.finds(n)[0] for n in names])
layers.stop.set()
marks.append(('end', time.time()))
s.close()
main.close()
d.stop()
if MINI:
    missing = [k for k in ('layer', 'A', 'B', 'published', 'rest') if d.values.get(k) is None]
    say(f'SELF-TEST {name}: ' + ('no value for ' + ', '.join(missing) if missing else 'every value is there'))
    sys.exit(bool({'layer', 'A', 'B'} & set(missing)))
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
cat > $W/ratios.py <<'PY'
import json, pathlib, sys
W = pathlib.Path(sys.argv[1])
old, new = (json.loads(f.read_text()) if f.exists() else None for f in (W / 'values-1.json', W / 'values-2.json'))
if not old or not new:
    print('RATIO: only one version was measured')
    sys.exit()
def at(rows, t):
    return max((b for x, b in rows if x <= t), default=0) / 2**30
for key, what in (('layer', '1, layer ready'), ('B', '2, all three right within 15 s'), ('published', '3, base published'), ('A', 'A, all three right for the first time'), ('rest', 'everything at rest')):
    a, b = old[key], new[key]
    if a is None and b is None:
        text = f'neither within the time ({old["watched"]:.0f} and {new["watched"]:.0f} s): open'
    elif a is None:
        text = f'{b:.0f} s against more than {old["watched"]:.0f} s, ratio below {b / old["watched"]:.3f}'
    elif b is None:
        text = f'more than {new["watched"]:.0f} s against {a:.0f} s, ratio above {new["watched"] / max(a, .001):.3f}'
    else:
        text = f'{b:.0f} s against {a:.0f} s, ratio {b / max(a, .001):.3f}'
    print(f'RATIO {what}: {text}')
if old['rest'] is None or new['rest'] is None:
    t = min(old['watched'], new['watched'])
    a, b = at(old['amounts'], t), at(new['amounts'], t)
    print(f'RATIO 4, written in the first {t:.0f} s, because not both came to rest: {b:.1f} GiB against {a:.1f} GiB, ratio {b / max(a, .001):.3f}')
else:
    print(f'RATIO 4, written until everything was at rest: {new["written"]:.1f} GiB against {old["written"]:.1f} GiB, ratio {new["written"] / max(old["written"], .001):.3f}')
PY
order="1 2"; [ "$PART" = 2 ] && order="2 1"
echo "== $(date '+%T') self-test with a tiny project"
mkdir -p $W/mini
for which in $order; do
  ln -sf "$W/gortex-v0.64.14" "$W/mini/gortex-v0.64.14"; ln -sf "$W/gortex-$new" "$W/mini/gortex-$new"
  MINI=1 timeout 900 python3 $W/big.py "$which" "$W/mini" "$new" || { echo "RESULT BAD the self-test"; tail -n 30 "$W"/mini/run/*.txt 2>/dev/null | cut -c1-400; exit 1; }
  rm -rf "${W:?}"/mini/run
done
python3 $W/ratios.py $W/mini || exit 1
# A tiny project may miss its base once, but if neither version shows one, the script does not see it.
grep -qE '"published": [0-9]' $W/mini/values-*.json || { echo "RESULT BAD the self-test: no version published a base"; exit 1; }
rm -rf "${W:?}"/mini
echo "== $(date '+%T') the measurement"
bad=0
for which in $order; do
  sync; echo "disk before run $which: $(dd if=/dev/zero of=$W/dd bs=1M count=6144 conv=fsync 2>&1 | tail -1)"; rm -f "${W:?}"/dd
  python3 $W/big.py "$which" "$W" "$new" || bad=1
  grep -hiE 'wal bound missed|reindex writer gate contended|warmup resolve failed|panic|control request exceeded' $W/run/*.txt $W/run/daemon.log 2>/dev/null | sed -E 's/[0-9]{4}.[0-9]{2}.[0-9]{2}[T ][0-9:.]+Z?//; s/[0-9.]+(ms|s|µs)\b/T/g; s/[0-9]{5,}/N/g' | cut -c1-190 | sort | uniq -c | sort -rn | head -12
  rm -rf "${W:?}"/run; df -h $W | tail -1
done
python3 $W/ratios.py $W
[ $bad = 0 ] && echo "RESULT both versions measured" || echo "RESULT BAD a run ended early"
exit $bad
