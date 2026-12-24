#!/bin/bash
# The first text search after a daemon restart: does it find what was committed or saved while nothing followed the worktree?
# part 1: tests   part 2: a real project with 8,000 files, v0.64.14, the new version, and the upgrade between them   (on Windows only the tests)
set -uo pipefail
bad=0
PY=python3 race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
[ "${RUNNER_OS:-}" = Windows ] && PY=python race=()
base=042ba02dbed203c502f6248f81b85f67c9e8772b
say() { echo "== $(date -u +%T) $*"; }
step() { local n=$1; shift; say "$n"; if "$@"; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi; }
names() { echo "^($(grep -hoE '^func (Test[A-Za-z0-9_]+)' "$@" | awk '{print $2}' | sort -u | grep -v '^TestMain$' | paste -sd'|' -))\$"; }
# tests <label> <package> <timeout> <run pattern> [flags...]
tests() {
  local n=$1 p=$2 t=$3 r=$4; shift 4
  say "$n"
  go test ${race[@]+"${race[@]}"} -count=1 "$@" -timeout "$t" -run "$r" -json "$p" > out.json 2> err.txt
  local rc=$?
  $PY - "$n" "$rc" <<'PY'
import json, sys
label, rc = sys.argv[1], sys.argv[2]
status, out, took, other = {}, {}, {}, []
for line in open('out.json', encoding='utf-8', errors='replace'):
    try:
        e = json.loads(line)
    except ValueError:
        other.append(line.rstrip()); continue
    t = e.get('Test')
    if e.get('Action') == 'output':
        out.setdefault(t, []).append(e.get('Output', ''))
    elif t and e.get('Action') in ('pass', 'fail', 'skip'):
        if status.get(t) != 'fail':
            status[t] = e['Action']
        took[t] = max(took.get(t, 0), e.get('Elapsed', 0))
top = {t: s for t, s in status.items() if '/' not in t}
count = lambda s: sum(1 for v in top.values() if v == s)
print(f"{label}: exit {rc}, passed {count('pass')}, failed {count('fail')}, skipped {count('skip')}")
print('  longest: ' + ', '.join(f'{t} {took[t]:.1f} s' for t in sorted(top, key=took.get, reverse=True)[:6]))
show = lambda t, n: print(''.join(out.get(t, []))[-n:].encode('ascii', 'replace').decode())
for t, s in sorted(status.items()):
    if s == 'fail':
        print(f"--- FAILED {t}"); show(t, 6000)
for t in sorted((set(out) - {None}) - set(status)):
    print(f"--- NO RESULT {t}"); show(t, 3000)
if rc != '0':
    show(None, 6000)
    print('\n'.join(other)[-3000:].encode('ascii', 'replace').decode())
    print(open('err.txt', encoding='utf-8', errors='replace').read()[-6000:].encode('ascii', 'replace').decode())
PY
  if [ $rc = 0 ]; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi
}
finish() { say "result: $bad"; exit $bad; }
ix=internal/indexer mc=internal/mcp
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
old=v0.64.14 new=$(git rev-parse HEAD^)
git fetch -q --no-tags origin "refs/tags/$old:refs/tags/$old" 2> /dev/null
W=/mnt/first
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2> /dev/null | tail -1 || echo 0)" ] && W=/first
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
export GOPATH=$(go env GOPATH) GOMODCACHE=$(go env GOMODCACHE) GOCACHE=$(go env GOCACHE)
v=new; [ "$PART" = 2 ] && v=old
git worktree add -q --detach $W/src "${!v}" && (cd $W/src && go build -trimpath -o $W/gortex ./cmd/gortex) || { echo "RESULT BAD: $v does not build"; exit 1; }
git clone -q --no-tags . $W/app && git -C $W/app checkout -q -B main "$(git rev-parse "$old^{commit}")" || exit 1
mkdir $W/small && git archive "$old" go.mod go.sum internal/graphview internal/config internal/search | tar -x -C $W/small && git -C $W/small init -q -b main &&
  git -C $W/small add -A && git -C $W/small -c user.name=t -c user.email=t@example.invalid commit -q -m start || exit 1
cat > $W/first.py <<'PY'
import json, os, pathlib, queue, re, socket, sqlite3, subprocess, sys, threading, time

P, QUIET = pathlib.Path, 12


def say(*a):
    print(*a, flush=True)


def git(folder, *a):
    return subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *a], cwd=folder, check=True, capture_output=True, text=True).stdout


class Session:
    """One agent: its own `gortex mcp` process, started in its checkout."""

    def __init__(self, daemon, cwd):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(daemon.root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'types', 'version': '1'}}, 300)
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
        start = time.time()
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, limit - (time.time() - start)))
            except queue.Empty:
                return {'error': {'message': f'no answer in {limit} s'}}
            if m['id'] == self.n:
                return m

    def tool(self, name, **arguments):
        for _ in range(20):
            m = self.rpc('tools/call', {'name': name, 'arguments': arguments, '_meta': {'cwd': self.cwd}}, 90)
            if 'result' in m and not m['result'].get('isError'):
                return '\n'.join(c.get('text', '') for c in m['result'].get('content') or [])
            time.sleep(1)
        return 'ERROR ' + json.dumps(m.get('error') or m['result'].get('content'))[:300]

    def finds(self, name):
        return re.search(rf'::{name}\b', self.tool('search_symbols', query=name, limit=5, format='json')) is not None

    def callers(self, target):
        """The functions with a link to the target, and the whole answer."""
        text, found = self.tool('get_callers', id=target, depth=1, limit=50, format='json'), {}
        try:
            todo = [json.loads(text)]
        except ValueError:
            return found, text
        while todo:
            x = todo.pop()
            if isinstance(x, dict):
                if x.get('to') == target and x.get('from'):
                    found[re.split('[.:]', x['from'])[-1]] = x.get('origin') or x.get('confidence_label') or '?'
                todo += x.values()
            elif isinstance(x, list):
                todo += x
        return found, text

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary):
        self.root, self.binary = root, binary
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for x in ('home', 'tmp'):
            (root / x).mkdir(parents=True, exist_ok=True)
        self.env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'),
                        GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'), GORTEX_POTION_DOWNLOAD='0')
        self.out = open(root / 'out.txt', 'a')

    def start(self, **more):
        self.p = subprocess.Popen([self.binary, 'daemon', 'start', '--backend-path', str(self.root / 'store.sqlite')], cwd=self.root, env={**self.env, **more},
                                  stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT, start_new_session=True)
        begin = time.time()
        while self.control('status') is None:
            if time.time() - begin > 300 or self.p.poll() is not None:
                say('RESULT BAD: the daemon did not answer\n' + (self.root / 'out.txt').read_text(errors='replace')[-3000:])
                os._exit(1)
            time.sleep(.05)
        return self

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(60)
        try:
            s.connect(str(self.root / 's'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'types'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def busy(self):
        pid, ticks = self.p.pid, 0
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = open(f'/proc/{x}/stat').read().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(x) == pid or int(f[3]) == pid:  # the daemon and what it has started
                ticks += int(f[11]) + int(f[12])
        return ticks / os.sysconf('SC_CLK_TCK')

    def rest(self, limit=420):
        """Waits until nothing has been done for a while."""
        begin = rested = time.time()
        used = self.busy()
        while time.time() - begin < limit:
            time.sleep(1)
            before, used = used, self.busy()
            probe = self.control('probe') or {}
            if used - before > .15 or not (probe.get('ready') and probe.get('enriched')):
                rested = time.time()
            if time.time() - rested > QUIET:
                return
        say(f'  (not at rest after {limit} s)')

    def track(self, folder):
        r = subprocess.run([self.binary, 'track', '--loading-wait', '10m', str(folder)], cwd=folder, env=self.env, stdout=subprocess.DEVNULL, stderr=self.out)
        if r.returncode:
            say('RESULT BAD: could not be tracked')
            os._exit(1)
        self.rest()

    def starts(self):
        """The ids of the methods called start, by class."""
        db = sqlite3.connect(f'file:{self.root}/store.sqlite?mode=ro', uri=True, timeout=60)
        ids = {re.split('::', i)[-1].split('.')[0]: i for i, in db.execute("SELECT id FROM nodes WHERE view_gen = 0 AND name IN ('start', 'Start') AND kind IN ('method', 'function')")}
        db.close()
        return ids

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(120)
        except subprocess.TimeoutExpired:
            os.killpg(self.p.pid, 9)
            self.p.wait()



FOLDER = 'internal/firstlook'
MARK = 'zephyr-both-files'


def put(folder, name, mark, function):
    (folder / FOLDER).mkdir(parents=True, exist_ok=True)
    (folder / FOLDER / name).write_text(f'package firstlook\n\n// {mark}\nfunc {function}() {{}}\n')


def commit(folder, name, mark, function):
    put(folder, name, mark, function)
    git(folder, 'add', f'{FOLDER}/{name}')
    git(folder, 'commit', '-q', '-m', name)


def ask(session, tool, want, **arguments):
    """One request: seconds, right / WRONG / refused, and the text of the reply."""
    begin = time.time()
    m = session.rpc('tools/call', {'name': tool, 'arguments': {**arguments, 'format': 'json'}, '_meta': {'cwd': session.cwd}}, 120)
    took, r = time.time() - begin, m.get('result') or {}
    text = '\n'.join(c.get('text', '') for c in r.get('content') or []) or json.dumps(m.get('error'))
    if 'error' in m or r.get('isError'):
        return took, 'refused', text
    return took, 'right' if all(w in text for w in want) else 'WRONG', text


def after_a_stop(d, wt, title, change, tool, want, **arguments):
    """Stops the daemon, changes something, starts it, and asks at once."""
    d.stop()
    change()
    begin = time.time()
    d.start()
    up = time.time() - begin
    s = Session(d, wt)
    ready = time.time() - begin
    first, kind, text = ask(s, tool, want, **arguments)
    say(f'  {title}: the daemon answers after {up:.1f} s, the session after {ready:.1f} s. First {tool}: {kind} after {first:.2f} s')
    if kind != 'right':
        say('      ' + text[:500].replace('\n', ' '))
    RESULTS.setdefault(title, []).append((kind, first))
    before, again, slowest = {}, kind, 0
    while again != 'right' and time.time() - begin < 600:
        before[again] = before.get(again, 0) + 1
        time.sleep(.5)
        t, again, text = ask(s, tool, want, **arguments)
        slowest = max(slowest, t)
    if before:
        say(f'      asked again every half second: {again} {time.time() - begin:.1f} s after the start; before that '
            + ', '.join(f'{n} times {k}' for k, n in before.items()) + f'; the slowest of the later replies took {slowest:.2f} s')
    s.close()
    d.rest()


def state(d):
    """What the daemon has in its store about worktrees, whether it lives, and the end of its log."""
    alive = d.p.poll() is None
    say(f'      the daemon is alive: {alive}' + ('' if alive else f', exit {d.p.returncode}'))
    if alive:
        say('      ' + ' '.join(x.strip() for x in open(f'/proc/{d.p.pid}/status') if x.startswith(('VmRSS', 'VmHWM', 'Threads'))).replace('\t', ' '))
    db = sqlite3.connect(f'file:{d.root}/store.sqlite?mode=ro', uri=True, timeout=60)
    for sql in ("SELECT checkout_id, admin_name, state, desired_mode, effective_mode, last_error FROM checkouts",
                "SELECT checkout_id, commit_generation_id, dirty_generation_id, route_epoch, state FROM checkout_routes",
                "SELECT generation_id, generation_kind, owner_kind, checkout_id, base_generation_id, state, covered_files, affected_files, published_at - created_at, substr(error, 1, 200) FROM view_generations ORDER BY 1"):
        for row in db.execute(sql):
            say('      | ' + ' '.join(str(x)[:60] for x in row))
    db.close()
    lines = (d.root / 'daemon.log').read_text(errors='replace').splitlines()
    for x in [x for x in lines if re.search('checkout|worktree|WARN|ERROR|warn|error|panic', x)][-60:]:
        say('      > ' + x[:330])


def until_ready(d, wt, want, limit):
    """Asks every second. Says each time when the kind of answer changes."""
    s, begin, last, helped = Session(d, wt), time.time(), None, False
    while True:
        took, kind, text = ask(s, 'search_text', want, query=MARK)
        key = (kind, re.sub('[0-9]+', '#', text)[:160])
        if key != last:
            say(f'      {time.time() - begin:.0f} s: search_text {kind} after {took:.2f} s: ' + ('' if kind == 'right' else text[:400].replace('\n', ' ')))
            last = key
        if kind == 'right':
            break
        if time.time() - begin > limit and not helped:
            helped = True
            t, k, text = ask(s, 'search_symbols', ['committed.go'], query='Committed')
            say(f'      {time.time() - begin:.0f} s: search_symbols {k} after {t:.2f} s: ' + text[:400].replace('\n', ' '))
            state(d)
        if time.time() - begin > 1.6 * limit:
            state(d)
            s.close()
            return False
        time.sleep(1)
    s.close()
    d.rest(900)
    say(f'  worktree ready after {time.time() - begin:.0f} s: one commit and one saved file')
    return True


def scenario(name, app, wt, root, limit, times):
    RESULTS.clear()
    say(f'######## {name}, {app.name}: ' + subprocess.run([binary, 'version'], capture_output=True, text=True).stdout.strip().split('\n')[0])
    say(f'  the project has {len(git(app, "ls-files").splitlines())} files, {len(git(app, "ls-files", "*.go").splitlines())} of them Go')
    d = Daemon(root, binary).start()
    begin = time.time()
    d.track(app)
    d.rest(1500)
    say(f'  indexed after {time.time() - begin:.0f} s')
    git(app, 'worktree', 'add', '-q', '-b', 'work', str(wt))
    commit(wt, 'committed.go', MARK, 'Committed')
    put(wt, 'saved.go', MARK, 'Saved')
    both, nothing = ['committed.go', 'saved.go'], lambda: None
    if not until_ready(d, wt, both, limit):
        say(f'RESULT BAD: the worktree of {app.name} never became ready')
        d.stop()
        return
    for i in range(times):
        after_a_stop(d, wt, 'nothing changed', nothing, 'search_text', both, query=MARK)
    for i in range(times):
        after_a_stop(d, wt, 'a new file committed in the worktree', lambda: commit(wt, f'c{i}.go', f'zephyr-commit-{i}', f'Commit{i}'), 'search_text', [f'c{i}.go'], query=f'zephyr-commit-{i}')
    for i in range(times):
        after_a_stop(d, wt, 'a new file only saved in the worktree', lambda: put(wt, f's{i}.go', f'zephyr-save-{i}', f'Save{i}'), 'search_text', [f's{i}.go'], query=f'zephyr-save-{i}')
    if times > 1:
        after_a_stop(d, wt, 'a commit in the main checkout, the worktree unchanged', lambda: commit(app, 'm.go', 'zephyr-main', 'Main'), 'search_text', both, query=MARK)
        after_a_stop(d, wt, 'a commit in the worktree, then a question for a known name', lambda: commit(wt, 'k1.go', 'zephyr-k1', 'KnownOne'), 'search_symbols', ['Committed'], query='Committed')
        after_a_stop(d, wt, 'a commit in the worktree, then a question for a name that exists nowhere', lambda: commit(wt, 'k2.go', 'zephyr-k2', 'KnownTwo'), 'search_symbols', [], query='QuuxNowhereAtAll')
        after_a_stop(d, wt, 'a commit in the worktree, then explore', lambda: commit(wt, 'k3.go', 'zephyr-k3', 'KnownThree'), 'explore', [], task='where is "zephyr-nowhere-at-all" written and who calls Committed')
    d.stop()
    say(f'---- {name}, {app.name}')
    for title, rows in RESULTS.items():
        say(f'  {title}: ' + ', '.join(f'{k} {t:.2f} s' for k, t in rows))


RESULTS = {}
name, where = sys.argv[1], P(sys.argv[2])
binary = str(where / 'gortex')
scenario(name, where / 'small', where / 'small-wt', where / 'd-small', 150, 1)
scenario(name, where / 'app', where / 'wt', where / 'd', 420, 2)
say('RESULT done')
PY
python3 $W/first.py "$([ $v = old ] && echo v0.64.14 || echo 'new version')" $W
