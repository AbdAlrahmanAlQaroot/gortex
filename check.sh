#!/bin/bash
# Load run for the change check. Four worktrees of this repository; one has 10 modified files (4 hunks each)
# and 1 deleted file. While one session asks for all changes 200 times, two others keep editing files in the
# same worktree and a fourth keeps asking for the health report. Then the same check without any load, and
# with a call limit so short that calls have to be given up.
# One change check per second and an edit every second per editor, so the load lasts for the whole 200 checks.
# Every save writes a text that was never there before. One question is asked in the edited worktree before the load.
# Tested: the commit below this branch's own one, and v0.64.14. The repository being indexed is the same commit for both.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/load
command -v cygpath > /dev/null && work=$(cygpath -m "$work")
mkdir -p "$work"
py=python3
$py -c '' 2> /dev/null || py=python
go mod download
new=$(git rev-parse HEAD^)
git fetch -q --no-tags origin "refs/tags/v0.64.14:refs/tags/v0.64.14" 2> /dev/null
order="$new v0.64.14"; [ $((PART % 2)) = 0 ] && order="v0.64.14 $new"
cat > "$work/load.py" <<'PY'
import collections, json, os, pathlib, queue, socket, subprocess, sys, threading, time

P, WINDOWS = pathlib.Path, os.name == 'nt'
CALLS, QUIET, PAUSE = 200, 45, 1.0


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


class Load:
    """Two editors and one health loop until stop()."""

    def __init__(self, daemon, primary, tree, files):
        self.done, self.seen, self.first, self.edits, self.d = threading.Event(), collections.defaultdict(list), {}, [], daemon
        self.threads = [threading.Thread(target=self.edit, args=(Session(daemon, tree, f'editor{i}'), tree / n, i)) for i, n in enumerate(files)]
        self.states = []
        self.threads.append(threading.Thread(target=self.watch))
        self.threads.append(threading.Thread(target=self.health, args=(Session(daemon, primary, 'health'),)))
        for t in self.threads:
            t.start()

    def note(self, what, seconds, outcome, body):
        self.seen[what, outcome].append(seconds)
        if outcome in ('error', 'given up'):
            self.first.setdefault((what, outcome), str(body)[:400])

    def edit(self, s, path, i):
        state = int(path.read_text(encoding='utf-8').rstrip().rsplit(' ', 1)[-1])
        while not self.done.wait(PAUSE):
            at = time.time()
            r = s.tool('edit', operation='file', target={'file': str(path)}, match=f'// editor {i} state {state}', replacement=f'// editor {i} state {state + 1}')
            self.note('edit', *r)
            self.edits.append((r[0], at, i, str(r[2])[:900]))
            if f'// editor {i} state {state + 1}\n' in path.read_text(encoding='utf-8') + '\n':
                state += 1
        s.close()

    def watch(self):
        while not self.done.wait(10):
            self.states.append([round(time.time(), 3), self.d.status()])

    def health(self, s):
        while not self.done.wait(1):
            self.note('health report', *s.tool('analyze', operation='health', output={'format': 'json'}))
        s.close()

    def stop(self):
        self.done.set()
        for t in self.threads:
            t.join()
        for (what, outcome), xs in sorted(self.seen.items()):
            say(' ', line(f'{what} {outcome}', xs))
        for k, v in self.first.items():
            say(' ', *k, 'for example:', v)
        xs = [e[0] for e in self.edits]
        say(f'RESULT saves {len(xs)}, over 10 s: {sum(x > 10 for x in xs)}, over 2 s: {sum(x > 2 for x in xs)}, longest {max(xs, default=0):.2f} s')
        first = min((e[1] for e in self.edits), default=0)
        say('  saves over 1 s:', *(f'editor {i} at +{at - first:.1f} s took {seconds:.2f} s;' for seconds, at, i, _ in sorted(self.edits, key=lambda e: e[1]) if seconds > 1))
        for seconds, at, i, body in sorted(self.edits, reverse=True)[:2]:
            if seconds > 1:
                self.explain(seconds, at, i, body)

    def explain(self, seconds, at, i, body):
        """What the daemon wrote while one slow edit was waiting."""
        say(f'  slow edit of editor {i}: {seconds:.2f} s, answer: {body}')
        rows = []
        for t in open(self.d.log, errors='replace'):
            try:
                j = json.loads(t)
                when = j.get('ts')
                when = when if isinstance(when, (int, float)) else __import__('datetime').datetime.fromisoformat(str(when).replace('Z', '+00:00')).timestamp()
            except (ValueError, TypeError):
                continue
            if at - .2 <= when <= at + seconds + .2:
                rows.append(f"    +{when - at:6.2f} {j.get('msg')} " + ' '.join(f'{k}={v}' for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace', 'logger'))[:260])
        keep = ('slow build admission', 'committed base', 'publication', 'lane', 'rebuild', 'layer', 'generation', 'coordinator')
        shown = [r for k, r in enumerate(rows) if k < 35 or k >= len(rows) - 25 or any(w in r for w in keep)]
        for r in shown[:200]:
            say(r)
        say(f'    ({len(rows)} lines in this time, {len(shown)} chosen)')


def check(s, calls, every=0):
    """Asks for all changes again and again; a busy answer is asked again after the time it names."""
    seen, phases, partial, first, last = collections.defaultdict(list), collections.defaultdict(list), collections.Counter(), {}, None
    for _ in range(calls):
        begin = time.perf_counter()
        seconds, outcome, body = s.changes()
        while outcome == 'busy':
            seen['busy'].append(seconds)
            wait = (body.get('data') or {}).get('retry_after_ms', 1000) / 1000
            time.sleep(wait)
            more, outcome, body = s.changes()
            seconds += wait + more
        seen[outcome].append(seconds)
        if outcome != 'ok' or not isinstance(body, dict):
            first.setdefault(outcome, str(body)[:500])
            continue
        last = body
        for k, v in (body.get('timings_ms') or {}).items():
            phases[k].append(v / 1000)
        time.sleep(max(0, every - (time.perf_counter() - begin)))
        if body.get('complete') is not True:
            body = {k: v for k, v in body.items() if k not in ('summary', 'risk')}
            partial[json.dumps({k: v for k, v in body.items() if isinstance(v, (str, bool)) and k not in ('target_file',)}, sort_keys=True)[:700]] += 1
    for outcome, xs in sorted(seen.items()):
        say(' ', line(f'change check {outcome}', xs))
    for k, xs in sorted(phases.items()):
        say('   ', line(k, xs))
    say('  not complete:', sum(partial.values()), *[f'\n    {c} x {k}' for k, c in partial.most_common(6)])
    for k, v in first.items():
        say(' ', k, 'for example:', v)
    if last:
        say('  last answer:', {k: len(v) if isinstance(v, (list, dict)) else v for k, v in last.items()})
    return seen


root = P(sys.argv[1]).resolve() / 'run'
root.mkdir()
d = Daemon(root, sys.argv[2])
primary = root / 'repo'
git(d, root, 'clone', '-q', '--no-hardlinks', os.getcwd(), str(primary))
trees = [primary]
for i in (1, 2, 3):
    trees.append(root / f'tree{i}')
    git(d, primary, 'worktree', 'add', '-q', '--detach', str(trees[i]), 'HEAD')
start = time.time()
r = subprocess.run([d.binary, 'track', '--loading-wait', '90m', str(primary)], cwd=primary, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out)
if r.returncode:
    d.fail('the repository could not be tracked')
d.ready()
say(f'indexed after {time.time() - start:.0f} s (the last {QUIET} s of it at rest)')
say(f'TIME {time.time():.3f} files of worktree 1 are changed now')
files = make_dirty(d, trees[1])
say(f'TIME {time.time():.3f} files of worktree 1 are changed')
idle = [Session(d, t, f'agent{i}') for i, t in enumerate(trees)]
say(f'TIME {time.time():.3f} sessions are open')
for i, s in enumerate(idle):
    for _ in range(60):
        seconds, outcome, body = s.tool('search', operation='symbols', query='detectChanges', output={'format': 'json'})
        if outcome == 'ok':
            break
        time.sleep(5)
    say(f'worktree {i}: first search {outcome} after {seconds:.2f} s', '' if outcome == 'ok' else body)
    if outcome != 'ok':
        d.fail('RESULT not valid: a worktree is not answered')
d.ready()
status = d.status() or {}
say('repositories:', [{k: r.get(k) for k in ('files', 'nodes', 'edges')} for r in status.get('tracked_repos') or []], 'memory', (status.get('memory_bytes') or 0) >> 20, 'MiB')
agent = Session(d, trees[1], 'checker')
if True:
    say(f'TIME {time.time():.3f} one question in worktree 1 before the load')
    seconds, outcome, body = agent.changes()
    say(f'  answered after {seconds:.2f} s: {outcome}')
    d.ready()

say(f'\n== {CALLS} change checks under load, editors wait {PAUSE} s between edits')
say(f'TIME {time.time():.3f} load starts')
load = Load(d, primary, trees[1], files)
time.sleep(5)
start = time.time()
seen = check(agent, CALLS, every=1)
say(f'  took {time.time() - start:.0f} s')
load.stop()
status = d.status() or {}
say('  memory', (status.get('memory_bytes') or 0) >> 20, 'MiB; queue:', json.dumps(status.get('mcp_dispatch'))[:1500])
xs = seen['ok'] + seen['given up'] + seen['error']
say(f'RESULT given up {len(seen["given up"])} of {CALLS}, errors {len(seen["error"])}, p95 {percentile(xs, 95):.3f} s')

d.ready()
say('\n== 20 change checks without load')
check(agent, 20)
for s in (*idle, agent):
    s.close()
d.stop()

if os.environ.get('GIVE_UP'):
    say('\n== 50 change checks under load that have to be given up after 50 ms')
    d = Daemon(root, sys.argv[2], GORTEX_MCP_TOOL_TIMEOUT='50ms')
    d.ready()
    agent = Session(d, trees[1], 'short')
    before = (d.status() or {}).get('runtime')
    left, answers = [], collections.Counter()
    load = Load(d, primary, trees[1], files)
    for _ in range(50):
        seconds, outcome, body = agent.changes()
        answers[outcome] += 1
        start = time.perf_counter()
        while time.perf_counter() - start < 60:
            lane = (((d.status() or {}).get('mcp_dispatch') or {}).get('lanes') or {}).get('fast')
            if lane and not lane['draining'] and not lane['cancelled_held']:
                break
            time.sleep(.02)
        left.append(max(0, seconds - .05) + time.perf_counter() - start)
        time.sleep(.2)
    say('  answers:', dict(answers), line('time from the limit until nothing was left running', left))
    load.stop()
    time.sleep(20)
    say('  before:', before, '\n  after: ', (d.status() or {}).get('runtime'))
    agent.close()
    d.stop()
text = open(root / 'stdout.txt', errors='replace').read().split('\n')
plain = [t for t in text if not t.startswith('{') and 'generation' in t]
say(f'plain lines about generations ({len(plain)}):', *(t[:300] for t in plain[:60]), sep='\n  ')
say('errors and slow builds:')
for t in text:
    if t.startswith('{') and ('publication failed' in t or 'slow build admission' in t):
        say('  ', t[:700])
import base64, gzip
data = json.dumps({'edits': [[round(x[1], 3), round(x[0], 4), x[2]] for x in load.edits]}) + '\n' + json.dumps({'states': load.states}) + '\n' + open(d.log, errors='replace').read()
packed = base64.b64encode(gzip.compress(data.encode())).decode()
say(f'PACKED {len(data)} {len(packed)}')
for k in range(0, len(packed), 8000):
    say('GZ ' + packed[k:k + 8000])
say('PACKED end')
say('warnings in the log:', *collections.Counter(j.get('msg') for j in map(lambda t: json.loads(t) if t.startswith('{') else {}, open(root / 'stdout.txt', errors='replace')) if j.get('level') in ('warn', 'error')).most_common(25), sep='\n  ')
PY
# Both versions on the same machine, one after the other; the even part starts with v0.64.14.
bad=0
for version in $order; do
  dir=$work/$version; mkdir -p "$dir"
  git worktree add -q --detach "$dir/src" "$version" && (cd "$dir/src" && go mod download && go build -o "$dir/gortex.exe" ./cmd/gortex) || { echo "RESULT BAD build of $version"; exit 1; }
  git worktree remove --force "$dir/src"
  echo "######## tested version: $version ($(date -u +%T))"
  "$py" "$work/load.py" "$dir" "$dir/gortex.exe" || bad=1
  rm -rf "$dir/run"
done
exit $bad
