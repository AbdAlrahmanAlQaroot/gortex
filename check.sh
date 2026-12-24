#!/bin/bash
# Which way does the common base of linked worktrees take right after the first index of a repository: is it copied from that index, or is the commit
# read again, because the contract inputs of the index are not accepted yet? When are they accepted, and how long does it take until all answers are
# right in every worktree? A small project (two packages of this repository), three versions in turns on the same machine: v0.64.14, the last version
# without the change, and the commit below this branch's own one.
#   inputs, part 1: four worktrees with one commit each exist before the first index
#   inputs, parts 2, 3 and 4: two worktrees, which get their commit 0, 3 or 10 seconds after the first index
#   changed: the same with a commit at once, and a file of the main checkout has a change that isn't committed
set -uo pipefail
kind=changed
work=${RUNNER_TEMP:-/tmp}/base
mkdir -p "$work"
new=$(git rev-parse HEAD^) before=fd48f8ebb69d24e6a87224dc62e393e9aa7466b7 old=v0.64.14
git merge-base --is-ancestor "$before" "$new" || { echo "RESULT not valid: $before is not below the tested commit"; exit 2; }
git fetch -q --no-tags origin "refs/tags/$old:refs/tags/$old" 2> /dev/null
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them, $(free -g | awk '/^Mem/ {print $2}') GiB"
echo "$old, before the change $before, with the change $new"
cat > "$work/asleep.py" <<'PY'
import collections, json, os, pathlib, queue, re, socket, sqlite3, subprocess, sys, threading, time, traceback

P = pathlib.Path
# Seconds: how long a question may take, how long a save may stay unnoticed, how long there are only questions about names that exist already.
PATIENCE, LIMIT, ONLY_KNOWN = 45, 30, 180
# What the agents ask about: only names that were there before the save, then the name of the new function too, then a text search too.
KNOWN, NAME, TEXT = 0, 1, 2
# The worktrees, by how the agent in them begins after the restart.
WAYS = {'symbols': 'a session that begins with questions about symbols', 'explore': 'a session that begins with explore', 'context': 'a session that begins with smart_context',
        'command': 'the command line, one program for each question'}
TASK = 'find where the daemon reads its configuration'
Record = collections.namedtuple('Record', 'at save question outcome says text')


def say(*a):
    print(*a, flush=True)


def broken(*a):
    """A mistake of this script must not look like a result."""
    say('RESULT not valid:', ''.join(traceback.format_exception(*a))[-1500:])
    os._exit(2)


sys.excepthook = broken
threading.excepthook = lambda a: broken(a.exc_type, a.exc_value, a.exc_traceback)


class Session:
    """One agent: its own `gortex mcp` process. Its parent is a shell in the worktree, as a real client would be."""

    def __init__(self, d, cwd):
        self.n, self.replies, self.gone = 0, queue.Queue(), False
        self.p = subprocess.Popen(['bash', '-c', '"$0" mcp; exit $?', d.binary], cwd=cwd, env=d.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=d.out,
                                  text=True, encoding='utf-8', bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.first = self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'sleep-check', 'version': '1'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
        self.rpc('tools/list', {})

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
        start = time.time()
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, PATIENCE - (time.time() - start)))
            except queue.Empty:
                return {'error': {'code': 0, 'message': f'no answer in {PATIENCE} s'}}
            if m['id'] is None:
                return {'error': {'code': 0, 'message': 'the session ended'}}
            if m['id'] == self.n:
                return m

    def tool(self, name, **arguments):
        """(outcome, body, envelope): outcome is ok or error."""
        m = self.rpc('tools/call', {'name': name, 'arguments': arguments})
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


class Command:
    """The command line in the worktree."""

    def __init__(self, d, cwd):
        self.d, self.cwd = d, cwd

    def tool(self, name, **arguments):
        try:
            r = subprocess.run([self.d.binary, 'call', name, '--json', json.dumps(arguments), '--format', 'json'], cwd=self.cwd, env=self.d.env, stdin=subprocess.DEVNULL,
                               capture_output=True, text=True, timeout=PATIENCE)
        except subprocess.TimeoutExpired:
            return 'error', f'no answer in {PATIENCE} s', {}
        body = r.stdout if r.returncode == 0 else r.stdout + r.stderr
        try:
            body = json.loads(body)
        except ValueError:
            pass
        return 'error' if r.returncode else 'ok', body, {}

    def close(self):
        pass


class Daemon:
    def __init__(self, root, binary):
        self.root, self.binary = root, binary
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
        self.starts = 0

    def start(self):
        self.starts += 1
        self.log = self.root / f'log-{self.starts}.txt'
        self.out = open(self.log, 'a')
        self.since = time.time()
        self.p = subprocess.Popen([self.binary, 'daemon', 'start', '--backend-path', str(self.root / 'store.sqlite')], cwd=self.root, env=self.env,
                                  stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        while self.control('probe') is None:
            if time.time() - self.since > 300 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.2)

    def fail(self, why):
        say('RESULT not valid:', why, '\n' + '\n'.join(t[:400] for t in self.log.read_text(errors='replace').split('\n')[-20:]))
        os._exit(2)

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(60)
        try:
            s.connect(str(self.root / 'd.sock'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'sleep-check'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def ready(self, limit=300):
        while not all((self.control('probe') or {}).get(k) for k in ('ready', 'enriched')):
            if time.time() - self.since > limit or self.p.poll() is not None:
                self.fail('the daemon did not get ready')
            time.sleep(.2)

    def rest(self, seconds=10, limit=240):
        """Waits until the daemon has used little processor time for some seconds."""
        begin = calm = time.time()
        used = self.busy()
        while time.time() - calm < seconds and time.time() - begin < limit:
            time.sleep(1)
            before, used = used, self.busy()
            if used - before > .3:
                calm = time.time()

    def busy(self):
        f = open(f'/proc/{self.p.pid}/stat').read().rsplit(')', 1)[1].split()
        return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
        self.p.wait(300)
        self.out.close()


SAYS = ('fallback_reason', 'base_changed', 'stale', 'missing', 'index_frozen', 'worktree_mismatch', 'extractor_stale_langs', 'relations_pending', 'background_state',
        'warming', 'pending_file_count', 'data_state', 'incomplete', 'index_warning', 'stale_files', 'warmup_incomplete', 'graph_freshness')


def says(body, envelope):
    """What an answer says about itself: which view it comes from, whether it is exact and complete, and every warning."""
    places = [x for x in (body, body.get('freshness') if isinstance(body, dict) else None, envelope, envelope.get('freshness')) if isinstance(x, dict)]
    said = {}
    for x in places:
        for k, v in x.items():
            if k in ('exact', 'complete') or k in SAYS and v not in (None, False, '', 0, [], {}):
                said.setdefault(k, v if isinstance(v, (str, bool, int)) else 'yes')
            elif k == 'actual_view':
                said.setdefault('view', str(v).split(':')[0])
            elif k == 'caveat' and isinstance(v, dict):
                said.setdefault('caveat', v.get('class'))
    return ' '.join([f'exact={said.pop("exact", "-")}', f'complete={said.pop("complete", "-")}', f'view={said.pop("view", "-")}'] + [f'{k}={v}' for k, v in sorted(said.items())])


def strings(x):
    if isinstance(x, str):
        yield x
    for y in x.values() if isinstance(x, dict) else x if isinstance(x, list) else ():
        yield from strings(y)


class Save:
    """What an editor saves in one file: a function has one more line, and there is a new function, which calls one that was there before, and one that calls the new one."""

    def __init__(self, tree, number, name):
        self.path, self.name, self.number = tree.path / name, name, number
        self.function, self.caller = f'Saved{tree.number}S{number}N0', f'Saved{tree.number}S{number}N1'
        text = self.path.read_text(encoding='utf-8')
        self.changed, old = inner(text)
        first, rest = old.split('\n', 1)
        self.body = f'{first}\n\t_ = "saved {tree.number} {number}"\n{rest}'.rstrip('\n')
        above, below = text.split(old)
        comment = len(above)
        while above[:comment].endswith('\n') and above[:comment].rstrip('\n').rsplit('\n', 1)[-1].startswith('//') and not above[:comment].endswith('\n\n'):
            comment = above[:comment].rstrip('\n').rfind('\n') + 1
        pair = f'func {self.function}() int {{\n\treturn {tree.helper}()\n}}\n\nfunc {self.caller}() int {{\n\treturn {self.function}() + 1\n}}\n\n'
        self.text = above[:comment] + pair + above[comment:] + self.body + '\n' + below

    def write(self):
        self.path.write_text(self.text, encoding='utf-8', newline='\n')
        self.at = time.time()


def inner(text):
    """The first function without a receiver that has 5 to 40 lines and nothing that could be hidden as a secret: (its name, its text)."""
    for m in re.finditer(r'(?m)^func ([A-Za-z]\w*)\([^\n]*\{\n(?:.*\n)*?\}\n', text):
        if 5 <= m[0].count('\n') <= 40 and not re.search('token|secret|passw|key|auth|cred', m[0], re.I) and text.count(m[0]) == 1:
            return m[1], m[0]
    return None, ''


class Tree:
    """A worktree and the agent in it."""

    def __init__(self, d, number, way, path):
        self.d, self.number, self.way, self.path, self.agent, self.records, self.saves, self.prefix, self.rounds = d, number, way, path, None, [], [], '', []
        self.start, self.found, self.stage, self.helper, self.home = 'nothing', None, NAME, f'Helper{number}', ''

    def begin(self, first=False):
        self.agent = Command(self.d, self.path) if self.way == 'command' else Session(self.d, self.path)
        if first and self.way in ('explore', 'context'):
            start = time.time()
            outcome, body, envelope = self.agent.tool('explore', operation='task' if self.way == 'explore' else 'context', task=TASK, output={'format': 'json'})
            self.start = f'{outcome} after {time.time() - start:.1f} s, {says(body, envelope)}'

    def end(self):
        self.agent.close()

    def refused(self, body):
        text = body if isinstance(body, str) else json.dumps(body)
        code = re.search(r'"(?:error_)?code": "([a-z_]+)"', text)
        return 'no answer' if 'no answer in' in text else f'refused or failed: {code[1] if code else text[:120]}'

    def judge(self, answer, good, bad):
        """(outcome, what the answer says about itself, its text)"""
        outcome, body, envelope = answer
        text = json.dumps(body)
        return (('right' if good(body, text) else bad(text)) if outcome == 'ok' else self.refused(body)), says(body, envelope), text

    def callers(self, symbol, name, missing):
        answer = self.agent.tool('relations', operation='callers', target={'symbol': symbol}, options={'depth': 1, 'limit': 20}, output={'format': 'json'})
        return self.judge(answer, lambda body, text: re.search(rf'::{name}\b', text), lambda text: missing)

    def find(self, file, name):
        """Is this function found by its name? The answer also shows how the daemon calls the file."""
        def found(body, text):
            hit = re.search(rf'"([^"]*){re.escape(file)}::{name}"', text)
            if hit:
                self.prefix = hit[1]
            return hit
        return self.judge(self.agent.tool('search', operation='symbols', query=name, output={'format': 'json'}), found, lambda text: 'wrong: not found')

    def ask(self, save):
        """The questions about one save."""
        answer = self.agent.tool('read', operation='source', target={'symbol': f'{self.prefix}{save.name}::{save.changed}'}, output={'format': 'json'})
        part = f'saved {self.number} {save.number}'
        yield 'callers of the function that was there before', self.callers(f'{self.prefix}{self.home}::{self.helper}', save.function, 'wrong: the new caller is missing')
        yield 'source of the changed function', self.judge(answer, lambda body, text: any(save.body in s for s in strings(body)),
                                                           lambda text: 'wrong: only a part of the new text' if part in text else 'wrong: the old text')
        if self.stage != KNOWN:
            yield 'new function', self.find(save.name, save.function)
            yield 'callers of the new function', self.callers(f'{self.prefix}{save.name}::{save.function}', save.caller, 'wrong: no caller')

    def round(self, saves):
        begin, good = time.time(), True
        for number, question, (outcome, own, text) in [(-1, 'search for the function that was there before', self.find(self.home, self.helper))] + [(x.number, *q) for x in saves for q in self.ask(x)]:
            self.records.append(Record(time.time(), number, question, outcome, own, text))
            good = good and outcome == 'right'
        self.rounds.append((begin, time.time(), good))

    def text_search(self, save):
        outcome, body, envelope = self.agent.tool('search', operation='text', query=save.function, output={'format': 'json'})
        text = json.dumps(body)
        outcome = ('right' if f'{save.function}() int' in text else 'wrong: not found') if outcome == 'ok' else self.refused(body)
        self.records.append(Record(time.time(), save.number, 'text search', outcome, says(body, envelope), text))
        return outcome == 'right'

    def right_since(self, begin):
        """The end of the first round since then after which every round was right, or None."""
        good = None
        for start, end, right in reversed([r for r in self.rounds if r[0] >= begin]):
            if not right:
                break
            good = end
        return good


def together(trees, what):
    threads = [threading.Thread(target=what, args=(t,)) for t in trees]
    for t in threads:
        t.start()
    for t in threads:
        t.join()


def follow(trees, saves, begin, limit, pause, enough, stage=NAME):
    """Every agent asks about the last saves until its answers were right in some rounds one after the other, or until the limit. Returns the seconds per tree."""
    def one(tree):
        last, good, tree.stage, tree.found = 0, 0, stage, None if stage == TEXT else begin
        while time.time() - begin < limit and good < enough:
            if not tree.found and time.time() - last > 10:
                last = time.time()
                if tree.text_search(tree.saves[-1]):
                    tree.found = time.time()
            tree.round(tree.saves[-saves:])
            good = good + 1 if tree.rounds[-1][2] and tree.found else 0
            time.sleep(pause)
    together(trees, one)
    return {t.way: round(max(t.right_since(begin), t.found) - begin, 1) if t.right_since(begin) and t.found else None for t in trees}

def go_files(d, tree):
    found = []
    for n in subprocess.run(['git', 'ls-files', 'internal'], cwd=tree, env=d.env, check=True, capture_output=True, text=True).stdout.split('\n'):
        if n.endswith('.go') and not n.endswith('_test.go') and 'testdata/' not in n:
            text = (tree / n).read_text(encoding='utf-8')
            if text.count('\n') >= 60 and 'Code generated' not in text and 'import "C"' not in text and inner(text)[0]:
                found.append(n)
    return sorted(found)


PY
cat > "$work/course.py" <<'PY'
"""One run: index a small project for the first time, let every worktree have a commit and a change that isn't committed, and ask in each of them until all
answers are right. The result says which way the common base took and when the contract inputs were accepted. Then the same with the next version."""
import json, os, re, sqlite3, statistics, subprocess, sys, threading, time
from asleep import P, WAYS, Daemon, Save, Tree, follow, go_files, say, together

# Seconds until a worktree counts as not right, and until a base counts as not published.
MOST = 300
# The versions change places, so that none of them always runs first.
ORDERS = ((0, 1, 2), (1, 2, 0), (2, 0, 1), (2, 1, 0), (1, 0, 2))
# For each part: seconds from the end of the index to the commits (None: the commits are there before it), runs, its name.
PARTS = {'inputs': {1: (None, 3, 'four worktrees exist before the first index'), 2: (0, 5, 'commits right after the index'), 3: (3, 5, 'commits 3 s after the index'), 4: (10, 5, 'commits 10 s after the index')},
         'changed': {1: (0, 5, 'commits right after the index, the main checkout has a change')}}
SHOWN = re.compile('contract .*repair|dedicated base|committed base|paused for WAL headroom|no shadow slot|commit layer build')


class Look(threading.Thread):
    """Four times a second: processor time, the size of the log file of the store, written bytes, the layers, and whether the contract inputs of the main index are accepted."""

    def __init__(self, d):
        super().__init__(daemon=True)
        self.d, self.over, self.rows, self.layers, self.inputs, self.error = d, threading.Event(), [], {}, [], ''
        self.start()

    def run(self):
        store = str(self.d.root / 'store.sqlite')
        while not self.over.wait(.25):
            now = time.time()
            try:
                size = os.path.getsize(store + '-wal')
                io = dict(x.split(': ') for x in open(f'/proc/{self.d.p.pid}/io').read().strip().split('\n'))
                self.rows.append((now, self.d.busy(), size, int(io['write_bytes'])))
            except (OSError, KeyError, ValueError):
                pass
            try:
                db = sqlite3.connect(f'file:{store}?mode=ro', uri=True, timeout=5)
                layers = db.execute('SELECT g.generation_id, g.generation_kind, g.state, coalesce(g.base_generation_id, 0), g.error, c.root_path'
                                    ' FROM view_generations g LEFT JOIN checkouts c ON c.checkout_id = g.checkout_id').fetchall()
                inputs = db.execute("SELECT group_concat(repo_prefix || '=' || accepted) FROM generation_contract_input_state WHERE view_gen = 0 AND checkout_id = ''").fetchone()[0]
                db.close()
            except sqlite3.Error as e:
                self.error = str(e)
                continue
            for number, kind, state, over, error, path in layers:
                x = self.layers.setdefault(number, {'kind': kind, 'where': P(path).name if path else '-', 'over': over, 'error': '', 'states': {}})
                x['error'] = error or x['error']
                x['states'].setdefault(state, now)
            for number in set(self.layers) - {x[0] for x in layers}:
                self.layers[number]['states'].setdefault('removed', now)
            if not self.inputs or self.inputs[-1][1] != inputs:
                self.inputs.append((now, inputs))


def entries(d):
    for text in open(d.log, errors='replace'):
        try:
            o = json.loads(text)
        except ValueError:
            continue
        if isinstance(o, dict) and 'ts' in o and 'msg' in o:
            yield o


def one(root, binary, name, wait, changed, long):
    say(f'######## {name} ({time.strftime("%T", time.gmtime())})')
    d = Daemon(root, binary)

    def git(cwd, *a):
        subprocess.run(['git', *a], cwd=cwd, env=d.env, check=True, capture_output=True)

    primary, trees = root / 'repo', []
    git(root, 'clone', '-q', '--no-hardlinks', os.getcwd(), str(primary))
    git(primary, 'rm', '-q', '-r', '--', '.', ':!go.mod', ':!internal/daemon', ':!internal/config')
    git(primary, 'commit', '-q', '-m', 'small')
    every = go_files(d, primary)
    names = [n for n in every if n.startswith('internal/daemon/') and not re.search(r'_(windows|darwin|linux|unix|other|stub)\.go$', n)]
    for i, way in enumerate(list(WAYS)[:4 if wait is None else 2], 1):
        path = root / f'tree{i}'
        git(primary, 'worktree', 'add', '-q', '-b', f'first-{i}', str(path), 'HEAD')
        tree = Tree(d, i, way, path)
        tree.own = [names[(k * len(names) // 8 + i) % len(names)] for k in range(8)]
        tree.home = tree.own[0]
        trees.append(tree)

    def commit():
        """In every worktree a commit with three files, and one more file that is only saved."""
        for tree in trees:
            for k, n in enumerate(tree.own[:3]):
                with open(tree.path / n, 'a', encoding='utf-8', newline='\n') as f:
                    f.write(f'\nfunc {tree.helper if k == 0 else f"Committed{tree.number}F{k}"}() int {{\n\treturn {k if k != 1 else tree.helper + "()"}\n}}\n')
            git(tree.path, 'commit', '-q', '-a', '-m', 'the branch')
            tree.saves = [Save(tree, 0, tree.own[3])]
            tree.saves[0].write()

    if changed:
        with open(primary / next(n for n in every if n.startswith('internal/config/')), 'a', encoding='utf-8', newline='\n') as f:
            f.write('\nfunc NotCommitted() int {\n\treturn 1\n}\n')
    if wait is None:
        commit()
    d.start()
    look = Look(d)
    track = subprocess.run([binary, 'track', '--loading-wait', '10m', str(primary)], cwd=primary, env=d.env, stdin=subprocess.DEVNULL, stdout=d.out, stderr=d.out, timeout=700)
    if track.returncode:
        d.fail('the repository could not be tracked')
    tracked = time.time()
    if wait is None:
        d.ready()
    else:
        time.sleep(max(0, tracked + wait - time.time()))
        commit()
    begin = time.time()
    together(trees, lambda t: t.begin())
    found = follow(trees, 1, begin, MOST, 1, 3)
    while not any(o['msg'] == 'daemon: committed base published' for o in entries(d)) and time.time() - begin < MOST:
        time.sleep(.5)
    # The base is there now. The answers have to be right with it too.
    again = follow(trees, 1, time.time(), 60, 1, 3)
    look.over.set()
    look.join()
    together(trees, lambda t: t.end())
    d.stop()

    log = list(entries(d))
    ended = next((o['ts'] for o in log if o['msg'] == 'indexer: memory envelope released' and o.get('reason') == 'index_exit'), None)
    if ended is None or not look.rows or not any(x is not None for _, x in look.inputs):
        d.fail(f'something was not seen: end of the index {ended}, {len(look.rows)} samples, contract inputs {look.inputs}, last error of the reader: {look.error or "none"}')

    def since(t, zero=ended):
        return None if t is None else round(t - zero, 1)

    def lines(words):
        return [o for o in log if words in o['msg']]

    repaired = next((o['ts'] for o in lines('contract stuck repair') if o.get('kind') == 'pending_header' and o.get('outcome') == 'repaired'), None)
    # A question can accept the inputs too, before the repair does. In the store that shows up to a quarter of a second later.
    seen = next((max(t, ended) for i, (t, x) in enumerate(look.inputs) if x and '=0' not in x and (t >= ended or i + 1 == len(look.inputs) or look.inputs[i + 1][0] > ended)), None)
    accepted = min((t for t in (repaired, seen) if t is not None), default=None)
    plans = [(since(o['ts']), o.get('route'), o.get('reason') or 'no reason given') for o in lines('claimed dedicated base source plan')]
    base = 'none' if not plans else 'copied' if plans[-1][1] == 'copy_generation_zero' and not lines('reparse in cooperative batches') else 'read again'
    published = next((o['ts'] for o in lines('daemon: committed base published')), None)
    waits = [f"{o['msg'].replace('initial committed base ', '')}: {o.get('waited', 0):.1f} s" for o in lines('initial committed base') if ' waited for ' in o['msg']]
    mine = {n: x for n, x in look.layers.items() if x['kind'] == 'commit'}

    def lost(number, x):
        """It never became ready, and it won't any more: it is marked so, it is gone, or there is a newer one for the same worktree."""
        return 'ready' not in x['states'] and ('failed' in x['states'] or 'removed' in x['states'] or any(n > number and y['where'] == x['where'] for n, y in mine.items()))

    ready = [min((x['states']['ready'] for x in mine.values() if x['where'] == t.path.name and 'ready' in x['states']), default=None) for t in trees]
    result = {'right': None if None in found.values() else max(found.values()), 'accepted': since(accepted), 'base': base, 'published': since(published, begin),
              'layers': None if None in ready else since(max(ready), begin), 'failed': sum(lost(n, x) for n, x in mine.items()), 'paused': len(lines('WAL headroom')),
              'processor': look.rows[-1][1], 'written': look.rows[-1][3] / 2 ** 20, 'log': max(x[2] for x in look.rows) / 2 ** 20, 'still': None not in again.values()}
    say(f'RESULT {name} | first index done {since(ended, d.since)} s after the start of the daemon, the agents begin {since(begin)} s after that | then seconds until all answers are right: {found}'
        f' | contract inputs accepted {result["accepted"]} s after the end of the index, seen in the store: {[(since(t), x) for t, x in look.inputs]}'
        f' | base {base}, planned (seconds after the end of the index, route, reason): {plans}, published {result["published"]} s after the agents began | waits: {waits or "none"}'
        f' | commit layers ready after {result["layers"]} s, {len(mine)} started, {result["failed"]} lost | paused for the log {result["paused"]} times | still right with the base: {result["still"]}'
        f' | processor time {result["processor"]:.1f} s | written {result["written"]:.0f} MiB | largest log {result["log"]:.0f} MiB')
    if long:
        for o in [o for o in log if SHOWN.search(o['msg'])][:70]:
            rest = ' '.join(f'{k}={v}' for k, v in o.items() if k not in ('ts', 'level', 'msg', 'caller', 'logger', 'stacktrace', 'repo', 'family', 'paths'))
            say(f"  {since(o['ts']):7.1f} s | {o['msg'][:110]} | {rest[:240]}")
        for n, x in sorted(look.layers.items()):
            say(f"  layer {n}, {x['kind']} {x['where']} over {x['over']} |", ', '.join(f'{k} {since(v):.1f}' for k, v in x['states'].items()), x['error'][:160])
    return result


def main():
    root, kind, part = P(sys.argv[1]).resolve(), sys.argv[2], int(sys.argv[3])
    versions = [x.split('=', 1) for x in sys.argv[4:]]
    wait, runs, title = PARTS[kind][part]
    names = [n for n, _ in versions]
    found = {n: [] for n in names}
    for k in range(runs):
        for i in ORDERS[k]:
            name, binary = versions[i]
            folder = root / f'{i}-{k}'
            found[name].append(one(folder, binary, f'{title} | {name}, run {k + 1}', wait, kind == 'changed', k == 0))
            subprocess.run(['rm', '-rf', str(folder)])

    def every(name, key):
        return [MOST if x[key] is None else round(x[key], 1) for x in found[name]]

    def middle(name, key):
        return statistics.median(every(name, key))

    say(f'######## {title}: all {runs} runs of each version')
    for key, words in (('right', 'seconds until all answers are right in every worktree'), ('accepted', 'contract inputs accepted, seconds after the end of the index'),
                       ('layers', 'commit layers of all worktrees ready, seconds'), ('published', 'base published, seconds after the agents began'), ('failed', 'lost commit layers'),
                       ('paused', 'builds paused for the log'), ('processor', 'processor time, s'), ('written', 'written, MiB'), ('log', 'largest log file, MiB')):
        say(f'RESULT {title} | {words}: ' + ' | '.join(f'{n}: median {middle(n, key):.1f}, all {every(n, key)}' for n in names))
    say(f'RESULT {title} | base: ' + ' | '.join(f'{n}: ' + ', '.join(f'{w} {sum(x["base"] == w for x in found[n])}' for w in ('copied', 'read again', 'none')) for n in names))
    old, before, new = names
    marks = []

    def rule(good, words):
        marks.append(good)
        say(f'RESULT {title} | {"PASS" if good else "FAIL"} | {words}')

    rule(all(x['right'] is not None and x['still'] for x in found[new]), 'with the change all answers become right in every run, and they stay right with the base')
    a, b, c = (middle(n, 'right') for n in names)
    if kind == 'inputs':
        copied = [sum(x['base'] == 'copied' for x in found[n]) for n in names]
        rule(copied[2] == runs, f'with the change the base is copied in every run: {copied[2]} of {runs}, before it {copied[1]}, {old} {copied[0]}')
        rule(c <= max(1.1 * min(a, b), min(a, b) + 2), f'time until all answers are right, median: {c:.1f} s with the change, {b:.1f} s before it, {a:.1f} s {old}; at most 10 % or 2 s more than the better one')
        a, b, c = (middle(n, 'accepted') for n in names)
        say(f'RESULT {title} | are the contract inputs accepted later than in {old}? {"YES" if min(b, c) > a + 2 else "NO"}: {a:.1f} s {old}, {b:.1f} s before the change, {c:.1f} s with it (medians)')
    else:
        rule(c <= .75 * b, f'time until all answers are right, median: {c:.1f} s with the change, {b:.1f} s before it, {a:.1f} s {old}; at least 25 % shorter than before it')
        x, y = (sum(every(n, 'failed')) for n in (new, before))
        rule(x <= y, f'lost commit layers in all runs: {x} with the change, {y} before it')
        x, y, z = middle(new, 'published'), middle(before, 'published'), middle(new, 'layers')
        rule(x <= y + 1.1 * z, f'the base is published after {x:.1f} s (median) with the change, after {y:.1f} s before it; at most later by the time of the layers, {z:.1f} s, and 10 % of it')
    sys.exit(0 if all(marks) else 1)


main()
PY
python3 -m py_compile "$work/asleep.py" "$work/course.py" || { echo "RESULT not valid: the script"; exit 2; }
go mod download
for version in "$old" "$before" "$new"; do
  dir=$work/$version; mkdir -p "$dir"
  git worktree add -q --detach "$dir/src" "$version" && (cd "$dir/src" && go mod download && go build -o "$dir/gortex.exe" ./cmd/gortex 2> "$dir/build.txt") || { tail -20 "$dir/build.txt"; echo "RESULT not valid: build of $version"; exit 2; }
  git worktree remove --force "$dir/src"
  echo "built $version ($(date -u +%T))"
done
python3 "$work/course.py" "$work/run" "$kind" "${PART:-1}" "v0.64.14=$work/$old/gortex.exe" "before the change=$work/$before/gortex.exe" "with the change=$work/$new/gortex.exe"; code=$?
[ $code -le 1 ] || echo "RESULT not valid, code $code"
exit $code
