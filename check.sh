#!/bin/bash
# While the common base of a linked worktree is not finished, the worktree is served from the index of the main checkout plus the files that its own commit
# changes. Does a change of the main checkout that isn't committed show in the answers for the worktree in that time, what do these answers say about
# themselves, and is it over once the base is there? A small project (two packages of this repository), v0.64.14 and the commit below this branch's own
# one on the same machine, two rounds, in turns.
#   1   the change is there before the worktree is added
#   2   the main checkout is clean when the worktree is added; the change is saved as soon as the worktree is served, and the disk is slowed down, so that
#       the base is still being made then
#   3a  like 1, but the change is committed in the main checkout before the worktree is added
#   3b  like 1, but the change is put into a stash before the worktree is added
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/show
mkdir -p "$work"
new=$(git rev-parse HEAD^) old=v0.64.14
git fetch -q --no-tags origin "refs/tags/$old:refs/tags/$old" 2> /dev/null
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them, $(free -g | awk '/^Mem/ {print $2}') GiB"
echo "$old and tested: $new"
# The daemon runs in a control group of its own, whose writes to this disk are limited in state 2.
G=/sys/fs/cgroup/slowdisk
echo '+io +memory' | sudo tee /sys/fs/cgroup/cgroup.subtree_control > /dev/null
sudo mkdir -p $G; grep -q io $G/cgroup.controllers || { echo "RESULT not valid: no limit for the disk on this machine"; exit 2; }
disk=$(readlink -f "/sys/dev/block/$(findmnt -no MAJ:MIN -T "$work" | tr -d "[:space:]")"); [ -e "$disk/partition" ] && disk=$(dirname "$disk")
dev=$(cat "$disk/dev") || { echo "RESULT not valid: the disk of the work folder was not found"; exit 2; }
sudo sysctl -q vm.dirty_bytes=33554432 vm.dirty_background_bytes=16777216
echo "$dev wbps=8388608" | sudo tee $G/io.max > /dev/null; t=$SECONDS
bash -c "echo \$\$ | sudo tee $G/cgroup.procs > /dev/null; dd if=/dev/zero of=$work/speed bs=1M count=96 conv=fdatasync 2>&1 | tail -1"; t=$((SECONDS-t)); rm -f "$work/speed"
echo "$dev wbps=max" | sudo tee $G/io.max > /dev/null
[ $t -ge 9 ] || { echo "RESULT not valid: the limit of the disk has no effect, 96 MiB took $t s"; exit 2; }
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
cat > "$work/show.py" <<'PY'
"""One state with one version: index the project, prepare the main checkout, add the worktree, and ask the same questions in it again and again until the
base is there and all answers have been right for ten seconds."""
import collections, json, os, re, sqlite3, subprocess, sys, threading, time
from asleep import P, Daemon, Session, say, says, strings

FILE, BRANCH = 'internal/config/shared_check.go', 'internal/daemon/branch_check.go'
COMMITTED = '''package config

// SharedTarget is called by SharedSteady only.
func SharedTarget(n int) int {
	return n + 1
}

func SharedSteady(n int) int {
	return SharedTarget(n)
}

func SharedChanged(n int) int {
	total := n * 2
	return total
}

func SharedBelow(n int) int {
	return SharedSteady(n) - 1
}
'''
# The change that isn't committed: a new function above all others, and one more call.
SAVED = COMMITTED.replace('package config\n', 'package config\n\nfunc OnlyUncommitted(n int) int {\n\treturn n - 1\n}\n').replace('\treturn total\n', '\treturn SharedTarget(total)\n')
STATES = {'1': 'the change is there before the worktree is added', '2': 'the change is saved as soon as the worktree is served, slow disk',
          '3a': 'the change is committed before the worktree is added', '3b': 'the change is in a stash before the worktree is added'}
QUESTIONS = ('search for the function that only the change has', 'callers of a function that the change calls', 'source of the changed function', 'source of a function below the change')
GROUP, DEVICE = '/sys/fs/cgroup/slowdisk', sys.argv[2]
Row = collections.namedtuple('Row', 'at question verdict note text')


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


SHOWN = 'SHOWS THE CHANGE'
BRANCH_QUESTION = 'search for the function of the branch'
MOST = 240


class Checked(Daemon):
    def fail(self, why):
        say('\n'.join(t[:300] for t in self.log.read_text(errors='replace').split('\n')[-15:]))
        raise RuntimeError(why)


class Asker:
    """An agent in one folder that asks the same questions again and again."""

    def __init__(self, d, folder):
        self.agent, self.prefix, self.rows = Session(d, folder), None, []

    def search(self, name):
        """(found, not found or refused; what the answer says about itself; its text)"""
        outcome, body, envelope = self.agent.tool('search', operation='symbols', query=name, output={'format': 'json'})
        text = json.dumps(body)
        hit = re.search(rf'"([^"]*)internal/(?:config|daemon)/\w+\.go::{name}"', text)
        if hit:
            self.prefix = hit[1]
        return 'refused' if outcome != 'ok' else 'found' if hit else 'not found', says(body, envelope), text

    def source(self, name):
        outcome, body, envelope = self.agent.tool('read', operation='source', target={'symbol': f'{self.prefix}{FILE}::{name}'}, output={'format': 'json'})
        return outcome, says(body, envelope), '\n'.join(strings(body)) if outcome == 'ok' else json.dumps(body)

    def round(self):
        """Everything once. Returns (is the worktree served from its own commit, is everything right)."""
        start, rows = time.time(), []
        state, note, text = self.search('OnlyOnBranch')
        served = state == 'found' and 'exact=True' in note and 'view=worktree' in note
        rows.append((BRANCH_QUESTION, 'right' if state == 'found' else state, note, text))
        state, note, text = self.search('OnlyUncommitted')
        rows.append((QUESTIONS[0], {'found': SHOWN, 'not found': 'right'}.get(state, state), note, text))
        if self.prefix is None:
            self.search('SharedSteady')
        outcome, body, envelope = self.agent.tool('relations', operation='callers', target={'symbol': f'{self.prefix}{FILE}::SharedTarget'}, options={'depth': 1, 'limit': 20}, output={'format': 'json'})
        text = json.dumps(body)
        rows.append((QUESTIONS[1], 'refused' if outcome != 'ok' else SHOWN if '::SharedChanged' in text else 'right' if '::SharedSteady' in text else 'no caller', says(body, envelope), text))
        outcome, note, text = self.source('SharedChanged')
        rows.append((QUESTIONS[2], 'refused' if outcome != 'ok' else SHOWN if 'SharedTarget(total)' in text else 'right' if 'return total' in text else 'other text', note, text))
        outcome, note, text = self.source('SharedBelow')
        rows.append((QUESTIONS[3], 'refused' if outcome != 'ok' else 'right' if 'func SharedBelow(n int) int {\n\treturn SharedSteady(n) - 1\n}' in text else 'other text', note, text))
        self.rows += [Row(start, *r) for r in rows]
        return served, all(r[1] == 'right' for r in rows)


def slow(limit):
    subprocess.run(['sudo', 'tee', f'{GROUP}/io.max'], input=f'{DEVICE} wbps={limit}', text=True, stdout=subprocess.DEVNULL, check=True)


def one(root, binary, version, state, k):
    name = f'state {state} | {version}, round {k + 1}'
    say(f'######## {name}: {STATES[state]} ({time.strftime("%T", time.gmtime())})')
    d = Checked(root, binary)

    def git(cwd, *a):
        subprocess.run(['git', *a], cwd=cwd, env=d.env, check=True, capture_output=True)

    def write(path, text):
        path.write_text(text, encoding='utf-8', newline='\n')

    primary, tree, helper = root / 'repo', root / 'tree', root / 'helper'
    git(root, 'clone', '-q', '--no-hardlinks', os.getcwd(), str(primary))
    git(primary, 'rm', '-q', '-r', '--', '.', ':!go.mod', ':!internal/daemon', ':!internal/config')
    write(primary / FILE, COMMITTED)
    git(primary, 'add', FILE)
    git(primary, 'commit', '-q', '-m', 'small')
    git(primary, 'worktree', 'add', '-q', '-b', 'other', str(helper), 'HEAD')
    write(helper / BRANCH, 'package daemon\n\nfunc OnlyOnBranch() int {\n\treturn 1\n}\n')
    git(helper, 'add', BRANCH)
    git(helper, 'commit', '-q', '-m', 'the branch')
    git(primary, 'worktree', 'remove', '--force', str(helper))

    # The daemon starts inside the control group, so that all of its writes can be slowed down later.
    grouped = root / 'grouped.sh'
    write(grouped, f'#!/bin/bash\necho $$ | sudo tee {GROUP}/cgroup.procs > /dev/null\nexec {binary} "$@"\n')
    grouped.chmod(0o755)
    d.binary = str(grouped)
    d.start()
    d.binary = binary
    look, agents = Look(d), []
    try:
        track = subprocess.run([binary, 'track', '--loading-wait', '10m', str(primary)], cwd=primary, env=d.env, stdin=subprocess.DEVNULL, stdout=d.out, stderr=d.out, timeout=700)
        if track.returncode:
            d.fail('the repository could not be tracked')
        d.ready()
        main = Asker(d, primary)
        agents.append(main)

        def until(what, why, limit=120):
            begin = time.time()
            while not what():
                if time.time() - begin > limit:
                    d.fail(why)
                time.sleep(.2)

        # Without them the base would be read again in every state, and not only because of the change.
        until(lambda: look.inputs and look.inputs[-1][1] and '=0' not in look.inputs[-1][1], 'the contract inputs of the main index are not accepted')
        d.rest(4, 60)
        if state != '2':
            write(primary / FILE, SAVED)
            until(lambda: main.search('OnlyUncommitted')[0] == 'found', 'the change is not found in the main checkout')
            if state == '3a':
                git(primary, 'commit', '-q', '-a', '-m', 'the change')
            if state == '3b':
                git(primary, 'stash', 'push', '-q')
                until(lambda: main.search('OnlyUncommitted')[0] == 'not found', 'the change is still found in the main checkout')
            d.rest(4, 60)
        else:
            slow(25165824)

        def published():
            return next((o['ts'] for o in entries(d) if o['msg'] == 'daemon: committed base published'), None)

        begin = time.time()
        git(primary, 'worktree', 'add', '-q', str(tree), 'other')
        asker = Asker(d, tree)
        agents.append(asker)
        served_at = saved_at = calm = None
        while time.time() - begin < MOST and not (calm and time.time() - calm >= 10):
            served, right = asker.round()
            if served and served_at is None:
                served_at = time.time()
                if state == '2':
                    write(primary / FILE, SAVED)
                    saved_at = time.time()
            calm = (calm or time.time()) if right and served_at and published() else None
            time.sleep(.2)
        slow('max')
        # The worktree has been right for ten seconds with the base. Now one more save in the main checkout: it must not show.
        write(primary / FILE, SAVED + '\nfunc OnlyLater(n int) int {\n\treturn n - 2\n}\n')
        until(lambda: main.search('OnlyLater')[0] == 'found', 'the last save is not found in the main checkout')
        later = []
        for _ in range(8):
            later.append(asker.search('OnlyLater')[:2])
            time.sleep(1)
        base_at = published()
        plans = [f"{o.get('route')} ({o.get('reason') or 'no reason given'})" for o in entries(d) if o['msg'] == 'claimed dedicated base source plan']
    finally:
        slow('max')
        look.over.set()
        look.join()
        for a in agents:
            a.agent.close()
        d.stop()

    def since(t):
        return None if t is None else round(t - begin, 1)

    layers = [f"over {'the main index' if x['over'] == 0 else 'the base'} ready at {since(x['states'].get('ready'))} s" for _, x in sorted(look.layers.items()) if x['kind'] == 'commit' and x['where'] == 'tree']
    result = {'state': state, 'version': version, 'base': since(base_at), 'served': since(served_at), 'saved': since(saved_at), 'calm': since(calm), 'later': any(x == 'found' for x, _ in later)}
    parts, shown = [], set()
    for question in (BRANCH_QUESTION, *QUESTIONS):
        runs = []
        for r in (r for r in asker.rows if r.question == question):
            if runs and runs[-1][:2] == [r.verdict, r.note]:
                runs[-1][3:] = [r.at, runs[-1][4] + 1]
            else:
                runs.append([r.verdict, r.note, r.at, r.at, 1])
            if r.verdict in (SHOWN, 'other text') and 'exact=True' in r.note and question not in shown:
                shown.add(question)
                say(f'    the first such answer to "{question}", {since(r.at)} s:', r.text[:700].replace('\n', '\\n'))
        for verdict, note, first, last, n in runs[:25]:
            say(f'    {question}: {verdict} | {note} | {n} x, {since(first)} to {since(last)} s')
        wrong = [r for r in asker.rows if r.question == question and r.verdict in (SHOWN, 'other text')]
        exact = [r for r in wrong if 'exact=True' in r.note]
        if question != BRANCH_QUESTION:
            result[question] = (since(exact[0].at), since(exact[-1].at)) if exact else None
            parts.append(f'{question}: ' + (f'{exact[0].verdict} in {len(exact)} answers marked exact, {since(exact[0].at)} to {since(exact[-1].at)} s' if exact else 'never in an answer marked exact')
                         + (f', in {len(wrong) - len(exact)} answers not marked exact' if len(wrong) > len(exact) else ''))
    say(f'RESULT {name} | seconds after the worktree was added | served from its commit at {result["served"]} s, its layers: {", ".join(layers) or "none"}'
        + (f' | change saved at {result["saved"]} s' if saved_at else '') + f' | base: {"; ".join(plans) or "none"}, published at {result["base"]} s'
        f' | all answers right from {result["calm"]} s on | ' + ' | '.join(parts) + f' | a later save of the main checkout shows in the worktree: {"YES" if result["later"] else "no"}')
    return result


def main():
    root, versions = P(sys.argv[1]).resolve(), [x.split('=', 1) for x in sys.argv[3:]]
    found, bad = collections.defaultdict(list), 0
    for k in range(2):
        for state in STATES:
            for name, binary in versions if k == 0 else versions[::-1]:
                folder = root / f'{state}-{name}-{k}'
                try:
                    found[state, name].append(one(folder, binary, name, state, k))
                except Exception as e:
                    bad += 1
                    say(f'RESULT state {state} | {name}, round {k + 1} | not valid: {type(e).__name__}: {str(e)[:400]}')
                subprocess.run(['rm', '-rf', str(folder)])
    say('######## summary')
    for state, words in STATES.items():
        for name, _ in versions:
            some = found[state, name]
            seen = {q: [r[q] for r in some if r[q]] for q in QUESTIONS}
            say(f'RESULT summary | state {state}, {words} | {name}, {len(some)} rounds | in answers marked exact: '
                + '; '.join(f'{q}: {"wrong in " + str(len(v)) + " rounds, seconds " + ", ".join(f"{a} to {b}" for a, b in v) if v else "never wrong"}' for q, v in seen.items())
                + f' | base published at {[r["base"] for r in some]} s, all right from {[r["calm"] for r in some]} s on')
    say(f'RESULT runs that are not valid: {bad}')
    sys.exit(1 if bad else 0)


main()
PY
python3 -m py_compile "$work/asleep.py" "$work/show.py" || { echo "RESULT not valid: the script"; exit 2; }
go mod download
for version in "$old" "$new"; do
  dir=$work/$version; mkdir -p "$dir"
  git worktree add -q --detach "$dir/src" "$version" && (cd "$dir/src" && go mod download && go build -o "$dir/gortex.exe" ./cmd/gortex 2> "$dir/build.txt") || { tail -20 "$dir/build.txt"; echo "RESULT not valid: build of $version"; exit 2; }
  git worktree remove --force "$dir/src"
  echo "built $version ($(date -u +%T))"
done
python3 "$work/show.py" "$work/run" "$dev" "v0.64.14=$work/$old/gortex.exe" "tested=$work/$new/gortex.exe"
