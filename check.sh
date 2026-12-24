#!/bin/bash
# Saves in a linked worktree, as an agent makes them: one agent that saves every 10, 3 and 1 seconds, then two agents
# in the same worktree. The worktree has 10 modified files and 1 deleted file. Every save adds a new function that calls
# the one before it. Measured per save: the time until the edit is confirmed, until the new function is found by a search
# in this worktree, and until its call is listed among the callers of the function before it.
# Tested: the commit below this branch's own one, and v0.64.14, in turns on the same machine, each with its own store.
# The repository being indexed is the same commit for both.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/load
mkdir -p "$work"
py=python3
go mod download
new=$(git rev-parse HEAD^)
git fetch -q --no-tags origin "refs/tags/v0.64.14:refs/tags/v0.64.14" 2> /dev/null
a=$new b=v0.64.14; [ $((PART % 2)) = 0 ] && { a=v0.64.14; b=$new; }
cat > "$work/load.py" <<'PY'
import collections, json, os, pathlib, queue, socket, subprocess, sys, threading, time

P, WINDOWS = pathlib.Path, os.name == 'nt'
QUIET = 6 if os.environ.get('MINI') else 45


def say(*a, **kw):
    print(*a, flush=True, **kw)


def percentile(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, len(xs) * p // 100)] if xs else float('nan')


def line(name, xs):
    return f'{name}: {len(xs)} calls, p50 {percentile(xs, 50):.3f} s, p95 {percentile(xs, 95):.3f} s, p99 {percentile(xs, 99):.3f} s, longest {max(xs, default=float("nan")):.3f} s'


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

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(300)
        except subprocess.TimeoutExpired:
            self.p.kill()
        self.out.close()


def git(daemon, cwd, *a):
    return subprocess.run(['git', *a], cwd=cwd, env=daemon.env, check=True, capture_output=True, text=True, encoding='utf-8').stdout


def make_dirty(daemon, tree):
    """10 modified files with 4 separate hunks, 1 deleted file; returns two more files for the editors."""
    names = [n for n in git(daemon, tree, 'ls-files', 'internal').split('\n') if n.endswith('.go') and not n.endswith('_test.go') and 'testdata/' not in n]
    names = sorted(n for n in names if (tree / n).read_bytes().count(b'\n') >= 80 and b'Code generated' not in (tree / n).read_bytes())
    chosen = [names[i * len(names) // 13] for i in range(13)]
    for n in chosen[:10]:
        rows = (tree / n).read_text(encoding='utf-8').split('\n')
        for k in (4, 3, 2, 1):
            rows.insert(k * len(rows) // 5, f'// load check {k}')
        (tree / n).write_text('\n'.join(rows), encoding='utf-8', newline='\n')
    (tree / chosen[10]).unlink()
    for i, n in enumerate(chosen[11:]):
        with open(tree / n, 'a', encoding='utf-8', newline='\n') as f:
            f.write(f'// editor {i} state 0\n')
    say('modified:', *chosen[:10], '| deleted:', chosen[10], '| edited:', *chosen[11:])
    return chosen[11:]


MINI = bool(os.environ.get('MINI'))
PHASES = [('one agent, 2 s', 1, 2.0, 3), ('two agents, 1 s', 2, 1.0, 2)] if MINI else [('one agent, 10 s', 1, 10.0, 10), ('one agent, 3 s', 1, 3.0, 20), ('one agent, 1 s', 1, 1.0, 40), ('two agents, 1 s', 2, 1.0, 20)]


def has(body, name):
    return __import__('re').search(rf'::{name}\b', json.dumps(body)) is not None


class Phase:
    """Editors that save with a pause, and two readers that look for every new function and for its call."""

    def __init__(self, daemon, tree, files, editors, pause, count):
        self.saves, self.files, self.tree, self.pause, self.count = [], files, tree, pause, count
        self.bad, self.stop, self.lock = collections.Counter(), threading.Event(), threading.Lock()
        self.first = {}
        writers = [threading.Thread(target=self.edit, args=(Session(daemon, tree, f'editor{i}'), i)) for i in range(editors)]
        readers = [threading.Thread(target=self.look, args=(Session(daemon, tree, what), what)) for what in ('found', 'linked')]
        self.start = time.time()
        for t in writers + readers:
            t.start()
        for t in writers:
            t.join()
        end = time.time()
        while time.time() - end < 240 and any('linked' not in s for s in self.saves if s['ok']):
            time.sleep(.2)
        self.stop.set()
        for t in readers:
            t.join()

    def edit(self, s, i):
        path = self.tree / self.files[i]
        n = int(path.read_text(encoding='utf-8').rstrip().rsplit(' ', 1)[-1])
        for _ in range(self.count):
            time.sleep(self.pause)
            text = f'func ProbeE{i}N{n}() int {{\n\treturn ProbeE{i}N{n - 1}() + 1\n}}\n\n// editor {i} state {n + 1}'
            at = time.time()
            seconds, outcome, body = s.tool('edit', operation='file', target={'file': str(path)}, match=f'// editor {i} state {n}', replacement=text)
            written = f'// editor {i} state {n + 1}\n' in path.read_text(encoding='utf-8') + '\n'
            if outcome != 'ok' or not written:
                self.bad['edit ' + outcome] += 1
                self.first.setdefault('edit ' + outcome, str(body)[:400])
            with self.lock:
                self.saves.append({'at': at, 'editor': i, 'n': n, 'confirmed': seconds, 'ok': written})
            n += written
        s.close()

    def ask(self, s, what, save):
        i, n = save['editor'], save['n']
        if what == 'found':
            _, outcome, body = s.tool('search', operation='symbols', query=f'ProbeE{i}N{n}', output={'format': 'json'})
            text = body.get('results', body) if isinstance(body, dict) else body
        else:
            _, outcome, body = s.tool('relations', operation='callers', target={'symbol': f'{IDS[i]}::ProbeE{i}N{n - 1}'}, options={'depth': 1, 'limit': 20}, output={'format': 'json'})
            text = body
        if outcome != 'ok':
            self.bad[f'{what} {outcome}'] += 1
            self.first.setdefault(f'{what} {outcome}', str(body)[:400])
            return False
        return has(text, f'ProbeE{i}N{n}')

    def look(self, s, what):
        """The newest save first: when it is there, the ones before it are there as well."""
        while not self.stop.is_set():
            with self.lock:
                waiting = [x for x in self.saves if x['ok'] and what not in x]
            hit = False
            for i in {x['editor'] for x in waiting}:
                mine = [x for x in waiting if x['editor'] == i]
                for x in dict.fromkeys((len(mine) - 1, 0)):
                    if self.ask(s, what, mine[x]):
                        now, hit = time.time(), True
                        for y in mine[:x + 1]:
                            y[what] = now - y['at']
                        break
            if not hit:
                time.sleep(.2)
        s.close()


def numbers(xs):
    return f'p50 {percentile(xs, 50):.2f} p95 {percentile(xs, 95):.2f} longest {max(xs, default=float("nan")):.2f} s, over 2 s {sum(x > 2 for x in xs)}'


def report(label, phase, saves, span=None, bad=None):
    ok = [s for s in saves if s['ok']]
    say(f'RESULT {label} | {phase} | saves {len(ok)} of {len(saves)}' + (f' in {span:.0f} s' if span else '') + f' | confirmed {numbers([s["confirmed"] for s in ok])}'
        f' | found {numbers([s["found"] for s in ok if "found" in s])}, never {sum("found" not in s for s in ok)}'
        f' | linked {numbers([s["linked"] for s in ok if "linked" in s])}, never {sum("linked" not in s for s in ok)}' + (f' | not ok: {dict(bad)}' if bad else ''))


def warm(d, trees, quiet):
    d.ready()
    idle = [Session(d, t, f'agent{i}') for i, t in enumerate(trees)]
    for i, s in enumerate(idle):
        for _ in range(60):
            seconds, outcome, body = s.tool('search', operation='symbols', query='detectChanges', output={'format': 'json'})
            if outcome == 'ok':
                break
            time.sleep(5)
        if outcome != 'ok':
            d.fail(f'RESULT not valid: worktree {i} is not answered: {body}')
    idle[1].changes()
    d.ready(quiet=quiet)
    return idle


mode, root, binary, label = sys.argv[1], P(sys.argv[2]).resolve() / 'run', sys.argv[3], sys.argv[4]
if mode == 'sum':
    runs = [json.loads(t) for t in open(sys.argv[2]) if t.strip()]
    say('\n######## both turns of each version together')
    for name, *_ in PHASES:
        for v in dict.fromkeys(r['version'] for r in runs):
            report(v, name, [s for r in runs if r['version'] == v and r['phase'] == name for s in r['saves']])
    sys.exit()
primary, trees = root / 'repo', [root / 'repo'] + [root / f'tree{i}' for i in (1, 2, 3)]
if mode == 'setup':
    root.mkdir()
d = Daemon(root, binary)
if mode == 'setup':
    git(d, root, 'clone', '-q', '--no-hardlinks', os.getcwd(), str(primary))
    if MINI:
        git(d, primary, 'rm', '-q', '-r', '--', '.', ':!go.mod', ':!internal/daemon', ':!internal/config')
        git(d, primary, 'commit', '-q', '-m', 'small')
    for t in trees[1:]:
        git(d, primary, 'worktree', 'add', '-q', '--detach', str(t), 'HEAD')
    start = time.time()
    r = subprocess.run([d.binary, 'track', '--loading-wait', '90m', str(primary)], cwd=primary, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out)
    if r.returncode:
        d.fail('the repository could not be tracked')
    d.ready()
    say(f'{label}: indexed after {time.time() - start:.0f} s (the last {QUIET} s of it at rest)')
    files = make_dirty(d, trees[1])
    for i, n in enumerate(files):
        p = trees[1] / n
        t = p.read_text(encoding='utf-8')
        assert t.endswith(f'// editor {i} state 0\n')
        p.write_text(t.replace(f'// editor {i} state 0\n', f'\nfunc ProbeE{i}N0() int {{\n\treturn 0\n}}\n\n// editor {i} state 1\n'), encoding='utf-8', newline='\n')
    (root / 'files.json').write_text(json.dumps(files))
    for s in warm(d, trees, QUIET):
        s.close()
    status = d.status() or {}
    say(' ', [{k: r.get(k) for k in ('files', 'nodes', 'edges')} for r in status.get('tracked_repos') or []])
    d.stop()
    sys.exit()

files = json.loads((root / 'files.json').read_text())
idle = warm(d, trees, 6 if MINI else 15)
IDS = {}
for i in range(len(files)):
    _, outcome, body = idle[1].tool('search', operation='symbols', query=f'ProbeE{i}N0', output={'format': 'json'})
    m = __import__('re').search(rf'"([^"]*)::ProbeE{i}N0"', json.dumps(body))
    if not m:
        d.fail(f'RESULT not valid: ProbeE{i}N0 is not found: {outcome} {str(body)[:600]}')
    IDS[i] = m[1]
say('  ids:', IDS)
for name, editors, pause, count in PHASES:
    start = time.time()
    p = Phase(d, trees[1], files, editors, pause, count)
    last = max((s['at'] + s['confirmed'] for s in p.saves), default=start)
    report(label, name, p.saves, last - start, p.bad)
    for k, v in p.first.items():
        say('   for example', k, v)
    say('   ', ' '.join(f"{s['editor']}@{s['at'] - start:.0f}:{s['confirmed']:.2f}/{s.get('found', -1):.1f}/{s.get('linked', -1):.1f}" for s in sorted(p.saves, key=lambda s: s['at'])))
    with open(sys.argv[5], 'a') as f:
        f.write(json.dumps({'version': label, 'phase': name, 'start': start, 'saves': p.saves}) + '\n')
    if MINI and any('linked' not in s or 'found' not in s for s in p.saves):
        d.fail('RESULT not valid: a new function or its call was not found in the small project')
    d.ready(quiet=6 if MINI else 15)
status = d.status() or {}
say('  memory', (status.get('memory_bytes') or 0) >> 20, 'MiB')
for s in idle:
    s.close()
d.stop()
PY
cat > "$work/pack.py" <<'PY'
import base64, gzip, sys
words = ('checkout coordinator', 'working-tree build', 'pass stopped', 'slow build', 'publication', 'reindex writer gate', 'warmup resolve failed')
for f in sys.argv[1:]:
    rows = [t for t in open(f, errors='replace') if any(w in t for w in words) and 'chain fold step' not in t]
    data = ''.join(rows).encode()
    packed = base64.b64encode(gzip.compress(data)).decode()
    print(f'PACKED {len(data)} {len(packed)}')
    for k in range(0, len(packed), 8000):
        print('GZ ' + packed[k:k + 8000])
    print('PACKED end')
PY
for version in "$a" "$b"; do
  dir=$work/$version; mkdir -p "$dir"
  git worktree add -q --detach "$dir/src" "$version" && (cd "$dir/src" && go mod download && go build -o "$dir/gortex.exe" ./cmd/gortex 2> "$dir/build.txt") || { tail -20 "$dir/build.txt"; echo "RESULT BAD build of $version"; exit 1; }
  git worktree remove --force "$dir/src"
done
# The same steps in a small project first, so that a mistake of this script shows after two minutes.
for version in "$a" "$b"; do
  echo "######## $version: small project ($(date -u +%T))"
  mkdir -p "$work/small-$version"
  for step in setup turn; do
    MINI=1 "$py" "$work/load.py" "$step" "$work/small-$version" "$work/$version/gortex.exe" "$version" "$work/small.jsonl" || { echo "RESULT BAD self-test of $version: $step"; exit 1; }
  done
  rm -rf "$work/small-$version"
done
begin=$(date +%s)
for version in "$a" "$b"; do
  echo "######## $version: first index ($(date -u +%T))"
  "$py" "$work/load.py" setup "$work/$version" "$work/$version/gortex.exe" "$version" || { echo "RESULT BAD setup of $version"; exit 1; }
done
bad=0 turn=0
for version in "$a" "$b" "$b" "$a"; do
  turn=$((turn + 1))
  if [ $(($(date +%s) - begin)) -gt 7500 ]; then echo "RESULT turn $turn ($version) left out: no time"; bad=1; continue; fi
  echo "######## turn $turn: $version ($(date -u +%T))"
  "$py" "$work/load.py" turn "$work/$version" "$work/$version/gortex.exe" "$version" "$work/saves.jsonl" || bad=1
done
"$py" "$work/load.py" sum "$work/saves.jsonl" - - 
echo "daemon logs, first $a, then $b, then the saves"
"$py" "$work/pack.py" "$work/$a/run/stdout.txt" "$work/$b/run/stdout.txt"
gzip -c "$work/saves.jsonl" | base64 -w 8000 | { echo "PACKED 0 0"; sed 's/^/GZ /'; echo "PACKED end"; }
exit $bad
