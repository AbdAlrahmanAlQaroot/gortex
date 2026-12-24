#!/bin/bash
# An upgrade with six open worktrees of a large repository: how long does it take until an agent gets right answers again in
# all of them, and what do questions get in the meantime?
# v0.64.14 indexes this repository in an empty store, with six linked worktrees. Each has one commit: three with 5 changed files,
# three with 40. The last one also has a change that isn't committed. Then the commit below this branch's own one starts
# with the same store. An agent sits in each worktree and asks every 30 seconds whether the new function of its commit is found and its
# caller listed, and the same for a function that nobody changed. On the second machine, the main checkout has a changed file.
# After that the first work: a file is saved in each worktree at the same moment. Is it noticed when there are only questions about
# symbols, and how long does it take after a text search in each worktree until everything is right?
set -uo pipefail
export BEGIN=$(date +%s)
work=${RUNNER_TEMP:-/tmp}/load
mkdir -p "$work"
py=python3
go mod download
new=$(git rev-parse HEAD^) old=v0.64.14
git fetch -q --no-tags origin "refs/tags/$old:refs/tags/$old" 2> /dev/null
main=clean
[ "${PART:-1}" = 2 ] && main=changed
for version in "$old" "$new"; do
  git cat-file -e "$version^{commit}" || { echo "RESULT BAD $version is not there"; exit 1; }
done
echo "first $old, then $new, main checkout: $main, $(nproc) processors, $(free -g | awk '/^Mem/ {print $2}') GiB, $(df -h --output=avail "$work" | tail -1 | tr -d ' ') free"
cat > "$work/load.py" <<'PY'
import base64, collections, gzip, json, os, pathlib, queue, re, shutil, socket, sqlite3, struct, subprocess, sys, threading, time

P = pathlib.Path
MINI = bool(os.environ.get('MINI'))
# Seconds the daemon has to rest, seconds between two rounds of questions, seconds a question may take.
QUIET, EVERY, PATIENCE = (10, 4, 45) if MINI else (120, 30, 45)
# Seconds with questions about symbols only, after every worktree got a new file from an editor.
ONLY_SYMBOLS = 40 if MINI else 180
# How many files each worktree's commit changes.
SIZES = (3, 8, 3, 8, 3, 8) if MINI else (5, 40, 5, 40, 5, 40)
# A function that no worktree changes, and the function of another package that calls it; their files stay as they are.
OLD = ('ValidSlug', 'scanWorkspaceField')
UNTOUCHED = ('internal/config/slug.go', 'internal/config/slug_migration.go', 'internal/daemon/servers.go')
# Everything has to be printed before the machine is taken away.
END = float(os.environ['BEGIN']) + 170 * 60
Answer = collections.namedtuple('Answer', 'kind hints text took')


def say(*a, **kw):
    print(*a, flush=True, **kw)


class Session:
    """One agent: its own `gortex mcp` process, started in its worktree."""

    def __init__(self, d, cwd, name):
        self.n, self.replies, self.cwd, self.gone, self.refused = 0, queue.Queue(), str(cwd), False, ''
        self.errors = open(d.root / f'{name}.err', 'a')
        self.p = subprocess.Popen([d.binary, 'mcp'], cwd=cwd, env=d.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=self.errors, text=True, encoding='utf-8', bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        m = self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'load-check', 'version': '1'}})
        if 'result' in m:
            self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
        else:
            self.refused = json.dumps(m.get('error', m))

    def problem(self):
        return self.refused or ('the session ended' if self.gone or self.p.poll() is not None else '')

    def read(self):
        for text in self.p.stdout:
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                self.replies.put(m)
        self.gone = True
        self.replies.put({'id': None})

    def send(self, m):
        try:
            self.p.stdin.write(json.dumps(m) + '\n')
            self.p.stdin.flush()
        except (OSError, ValueError):
            self.gone = True

    def rpc(self, method, params):
        self.n += 1
        start = time.perf_counter()
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, PATIENCE - (time.perf_counter() - start)))
            except queue.Empty:
                return {'error': {'code': 0, 'message': f'no answer in {PATIENCE} s'}}
            if m['id'] is None:
                return {'error': {'code': 0, 'message': 'the session ended'}}
            if m['id'] == self.n:
                return m

    def tool(self, name, **arguments):
        """(outcome, body, envelope): outcome is ok or error."""
        # The folder is named in every call: this program is the parent of all sessions and sits in none of the worktrees.
        m = self.rpc('tools/call', {'name': name, 'arguments': arguments, '_meta': {'cwd': self.cwd}})
        if 'error' in m:
            return 'error', m['error'], {}
        r = m['result']
        body = '\n'.join(c.get('text', '') for c in r.get('content', []))
        try:
            body = json.loads(body)
        except ValueError:
            pass
        return 'error' if r.get('isError') else 'ok', body, r.get('_meta') or {}

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(20)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            self.p.kill()
        self.errors.close()


class Daemon:
    """The daemon of one home folder; the two versions run in it one after the other, with the same store."""

    def __init__(self, root):
        self.root = root
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for name in ('GOCACHE', 'GOMODCACHE', 'GOPATH'):
            self.env[name] = subprocess.run(['go', 'env', name], capture_output=True, text=True, check=True).stdout.strip()
        for folder in ('home', 'tmp'):
            (root / folder).mkdir(parents=True, exist_ok=True)
        home, tmp = str(root / 'home'), str(root / 'tmp')
        self.env.update({k: home for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update({k: tmp for k in ('TMPDIR', 'TMP', 'TEMP')})
        self.env.update(GORTEX_DAEMON_SOCKET=str(root / 'd.sock'), GORTEX_DAEMON_PIDFILE=str(root / 'd.pid'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_AUTOSTART='0', GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n')

    def start(self, binary, name):
        self.binary, self.name, self.ready, self.enriched = binary, name, None, None
        self.log = self.root / f'stdout-{name}.txt'
        self.out = open(self.log, 'a')
        self.since = time.time()
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.root / 'store.sqlite')], cwd=self.root, env=self.env,
                                  stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        while self.control('probe') is None:
            if time.time() - self.since > 1800 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.5)
        self.answered = time.time() - self.since

    def fail(self, why):
        say('RESULT not valid:', why, '\n'.join(self.log.read_text(errors='replace').split('\n')[-25:]))
        os._exit(1)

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

    def busy(self):
        """Processor seconds that the daemon and the programs it started have used so far."""
        ticks = 0
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = open(f'/proc/{x}/stat').read().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(x) == self.p.pid:
                ticks += sum(map(int, f[11:15]))
            elif int(f[1]) == self.p.pid:
                ticks += int(f[11]) + int(f[12])
        return ticks / os.sysconf('SC_CLK_TCK')

    def counters(self):
        """(bytes written so far, processor seconds so far, memory in use in KiB, largest memory in KiB)"""
        folder = f'/proc/{self.p.pid}'
        written = int(re.search(r'^write_bytes: (\d+)', open(f'{folder}/io').read(), re.M)[1])
        f = open(f'{folder}/stat').read().rsplit(')', 1)[1].split()
        memory = dict(re.findall(r'^(VmRSS|VmHWM):\s+(\d+)', open(f'{folder}/status').read(), re.M))
        return written, (int(f[11]) + int(f[12])) / os.sysconf('SC_CLK_TCK'), int(memory.get('VmRSS', 0)), int(memory.get('VmHWM', 0))

    def stop(self):
        """Stops the daemon and returns how many seconds that took."""
        start = time.time()
        try:
            subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=900)
            self.p.wait(600)
        except subprocess.TimeoutExpired:
            say('RESULT the daemon did not stop by itself:', self.name)
            self.p.kill()
            self.p.wait()
        self.out.close()
        return time.time() - start


class Watch(threading.Thread):
    """Once a second the store's log file and the daemon's counters, every other second the layers and what each worktree is served from."""

    def __init__(self, d):
        super().__init__(daemon=True)
        self.d, self.store, self.stop, self.error = d, str(d.root / 'store.sqlite'), threading.Event(), ''
        self.rows, self.layers, self.routes, self.base, self.free = [], {}, {}, [], shutil.disk_usage(d.root).free
        self.start()

    def log(self):
        """(size of the log file, bytes in use, bytes of them already copied to the store), the last two from the log's index"""
        try:
            size = os.path.getsize(self.store + '-wal')
            with open(self.store + '-shm', 'rb') as f:
                head = f.read(100)
            page, used = struct.unpack_from('<HI', head, 14)
            copied, = struct.unpack_from('<I', head, 96)
        except (OSError, struct.error):
            return 0, 0, 0
        frame = (65536 if page == 1 else page) + 24
        return size, used * frame, copied * frame

    def run(self):
        db, n = None, 0
        while not self.stop.wait(1):
            now, n = time.time(), n + 1
            try:
                self.rows.append((round(now, 1), *self.log(), os.path.getsize(self.store), *self.d.counters()))
                self.free = min(self.free, shutil.disk_usage(self.d.root).free)
            except (OSError, TypeError):
                pass
            if n % 2:
                continue
            try:
                db = db or sqlite3.connect(f'file:{self.store}?mode=ro', uri=True, timeout=5)
                layers = db.execute('SELECT g.generation_id, g.generation_kind, g.state, g.tree_oid, coalesce(g.base_generation_id, 0), g.error, c.root_path'
                                    ' FROM view_generations g LEFT JOIN checkouts c ON c.checkout_id = g.checkout_id').fetchall()
                routes = db.execute('SELECT c.root_path, r.state, coalesce(r.commit_generation_id, 0), coalesce(r.dirty_generation_id, 0)'
                                    ' FROM checkout_routes r JOIN checkouts c ON c.checkout_id = r.checkout_id').fetchall()
                base = db.execute('SELECT coalesce(max(active_generation_id), 0) FROM dedicated_graphs').fetchone()[0]
            except sqlite3.Error as e:
                self.error = f'{e} at {now - self.d.since:.0f} s'
                if db:
                    db.close()
                db = None
                continue
            for number, kind, state, tree, over, error, path in layers:
                layer = self.layers.setdefault(number, {'kind': kind, 'where': P(path).name if path else '-', 'tree': tree, 'over': over, 'error': '', 'states': {}})
                layer['states'].setdefault(state, now)
                layer['error'] = error or layer['error']
            for number in set(self.layers) - {x[0] for x in layers}:
                self.layers[number]['states'].setdefault('removed', now)
            for path, *route in routes:
                history = self.routes.setdefault(P(path).name, [])
                if not history or history[-1][1] != route:
                    history.append((now, route))
            if not self.base or self.base[-1][1] != base:
                self.base.append((now, base))
        if db:
            db.close()


SAYS = ('fallback_reason', 'base_changed', 'stale', 'missing', 'index_frozen', 'worktree_mismatch', 'extractor_stale_langs', 'relations_pending', 'background_state',
        'warming', 'pending_file_count', 'degraded_capabilities', 'data_state', 'incomplete', 'index_warning', 'stale_files', 'warmup_incomplete')


def warnings(fields):
    """The fields that say that something may be missing."""
    found = set()
    for k, v in fields.items() if isinstance(fields, dict) else ():
        if k in ('exact', 'complete', 'fresh') and v is False or k in SAYS and v not in (None, False, '', 0, [], {}) or k == 'graph_freshness' and v not in (None, '', 'fresh'):
            found.add(f'{k}={v}' if isinstance(v, (str, bool)) else k)
    return found


def hints(body, envelope):
    """What an answer says about its own gaps. Most agents see only the body, so what is only in the envelope is marked."""
    if isinstance(body, dict):
        own = warnings(body) | warnings(body.get('freshness'))
    else:
        own = {'text'} if re.search(r'partial|incomplete|pending|stale|warming|building', str(body)) else set()
    outer = warnings(envelope) | warnings(envelope.get('freshness'))
    return frozenset(own | {f'envelope {x}' for x in outer - own})


class Worktree:
    """A worktree with an agent in it, who asks the same questions in every round. A question without a caller is a text search."""

    def __init__(self, name, path, questions, size=0, tree='', judged=True):
        self.name, self.path, self.questions, self.size, self.tree, self.judged, self.session = name, path, questions, size, tree, judged, None

    def reset(self, d):
        self.d, self.session, self.sessions, self.rounds, self.trouble = d, None, 0, [], ''

    def asked(self):
        return [q for q in self.questions if q[2] or self.d.text]

    def round(self):
        begin, answers = time.time() - self.d.since, {}
        try:
            if self.session is None or self.session.problem():
                self.close()
                self.session = Session(self.d, self.path, f'{self.d.name}-{self.name}')
                self.sessions += 1
            for question, function, caller in self.asked():
                answers[question] = self.look(function, caller)
                if answers[question].kind == 'no answer':
                    break
        except Exception as e:
            self.trouble = f'{type(e).__name__}: {e}'
        self.rounds.append((begin, time.time() - self.d.since, answers))

    def look(self, function, caller):
        """Is the function found by its name, and is its caller listed? Without a caller: does a text search find its first line?"""
        start = time.perf_counter()

        def answer(kind, body, envelope):
            return Answer(kind, hints(body, envelope), body if isinstance(body, str) else json.dumps(body), time.perf_counter() - start)

        def failed(body):
            text = body if isinstance(body, str) else json.dumps(body)
            if 'no answer in' in text or 'the session ended' in text:
                return answer('no answer', body, {})
            waits = re.search(r'retry|try again|loading|rebuil|building|being built|restored|busy|not ready|pending|abandoned|warm' + ('' if caller else '|unavailable|nothing indexes'), text, re.I)
            return answer('refused' if waits else 'error', body, {})

        if self.session.refused:
            return failed(self.session.refused)
        if not caller:
            outcome, body, envelope = self.session.tool('search', operation='text', query=function, output={'format': 'json'})
            return failed(body) if outcome != 'ok' else answer('right' if f'{function}() int' in json.dumps(body) else 'text not found', body, envelope)
        outcome, body, envelope = self.session.tool('search', operation='symbols', query=function, output={'format': 'json'})
        if outcome != 'ok':
            return failed(body)
        hit = re.search(rf'"([^"]*)::{function}"', json.dumps(body))
        if not hit:
            return answer('not found', body, envelope)
        outcome, body, envelope = self.session.tool('relations', operation='callers', target={'symbol': f'{hit[1]}::{function}'}, options={'depth': 1, 'limit': 20}, output={'format': 'json'})
        if outcome != 'ok':
            return failed(body)
        return answer('right' if re.search(rf'::{caller}\b', json.dumps(body)) else 'caller missing', body, envelope)

    def complete(self, answers):
        return len(answers) == len(self.asked()) and all(a.kind == 'right' for a in answers.values())

    def right(self, n):
        """Whether the last n rounds were right."""
        return len(self.rounds) >= n and all(self.complete(answers) for _, _, answers in self.rounds[-n:])

    def times(self):
        """(end of the first right round, end of the first round after which every round was right)"""
        first = next((end for _, end, answers in self.rounds if self.complete(answers)), None)
        good = None
        for _, end, answers in reversed(self.rounds):
            if not self.complete(answers):
                break
            good = end
        return first, good

    def close(self):
        if self.session:
            self.session.close()
        self.session = None


def git(d, cwd, *a):
    return subprocess.run(['git', *a], cwd=cwd, env=d.env, check=True, capture_output=True, text=True, encoding='utf-8').stdout


def go_files(d, tree):
    """Go files that are long enough to change them in several places; no generated ones, no tests, no C."""
    found = []
    for n in git(d, tree, 'ls-files', 'internal').split('\n'):
        if n.endswith('.go') and not n.endswith('_test.go') and 'testdata/' not in n and n not in UNTOUCHED:
            data = (tree / n).read_bytes()
            if data.count(b'\n') >= 80 and b'Code generated' not in data and b'import "C"' not in data:
                found.append(n)
    return sorted(found)


def append(path, text):
    with open(path, 'a', encoding='utf-8', newline='\n') as f:
        f.write(text)


def pair(function, caller):
    """Go code of a function and of another one that calls it."""
    return f'\nfunc {function}() int {{\n\treturn 0\n}}\n\nfunc {caller}() int {{\n\treturn {function}() + 1\n}}\n'


def commit(d, tree, i, size):
    """One commit with `size` changed files in this worktree; returns its tree, a new function and the function that calls it."""
    names = go_files(d, tree)
    edited = names[(len(names) * 12 // 13 - 3 * i) % len(names)]
    others = [n for n in names if n != edited]
    chosen = list(dict.fromkeys(others[(k * len(others) // (size - 1) + 7 * i) % len(others)] for k in range(size - 1)))
    for k, n in enumerate(chosen):
        rows = (tree / n).read_text(encoding='utf-8').rstrip('\n').split('\n')
        for h in (4, 3, 2, 1):
            rows.insert(h * len(rows) // 5, f'// load check {h}')
        rows += ['', f'func LoadCheckB{i}F{k}() int {{', f'\treturn {k}', '}', '']
        (tree / n).write_text('\n'.join(rows), encoding='utf-8', newline='\n')
    function, caller = f'ProbeE{i}N0', f'ProbeE{i}N1'
    append(tree / edited, pair(function, caller))
    git(d, tree, 'add', '-A')
    git(d, tree, 'commit', '-q', '-m', 'the branch')
    changed = git(d, tree, 'diff', '--name-only', 'HEAD~1', 'HEAD').split()
    assert len(changed) == size, f'{len(changed)} changed files instead of {size}'
    return git(d, tree, 'rev-parse', 'HEAD^{tree}').strip(), function, caller


def loose(d, tree, i):
    """A change that isn't committed, in a file that the commit doesn't change."""
    changed = git(d, tree, 'diff', '--name-only', 'HEAD~1', 'HEAD').split()
    names = [n for n in go_files(d, tree) if n not in changed]
    function, caller = f'OpenE{i}N0', f'OpenE{i}N1'
    append(tree / names[len(names) // 3], pair(function, caller))
    return function, caller


def follow(d, everyone, limit):
    """Rounds of questions until everything is right and the daemon has rested, or until the limit. Says how it ended."""
    judged = [w for w in everyone if w.judged]
    worked = unready = shown = time.time()
    while True:
        # When all is right and the daemon doesn't work, the questions get rare, so that they don't keep it from resting.
        begin = time.time()
        settled = all(w.right(4) for w in judged) and begin - max(worked, unready) > EVERY / 2
        asking = [threading.Thread(target=w.round) for w in everyone]
        for t in asking:
            t.start()
        for t in asking:
            t.join()
        if d.p.poll() is not None:
            return 'the daemon ended by itself'
        time.sleep(1 if MINI else 2)
        start, begun = time.time(), d.busy()
        at, used = start, begun
        until = max(begin + EVERY, at + EVERY / 2) if not settled else at + QUIET * 1.2
        while time.time() < until:
            time.sleep(1 if MINI else 3)
            before, earlier, at, used = used, at, time.time(), d.busy()
            probe = d.control('probe') or {}
            # A short look for changes in the worktrees isn't work.
            if (used - before) / (at - earlier) > .5 or at - start > 8 and (used - begun) / (at - start) > .2:
                worked = at
            d.ready = d.ready or (at - d.since if probe.get('ready') else None)
            d.enriched = d.enriched or (at - d.since if probe.get('enriched') else None)
            if not (probe.get('ready') and probe.get('enriched')):
                unready = at
            if settled and at - max(worked, unready) > QUIET:
                break
        now = time.time()
        if not MINI and now - shown > 300:
            shown = now
            say(f'  {(now - d.since) / 60:.0f} min: right now in {sum(w.right(1) for w in judged)} of {len(judged)}, disk {shutil.disk_usage(d.root).free >> 30} GiB free')
        rests, quiet = now - max(worked, unready), now - worked
        if all(w.right(2) for w in judged) and (rests > QUIET or quiet > 5 * QUIET):
            return 'at rest'
        if quiet > 10 * QUIET:
            return 'at rest without being right'
        if now - d.since > limit:
            return 'out of time'


def work(d, everyone, limit):
    """A new function is saved in every worktree at the same moment. For a while there are only questions about symbols, then text searches too.
    Returns when the save was noticed without a text search (seconds per worktree), when the text searches began, and how it ended."""
    judged = [w for w in everyone if w.judged]
    coming = []
    for i, w in enumerate(judged, 1):
        changed = git(d, w.path, 'diff', '--name-only', 'HEAD~1').split()
        names = [n for n in go_files(d, w.path) if n not in changed]
        coming.append((w, w.path / names[(len(names) // 2 + 5 * i) % len(names)], f'SavedE{i}N0', f'SavedE{i}N1'))
    for w in everyone:
        w.rounds = []
    for w, path, function, caller in coming:
        append(path, pair(function, caller))
        w.questions += [('saved function', function, caller), ('text search', function, None)]
    begin = time.time()
    while time.time() - begin < ONLY_SYMBOLS:
        start = time.time()
        asking = [threading.Thread(target=w.round) for w in everyone]
        for t in asking:
            t.start()
        for t in asking:
            t.join()
        time.sleep(max(1, start + EVERY / 2 - time.time()))
    noticed = {w.name: None if w.times()[1] is None else w.times()[1] - (begin - d.since) for w in judged}
    d.text, asked = True, time.time()
    return begin, noticed, asked, follow(d, everyone, asked - d.since + limit)


def after(x):
    return 'never' if x is None else f'{x:.0f} s'


WORDS = ('claimed dedicated base source plan', 'committed base', 'no shadow slot', 'WAL headroom', 'still-referenced', 'commit layer', 'withdraw generation',
         'dirty slot plan', 'slow build admission', 'shadow-swap decision', 'dedicated base', 'checkout registered', 'warmup phase done', 'extractor version', 'schema migration')
SHORT = {'indexer: shadow-swap decision': ('files', 'shadow_taken', 'skip_cause', 'shadow_waited', 'shadow_active', 'derived_generation'),
         'checkout coordinator: dirty slot plan': ('checkout', 'commit_slot')}


def log_lines(d):
    for text in open(d.log, errors='replace'):
        try:
            o = json.loads(text)
        except ValueError:
            continue
        if isinstance(o, dict) and 'ts' in o and 'msg' in o:
            yield text, o


def timeline(d, since, zero):
    """The log lines since `since` that say what was built when, and what stopped it; the times count from `zero`."""
    route, n, stops, disk, loud = [], 0, 0, 0, collections.Counter()
    for text, o in log_lines(d):
        if o['ts'] < since:
            continue
        stops += 'paused for WAL headroom' in o['msg']
        disk += 'no shadow slot' in o['msg']
        if o.get('level') in ('warn', 'error', 'dpanic', 'panic', 'fatal'):
            loud[f"{o['level']} {o['msg'][:120]}"] += 1
        if 'claimed dedicated base source plan' in o['msg']:
            route.append(f"{o.get('route')} at {(o['ts'] - zero) / 60:.1f} min ({o.get('reason') or 'no reason given'})")
        if not any(w in text for w in WORDS) or n >= 300:
            continue
        n += 1
        fields = SHORT.get(o['msg']) or [k for k in o if k not in ('ts', 'level', 'msg', 'caller', 'logger', 'stacktrace', 'repo')]
        say(f"  {(o['ts'] - zero) / 60:7.2f} min | {o['msg'][:110]} |", ' '.join(f'{k}={o[k]}' for k in fields if o.get(k) not in (None, '', 0, False))[:300])
    say('warnings and errors in the log:', '; '.join(f'{n} x {m}' for m, n in loud.most_common(25)) or 'none')
    return '; '.join(route) or 'not in the log', stops, disk


def pack(name, data):
    packed = base64.b64encode(gzip.compress(data)).decode()
    say(f'PACKED {name} {len(data)} {len(packed)}')
    for k in range(0, len(packed), 8000):
        say('GZ ' + packed[k:k + 8000])
    say('PACKED end')


def reason(a):
    if a.kind in ('refused', 'error'):
        code, phase = re.search(r'"(?:error_)?code": "([a-z_]+)"', a.text), re.search(r'"(?:phase|reason)": "([^"]+)"', a.text)
        return code[1] + (f', {phase[1]}' if phase else '') if code else re.sub(r'\d+', 'N', a.text)[:100]
    return ', '.join(sorted(a.hints)) or 'no hint'


def judge(a, usual):
    """The kind of an answer. A hint that right answers at rest carry too says nothing."""
    if a.kind in ('right', 'refused', 'no answer'):
        return a.kind
    extra = a.hints - usual
    if a.kind == 'error' or not extra:
        return 'wrong without a hint'
    return 'incomplete and says so' if any(not h.startswith('envelope ') for h in extra) else 'incomplete, says so only in the envelope'


KINDS = ('right', 'incomplete and says so', 'incomplete, says so only in the envelope', 'refused', 'no answer', 'wrong without a hint')


def report(d, watch, everyone, title, since, zero, ended, old, usual):
    """What happened since `since`; the times count from `zero`. Returns the numbers."""
    judged, shift = [w for w in everyone if w.judged], zero - d.since
    rows = [x for x in watch.rows if x[0] >= since]
    begin, end = (rows[0], rows[-1]) if rows else ((0,) * 9,) * 2
    if not shift:
        begin = (0,) * 9
    say(f'{title}: ended after {(time.time() - zero) / 60:.1f} minutes: {ended}')
    route, stops, disk = timeline(d, since, zero)
    say('layers since then, in minutes')
    new = {number: x for number, x in sorted(watch.layers.items()) if number > old}
    for number, x in list(new.items())[:80]:
        say(f"  {number} {x['kind']} {x['where']} over {x['over']} |", ', '.join(f'{state} {(t - zero) / 60:.2f}' for state, t in x['states'].items()), x['error'][:200])
    earlier = {number: x for number, x in watch.layers.items() if number <= old}
    gone = sorted((x['states']['removed'] - zero) / 60 for x in earlier.values() if x['states'].get('removed', 0) >= since)
    say(f'layers from before: {len(earlier)}, removed meanwhile {len(gone)}', f'(minutes {gone[0]:.1f} to {gone[-1]:.1f})' if gone else '')
    say('published base:', ', '.join(f'{base} from {(t - zero) / 60:.2f}' for t, base in watch.base), '| last error of the reader:', watch.error or 'none')
    for where, history in sorted(watch.routes.items()):
        say(f'  {where} is served from (state, commit layer, layer of open changes):', '; '.join(f'{(t - zero) / 60:.2f} min {state} {a} {b}' for t, (state, a, b) in history[-25:]))
    calm = {h for w in everyone for _, _, answers in w.rounds[-2:] for a in answers.values() if a.kind == 'right' for h in a.hints}
    # What does an empty answer look like when nothing is being built? Its hints say nothing about a gap.
    nothing = [judged[0].look('NoSuchFunctionAnywhere', 'Nobody')] + ([judged[0].look('NoSuchFunctionAnywhere', None)] if d.text else []) if ended == 'at rest' else []
    usual = frozenset(calm or usual).union(*(x.hints for x in nothing))
    say('hints that answers at rest carry too:', ', '.join(sorted(usual)) or 'none')
    for x in nothing:
        say('for comparison, a function that does not exist, at rest:', x.kind, '|', judge(x, usual), '|', x.text[:400])
    counts, samples, took = collections.Counter(), {}, []
    for w in everyone:
        last, shown = None, 0
        for start, finish, answers in w.rounds:
            start = start - shift
            for question, a in answers.items():
                kind = judge(a, usual)
                counts[w.judged, kind] += 1
                if a.kind == 'right':
                    took.append(a.took)
                else:
                    key = kind, question, a.kind, reason(a)
                    samples.setdefault(key, [0, w.name, start, start, a.text])
                    samples[key][0] += 1
                    samples[key][3] = start
            text = '; '.join(f'{question}: {a.kind}' + ('' if a.kind == 'right' else f' ({reason(a)})') for question, a in answers.items()) or 'nothing asked'
            if text != last:
                shown += 1
                if shown <= 40:
                    say(f'  {w.name} from {start / 60:.1f} min: {text}')
            last = text
        if w.trouble:
            say(f'RESULT trouble of the check in {w.name}: {w.trouble}')
    say('answers that were not right: number, kind, question, what was missing, what the answer said, from minute, to minute, first in')
    for (kind, question, missing, why), (n, where, start, finish, text) in sorted(samples.items(), key=lambda x: (-KINDS.index(x[0][0]), -x[1][0])):
        say(f'  {n} | {kind} | {question} | {missing} | {why} | {start / 60:.1f} | {finish / 60:.1f} | {where}')
        if kind.startswith(('wrong', 'incomplete')):
            say('     ', text[:900])
    minutes = {}
    for t, size, used, *_ in rows:
        minutes.setdefault(int((t - zero) // 60), []).append((size, used))
    say('largest log per minute, MiB in use/size of the file:', ' '.join(f'{m}:{max(x[1] for x in v) >> 20}/{max(x[0] for x in v) >> 20}' for m, v in sorted(minutes.items())))

    times = {w.name: tuple(None if x is None else x - shift for x in w.times()) for w in everyone}
    good = [times[w.name][1] for w in judged]
    total = None if None in good else max(good)
    for w in everyone:
        say(f'RESULT {title} | {w.name}, {w.size} files | first right after {after(times[w.name][0])}, right for good after {after(times[w.name][1])} | sessions {w.sessions}')
    commits = [x for x in new.values() if x['kind'] == 'commit' and any(x['tree'] == w.tree for w in judged)]
    kinds = collections.Counter(x['kind'] for x in new.values())
    lost = collections.Counter(x['kind'] for x in new.values() if 'ready' not in x['states'])
    took.sort()
    say(f'RESULT {title} | all six right for good after {after(total)} | {ended}'
        + (f' | daemon answered after {d.answered:.1f} s, ready {after(d.ready)}, enriched {after(d.enriched)}' if not shift else '')
        + f' | commit layers of the six started {len(commits)}, lost {sum("ready" not in x["states"] for x in commits)}; all layers started {dict(kinds)}, never ready {dict(lost)}'
        f' | builds stopped for the log {stops}, without a memory slot {disk} | written {end[5] - begin[5] >> 20} MiB | processor {end[6] - begin[6]:.0f} s | log at most {max((x[2] for x in rows), default=0) >> 20} MiB in use,'
        f' file {max((x[1] for x in rows), default=0) >> 20} MiB | memory at most {(max((x[7] for x in rows), default=0) if shift else end[8]) >> 10} MiB | store {end[4] >> 20} MiB | disk at least {watch.free >> 30} GiB free'
        f' | a right answer took {took[len(took) // 2] if took else 0:.2f} s in the middle, {took[-1] if took else 0:.1f} s at most | base: {route}')
    say(f'RESULT {title} | answers in the six worktrees:', ', '.join(f'{kind} {counts[True, kind]}' for kind in KINDS), '| in the main checkout:', ', '.join(f'{kind} {counts[False, kind]}' for kind in KINDS))
    return {'total': total, 'ended': ended, 'wrong': counts[True, KINDS[-1]] + counts[False, KINDS[-1]], 'usual': usual, 'last': max(watch.layers, default=old),
            'commits': len(commits), 'log': any(x[2] for x in rows)}


def phase(d, binary, name, everyone, limit, track, old, usual, more=0):
    """One version from its start until everything is right and at rest. With `more` (seconds) the first work follows. Returns the numbers."""
    say(f'######## {name} starts ({time.strftime("%T", time.gmtime())}), limit {limit / 60:.0f} minutes')
    d.start(binary, name)
    d.text = False
    for w in everyone:
        w.reset(d)
    watch, tracking = Watch(d), None
    if track:
        tracking = subprocess.Popen([binary, 'track', '--loading-wait', '90m', str(track)], cwd=track, env=d.env, stdin=subprocess.DEVNULL, stdout=d.out, stderr=d.out)
        # The agents come when the repository is known.
        while not (d.control('probe') or {}).get('tracked_repos') and time.time() - d.since < 120 and not tracking.poll():
            time.sleep(.2)
        if tracking.poll():
            d.fail('the repository could not be tracked')
    ended = follow(d, everyone, limit)
    if tracking and tracking.poll():
        d.fail(f'the repository could not be tracked: {tracking.poll()}')
    title, rounds = ('small project, ' if MINI else '') + name, [(w.name, 'start', w.rounds) for w in everyone]
    found = report(d, watch, everyone, title, d.since, d.since, ended, old, usual)
    if more and d.p.poll() is None:
        say(f'######## {name}, first work ({time.strftime("%T", time.gmtime())}): a new function is saved in each worktree, only questions about symbols for {ONLY_SYMBOLS} s, then text searches too')
        begin, noticed, asked, ended = work(d, everyone, min(more, 5400) if MINI else max(300, min(more, END - 300 - time.time())))
        rounds += [(w.name, 'first work', w.rounds) for w in everyone]
        # Everything counts from the text searches on, so the minutes before them are negative.
        first = report(d, watch, everyone, title + ', first work', begin, asked, ended, found['last'], found['usual'])
        fast = [x for x in noticed.values() if x is not None]
        say(f'RESULT {title}, first work | the saved file is noticed without a text search in {len(fast)} of {len(noticed)} worktrees', f'(after {max(fast):.0f} s)' if fast else '',
            f'within {ONLY_SYMBOLS} s | text searches from then on: all six right for good {after(first["total"])} later')
        found['work'], found['work wrong'], found['noticed'] = first['total'], first['wrong'], len(fast)
        found['saved'] = None if first['total'] is None else first['total'] + asked - begin
    for w in everyone:
        w.close()
    watch.stop.set()
    watch.join()
    if not MINI:
        rows = 'time,log_file,log_used,log_copied,store,written,processor,memory,memory_max\n' + ''.join(','.join(map(str, x)) + '\n' for x in watch.rows)
        pack(f'samples-{name}', rows.encode())
        answers = [(where, part, round(begin, 1), round(finish, 1), {q: (a.kind, sorted(a.hints), round(a.took, 2)) for q, a in answers.items()}) for where, part, some in rounds for begin, finish, answers in some]
        pack(f'answers-{name}', json.dumps(answers).encode())
        text = d.log.read_bytes()
        if len(text) > 60_000_000:
            often = {m for m, _ in collections.Counter(o['msg'] for _, o in log_lines(d)).most_common(5)}
            text = ''.join(t for t, o in log_lines(d) if o['msg'] not in often).encode()
        pack(f'log-{name}', text)
    say(f'{title}: stopped within {d.stop():.0f} s')
    return found | {'trouble': [w.trouble for w in everyone if w.trouble], 'limit': limit}


def main():
    root, old, new, label, changed = P(sys.argv[1]).resolve() / 'run', sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == 'changed'
    root.mkdir(parents=True)
    d, primary, everyone = Daemon(root), root / 'repo', []
    git(d, root, 'clone', '-q', '--no-hardlinks', os.getcwd(), str(primary))
    if MINI:
        git(d, primary, 'rm', '-q', '-r', '--', '.', ':!go.mod', ':!internal/daemon', ':!internal/config')
        git(d, primary, 'commit', '-q', '-m', 'small')
    for i, size in enumerate(SIZES, 1):
        path = root / f'tree{i}'
        git(d, primary, 'worktree', 'add', '-q', '-b', f'load-{i}', str(path), 'HEAD')
        tree, function, caller = commit(d, path, i, size)
        questions = [('new function', function, caller), ('old function', *OLD)]
        if i == len(SIZES):
            questions.append(('not committed', *loose(d, path, i)))
        everyone.append(Worktree(path.name, path, questions, size, tree))
    if changed:
        append(primary / go_files(d, primary)[1], '\nfunc NotCommitted() int {\n\treturn 1\n}\n')
    everyone.append(Worktree('main checkout', primary, [('old function', *OLD)], judged=False))
    say('main checkout:', git(d, primary, 'status', '--porcelain').strip() or 'clean', '| last worktree:', git(d, everyone[-2].path, 'status', '--porcelain').strip())

    v = phase(d, old, 'v0.64.14', everyone, 300 if MINI else 3000, primary, 0, frozenset())
    if MINI and (v['total'] is None or v['commits'] < len(SIZES) or not v['log'] or v['trouble']):
        say(f'RESULT not valid: the self-test did not see everything: {v}')
        os._exit(1)
    # Half an hour stays for the first work after the upgrade.
    limit = 300 if MINI else max(600, min(5400, END - 1800 - time.time()))
    n = phase(d, new, label, everyone, limit, None, v['last'], v['usual'], 300 if MINI else 5400)
    if MINI and (not n['log'] or n['trouble']):
        say(f'RESULT not valid: the self-test did not see everything after the upgrade: {n}')
        os._exit(1)
    ratio, share = (x / v['total'] if x and v['total'] else None for x in (n['total'], n.get('work')))
    say(f"RESULT machine | {'small project | ' if MINI else ''}main checkout {'changed' if changed else 'clean'} | V {after(v['total'])} ({v['ended']}) | N {after(n['total'])} ({n['ended']}, limit {limit / 60:.0f} minutes)"
        f" | N / V {'not known' if ratio is None else f'{ratio:.2f}'} | answers after the upgrade that are wrong without a hint: {n['wrong']} (before: {v['wrong']})"
        f" | first work: a save is noticed without a text search in {n.get('noticed')} of 6, W {after(n.get('work'))} from the text searches on, {after(n.get('saved'))} from the save on, W / V {'not known' if share is None else f'{share:.2f}'}, answers that are wrong without a hint {n.get('work wrong')}")


main()
PY
for version in "$old" "$new"; do
  dir=$work/$version; mkdir -p "$dir"
  git worktree add -q --detach "$dir/src" "$version" && (cd "$dir/src" && go mod download && go build -o "$dir/gortex.exe" ./cmd/gortex 2> "$dir/build.txt") || { tail -20 "$dir/build.txt"; echo "RESULT BAD build of $version"; exit 1; }
  git worktree remove --force "$dir/src"
done
# The same steps in a small project first, so that a mistake of this script shows after a few minutes.
echo "######## small project ($(date -u +%T))"
MINI=1 "$py" "$work/load.py" "$work/small" "$work/$old/gortex.exe" "$work/$new/gortex.exe" "$new" "$main" || { echo "RESULT BAD self-test"; exit 1; }
rm -rf "$work/small"
echo "######## large project ($(date -u +%T))"
"$py" "$work/load.py" "$work/large" "$work/$old/gortex.exe" "$work/$new/gortex.exe" "$new" "$main" || { echo "RESULT BAD the large project did not finish"; exit 1; }
