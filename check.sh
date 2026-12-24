#!/bin/bash
# How often does the outline of a file come without links, or its editing context without symbols, and how long do both take?
# Second run: v0.64.14, the commit under test, and its parent, which also starts the work on a linked worktree at the first question in it.
# 75 files of one project in a linked worktree with two changed files. Both answers read the store for at most 30 ms.
# Two machines, six rounds each: every order of the three versions once, in part 2 each round in the opposite order.
# Rule, fixed before the run, both machines together: a step back is more than 10 % more outlines without links than v0.64.14 (or
# contexts without symbols), or a median that is more than 10 % slower.
# Each answer comes with the seconds since the start of the daemon and the layers being built, and the log of the daemon is printed for
# rounds 1 and 2. Then two more starts per version from a copy of the store as it was after the index, asked from the first answer on.
set -uo pipefail
fail() { echo "RESULT BAD $1"; exit 1; }
step() { echo "== $(date '+%T') $*"; }
echo "PROCESSOR $(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -1), $(nproc) processors"
U=/mnt/up   # short, because the path of a socket must fit into 108 characters
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || fail "no work folder"
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/bin $U/src
NEW=$(git rev-parse 'HEAD^'); echo "commit under test: $NEW $(git log -1 --format=%s "$NEW" | cut -c1-90)"

build() {   # <name> <commit> <version>
  step "build $1 ($2)"
  git cat-file -e "$2^{commit}" 2>/dev/null || git fetch -q origin "$2" || fail "$1 is not on GitHub"
  git worktree add -q --detach $U/tree "$2" || fail "no folder for $1"
  mkdir -p "$U/bin/$1"
  (cd $U/tree && go build -trimpath -ldflags "-s -w -X main.version=$3 -X main.commit=$(git rev-parse --short HEAD)" -o "$U/bin/$1/gortex" ./cmd/gortex/) >$U/build.txt 2>&1 || { tail -5 $U/build.txt; fail "the build of $1 failed"; }
  git worktree remove --force $U/tree
  echo "$1: $("$U/bin/$1/gortex" version 2>&1 | head -1 | cut -c1-120)"
}
build v0.64.14 9c9e5c224a63a3d6104ede376fc38ddbf76a17e2 0.64.14
build merge "$NEW" 0.64.15
build wakeup c6f462d250d12f33a3e5c51c2e852c3b723d2b59 0.64.15

step "the project"
Z=5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f
git init -q -b main $U/src/zap && git -C $U/src/zap fetch -q --depth 40 https://github.com/uber-go/zap $Z && git -C $U/src/zap checkout -q -B main FETCH_HEAD && [ "$(git -C $U/src/zap rev-parse HEAD)" = $Z ] || fail "no source of zap"
(cd $U/src/zap && GOMODCACHE=$U/gomod GOPATH=$U/gopath go mod download 2>&1 | tail -2)

cat > $U/outline.py <<'END'
import base64, collections, difflib, gzip, hashlib, json, os, pathlib, queue, random, re, shutil, sqlite3, subprocess, sys, threading, time, traceback
P, Counter = pathlib.Path, collections.Counter
W = P(os.environ.get('UPW', '.'))
SRC, BIN = W / 'src', W / 'bin'
SEED, OLD, NEW = 20261224, os.environ.get('UP_OLD', 'v0.64.14'), 'new'
PAIR = OLD != 'v0.64.14'   # two of our own versions: every difference counts
AGAIN = OLD + ', second store'   # the control: what differs between two stores of the same version is no change
MODEL = 'new, with the ranking model'   # v0.64.14 downloads that model by itself, the new version only with this setting (#2465)
LITTLE = 'new, little memory for names'   # only for two of our own versions: names of links that do not fit into memory are looked up in the store
FOLDER, BINARY = {AGAIN: 'two', MODEL: 'mod', LITTLE: 'lit'}, {AGAIN: OLD, MODEL: NEW, LITTLE: NEW}
MEMORY = 'GORTEX_SQLITE_EDGE_TEXTS_MB'
SYSPATH = '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'
ONLY = {'redis': 'src/'}   # where the symbols of a project are drawn from
BAD = []


def say(*a):
    print(*(x.replace('v0.64.14', OLD) if isinstance(x, str) else x for x in a), flush=True)


def check(ok, what):
    say('RESULT', 'ok ' if ok else 'BAD', what)
    if not ok:
        BAD.append(what)
    return ok


# ---------------------------------------------------------------- one version in its own home folder

class Home:
    def __init__(self, version, repo):
        self.v, self.repo, self.d = version, repo, W / f'{FOLDER.get(version, version[:3])}-{repo}'
        shutil.rmtree(self.d, ignore_errors=True)
        self.home, self.path = self.d / 'h', self.d / repo
        for p in (self.home / 'bin', self.d / 'tmp'):
            p.mkdir(parents=True)
        shutil.copy2(BIN / BINARY.get(version, version) / 'gortex', self.home / 'bin' / 'gortex')
        subprocess.run(['cp', '-a', str(SRC / repo), str(self.path)], check=True)
        self.env = {'HOME': str(self.home), 'USER': 'user', 'LOGNAME': 'user', 'LANG': 'C.UTF-8', 'SHELL': '/bin/bash', 'TERM': 'dumb', 'TMPDIR': str(self.d / 'tmp'),
                    'PATH': ':'.join([str(self.home / 'bin'), os.environ.get('UP_GOBIN', ''), SYSPATH]), 'GOMODCACHE': str(W / 'gomod'), 'GOCACHE': str(W / f'gocache-{FOLDER.get(version, version[:3])}'), 'GOPATH': str(W / 'gopath'), 'GOTOOLCHAIN': 'local'}
        self.pid, self.at = None, None   # at: the folder for the commands, if it is not the project
        if version == LITTLE:   # 1 MiB holds about 20,000 names; the small projects get none
            self.env[MEMORY] = '0' if repo in ('fmt', 'composer', 'zap') else '1'
        if version == MODEL:   # the daemon's own configuration file, as docs/configuration.md names it
            (self.home / '.gortex').mkdir()
            (self.home / '.gortex/.gortex.yaml').write_text('search:\n  rerank_embedder: true\n')

    def model(self):
        """the files of the ranking model that this home has now"""
        return sorted(f'{p.name} {p.stat().st_size}' for p in (self.home / '.gortex/models').rglob('*') if p.is_file())

    def run(self, *a, timeout=300):
        with open(self.d / 'tmp/out', 'w+') as o, open(self.d / 'tmp/err', 'w+') as e:   # files, because a daemon could keep a pipe open
            try:
                rc = subprocess.run(['gortex', *a], cwd=self.at or self.path, env=self.env, executable=str(self.home / 'bin/gortex'), stdin=subprocess.DEVNULL, stdout=o, stderr=e, timeout=timeout).returncode
            except subprocess.TimeoutExpired:
                rc = -9
            o.seek(0), e.seek(0)
            return rc, o.read(), e.read()

    def up(self, track=True):
        begin = time.time()
        rc, out, err = self.run('daemon', 'start', '--detach', timeout=900)
        if rc:
            sys.exit(f'RESULT BAD {self.v}: the daemon did not start: {(out + err)[-400:]}')
        for p in P('/proc').iterdir():
            if p.name.isdigit():
                try:
                    if (p / 'cmdline').read_bytes().split(b'\0')[1:3] == [b'daemon', b'start'] and f'HOME={self.home}'.encode() in (p / 'environ').read_bytes().split(b'\0'):
                        self.pid = int(p.name)
                except OSError:
                    pass
        if not track:
            return round(time.time() - begin, 1)
        t = time.time()
        while True:
            rc, out, err = self.run('track', str(self.path), timeout=1800)
            if not rc:
                break
            if time.time() - t > 180:
                sys.exit(f'RESULT BAD {self.v}: {self.repo} is not tracked: {(out + err)[-400:]}')
            time.sleep(1)
        return round(time.time() - t, 1)

    def cpu(self):
        try:
            return sum(map(int, P(f'/proc/{self.pid}/stat').read_text().rsplit(')', 1)[1].split()[11:15])) / os.sysconf('SC_CLK_TCK')
        except (OSError, IndexError):
            return 0

    def settle(self, limit=1500, hold=15, commit='', tree=None):
        """wait until status and repos name no open work and the daemon has been calm for a while
        commit: until the main index is from this commit as well; tree: until this folder is served from a layer of its own commit"""
        begin, calm, used, wall, row, open_work, views = time.time(), None, self.cpu(), time.time(), {}, [], None
        while time.time() - begin < limit:
            time.sleep(2.5)
            open_work = []

            def walk(o, path):
                if isinstance(o, dict):
                    for k, v in o.items():
                        if v and k in ('relations_pending', 'loading', 'rebuild_phase', 'restamp_state', 'work_outstanding'):
                            open_work.append(f'{path}.{k}={json.dumps(v)[:90]}')
                        walk(v, f'{path}.{k}')
                elif isinstance(o, list):
                    for v in o:
                        walk(v, path)
            try:
                s = json.loads(self.run('daemon', 'status', '--format', 'json')[1])
                repos = json.loads(self.run('repos', '--json')[1])
                walk(s, 'status'), walk(repos, 'repos')
                if commit and commit not in [r.get('indexed_commit') for r in repos]:
                    open_work.append('the main index is from another commit')
                open_work += [k for k in ('ready', 'enrichment_complete') if not s.get(k)]
                row = next((r for r in s.get('tracked_repos') or [] if P(r['path']).name == self.repo), {})
                if not row.get('files'):
                    open_work.append('no files yet')
                if commit or tree:
                    before, views = views, self.views()
                    if before != views:
                        open_work.append('the layers still change')
                    if tree and not any(r[:3] == (str(tree[0]), 'active', tree[1]) for r in views[0]):
                        open_work.append(f'the worktree is not served from its commit: {[r[1:] for r in views[0] if r[0] == str(tree[0])]}')
            except ValueError as x:
                open_work.append(str(x))
            now, t = self.cpu(), time.time()
            if (now - used) / (t - wall) > .25:
                open_work.append(f'processor {(now - used) / (t - wall):.0%}')
            used, wall = now, t
            calm = None if open_work else calm or time.time()
            if calm and time.time() - calm > hold:
                return round(calm - begin, 1), row
        check(False, f'{self.v} {self.repo}: not ready after {limit} s: {open_work[:4]}')
        return None, row

    def stop(self):
        self.run('daemon', 'stop')
        for _ in range(240):
            if not P(f'/proc/{self.pid}').exists():
                break
            time.sleep(.5)
        time.sleep(3)

    def store(self):
        c = sqlite3.connect(f'file:{self.home}/.gortex/store/store.sqlite?mode=ro', uri=True, timeout=120)
        for n, key in (('gortex_path_exact', str), ('gortex_path_folded', str.lower)):
            c.create_collation(n, lambda a, b, key=key: (key(a) > key(b)) - (key(a) < key(b)))
        self.main = {t: ' AND view_gen = 0' if 'view_gen' in [r[1] for r in c.execute(f'PRAGMA table_xinfo({t})')] else '' for t in ('nodes', 'edges')}
        self.links = 'edges_text' if c.execute("SELECT 1 FROM sqlite_master WHERE name = 'edges_text'").fetchone() else 'edges'   # with the texts in tables of their own
        return c

    def rows(self):
        """every symbol and every link of the main index: (names of the columns, rows); left out is what says nothing about the code"""
        c, out, one = self.store(), {}, lambda v: sys.intern(v) if isinstance(v, str) else v
        for t, table in (('nodes', 'nodes'), ('edges', self.links)):
            cols = sorted((r[1] for r in c.execute(f'PRAGMA table_xinfo({table})') if r[1] not in NOT_CODE[t]), key=lambda x: (x == 'meta', x))
            out[t] = cols, [tuple(map(one, r)) for r in c.execute(f'SELECT {", ".join(cols)} FROM {table} WHERE 1 = 1{self.main[t]}')]
        c.close()
        return out

    def views(self):
        """what every folder is served from, the published base, and all layers"""
        c = self.store()
        try:
            return (sorted(c.execute("SELECT c.root_path, r.state, coalesce(g.tree_oid, ''), coalesce(r.commit_generation_id, 0), coalesce(r.dirty_generation_id, 0), coalesce(g.base_generation_id, 0)"
                                     " FROM checkout_routes r JOIN checkouts c ON c.checkout_id = r.checkout_id LEFT JOIN view_generations g ON g.generation_id = r.commit_generation_id")),
                    sorted(c.execute('SELECT graph_id, coalesce(active_generation_id, 0) FROM dedicated_graphs')), sorted(c.execute('SELECT generation_id, generation_kind, state FROM view_generations')))
        finally:
            c.close()

    def names(self):
        """how many names the links of this store have, if it keeps them apart"""
        c = self.store()
        n = c.execute('SELECT count(*), sum(length(text)) FROM symbol_ids').fetchone() if self.links == 'edges_text' else None
        c.close()
        return n

    def layers(self):
        c = self.store()
        n = c.execute('SELECT count(*) FROM nodes WHERE view_gen <> 0').fetchone()[0] if self.main['nodes'] else 0
        c.close()
        return n


NOT_CODE = {'nodes': {'view_gen', 'updated_at', 'clone_sig'}, 'edges': {'id', 'view_gen', 'from_key', 'to_key', 'file_key', 'is_unresolved'}}


class Mcp:
    """a small MCP client over `gortex mcp` with the default tools; an unknown client gets its answers as JSON"""

    def __init__(self, home, cwd=None):
        self.h, self.n, self.q, self.shapes, self.unplaced = home, 0, queue.Queue(), {}, set()
        self.p = subprocess.Popen(['bash', '-c', 'gortex mcp; exit $?'], cwd=cwd or home.path, env=home.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(home.d / 'tmp/mcp.err', 'w'), text=True, bufsize=1)
        threading.Thread(target=lambda: [self.q.put(l) for l in self.p.stdout], daemon=True).start()
        self.ask('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'same-questions', 'version': '1.0'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
        self.tools = sorted(t['name'] for t in (self.ask('tools/list', {}).get('result') or {}).get('tools', []))

    def send(self, o):
        self.p.stdin.write(json.dumps(o) + '\n')
        self.p.stdin.flush()

    def ask(self, method, params, timeout=180):
        self.n += 1
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        end = time.time() + timeout
        while time.time() < end:
            try:
                m = json.loads(self.q.get(timeout=1))
            except (queue.Empty, ValueError):
                if self.p.poll() is not None:
                    break
                continue
            if m.get('id') == self.n:
                return m
        return {'error': {'message': 'no answer in time', 'exit': self.p.poll()}}

    def tool(self, name, args):
        """(why it was refused or None, the answer)"""
        m = self.ask('tools/call', {'name': name, 'arguments': args})
        if 'error' in m:
            return 'error: ' + str(m['error'].get('message'))[:160], None
        r = m.get('result') or {}
        text = [c.get('text', '') for c in r.get('content') or [] if c.get('type') == 'text']
        for t in text:
            try:
                o = json.loads(t)
            except ValueError:
                continue
            if isinstance(o, (dict, list)):
                if r.get('isError') or isinstance(o, dict) and o.get('error_code'):
                    return f"refused: {o.get('error_code') if isinstance(o, dict) else ''} {re.sub(r'[0-9]+', 'N', str(o.get('message') if isinstance(o, dict) else o))[:120]}", None
                return None, o
        if r.get('isError'):
            return 'refused: ' + ' '.join(text)[:160], None
        return (None, r['structuredContent']) if r.get('structuredContent') is not None else ('no JSON: ' + ' '.join(text)[:160], None)

    def shape(self, domain, op):
        """{field: the container it belongs to}, as this version's own schema says"""
        if (domain, op) not in self.shapes:
            why, o = self.tool('capabilities', {'domain': domain, 'operation': op, 'detail': 'schema'})
            found = []

            def walk(o):
                if isinstance(o, dict):
                    if isinstance(o.get('input_schema'), dict):
                        found.append(o)
                    for v in o.values():
                        walk(v)
                elif isinstance(o, list):
                    for v in o:
                        walk(v)
            walk(o)
            props = (found[0]['input_schema'].get('properties') or {}) if found else {}
            self.shapes[domain, op] = {f: c for c in ('output', 'options', 'arguments', 'source', 'context') for f in (props.get(c) or {}).get('properties') or {}}
            say(f'  {self.h.v} {domain}.{op}:', f'takes {sorted(props)}; shape {json.dumps(found[0].get("request_shape"))[:200]}' if found else f'no schema: {why or str(o)[:200]}')
        return self.shapes[domain, op]

    def question(self, domain, op, target=None, query=None, **fields):
        fields = {'max_bytes': 0, **fields}
        a = {'kind' if domain == 'analyze' else 'operation': op}
        if target:
            a['target'] = target
        if query:
            a['query'] = query
        for f, v in fields.items():
            if f not in self.shape(domain, op):
                self.unplaced.add(f'{domain}.{op}: {f}')
            a.setdefault(self.shape(domain, op).get(f, 'output'), {})[f] = v
        return self.tool(domain, a)


# ---------------------------------------------------------------- what an answer says, as sets

class Reader:
    def __init__(self, repo, root):
        self.repo, self.root = repo, str(root)

    def path(self, f):
        f = str(f or '')
        f = f[len(self.root) + 1:] if f.startswith(self.root + '/') else f
        return f[len(self.repo) + 1:] if f.startswith(self.repo + '/') else f

    def dicts(self, o):
        if isinstance(o, dict):
            yield o
            for v in o.values():
                yield from self.dicts(v)
        elif isinstance(o, list):
            for v in o:
                yield from self.dicts(v)

    def links(self, o):
        out = {}
        for d in o['edges'] if isinstance(o, dict) and isinstance(o.get('edges'), list) else self.dicts(o):
            f, t = d.get('from') or d.get('from_id'), d.get('to') or d.get('to_id')
            if isinstance(f, str) and isinstance(t, str):
                out[f, t, self.path(d.get('file_path') or d.get('file')), int(d.get('line') or d.get('start_line') or 0), str(d.get('kind') or '')] = str(d.get('origin') or '-')
        return out

    def ids(self, o):
        return [d['id'] for d in self.dicts(o) if isinstance(d.get('id'), str) and ('::' in d['id'] or '/' in d['id'])]

    def impact(self, o):
        return {d['id']: int(level) for level, rows in sorted((o.get('by_depth') or {}).items()) for d in rows or [] if d.get('id')}

    def places(self, o):
        return {(self.path(f), int(l)) for d in self.dicts(o) if (f := d.get('path') or d.get('file_path') or d.get('file')) and (l := d.get('line') or d.get('start_line'))}

    def symbols(self, o):
        return {(str(d.get('name')), str(d.get('kind')), int(d.get('start_line') or d.get('line') or 0)) for d in self.dicts(o) if d.get('name') and d.get('kind')}

    def tests(self, o):
        rows = o.get('test_targets') if isinstance(o, dict) else None
        out = set()
        for r in rows or []:
            if isinstance(r, dict):
                f = self.path(r.get('file') or r.get('file_path') or r.get('path') or r.get('test_file'))
                names = next((v for v in r.values() if isinstance(v, list)), None)
                out |= {(f, str(n.get('name') or n.get('id') if isinstance(n, dict) else n)) for n in names} if names else {(f, str(r.get('name') or r.get('id') or ''))}
            else:
                out.add((self.path(r), ''))
        return out


def cut_marks(o):
    """does the answer say that it is cut"""
    return sorted(k for k, v in o.items() if v and ('trunc' in k or k == 'budget_hit') and not k.startswith('_original')) if isinstance(o, dict) else []



# ---------------------------------------------------------------- the outlines and editing contexts once more, and what the daemon does meanwhile

OLD, MERGE, WAKE = VERSIONS = 'v0.64.14', 'merge', 'wakeup'   # wakeup: the first question in a worktree starts the work on it
REPO, TREE, OPS = 'zap', 'worktree', {'outline': 'summary', 'context': 'editing_context'}
ORDER = [(OLD, MERGE, WAKE), (MERGE, WAKE, OLD), (WAKE, OLD, MERGE), (WAKE, MERGE, OLD), (OLD, WAKE, MERGE), (MERGE, OLD, WAKE)]   # every order once
FIRST = [(OLD, MERGE, WAKE), (WAKE, MERGE, OLD)]   # first starts from a copy of the store
if os.environ.get('PART') == '2':
    ORDER, FIRST = [o[::-1] for o in ORDER], [o[::-1] for o in FIRST]
FILES, CHANGED, SECONDS = 75, 2, 45


def size(tool, o):
    """how many symbols and links an answer lists"""
    if tool == 'outline':
        return len(o.get('nodes') or []), int(o.get('total_edges') or 0)
    return len(o.get('defines') or []), sum(len(o.get(k) or []) for k in ('imports', 'called_by', 'calls'))


def mark(o):
    """what the answer says about itself, if it calls itself unfinished"""
    f = o.get('freshness') if isinstance(o, dict) else None
    return f'{f["graph_freshness"]} {f.get("reason") or f.get("file_reason") or ""}'.strip() if isinstance(f, dict) and f.get('graph_freshness') == 'pending' else ''


def med(values):
    v = sorted(values)
    return round((v[(len(v) - 1) // 2] + v[len(v) // 2]) / 2, 1) if v else None


def awake(home, path):
    """a session in this folder, after its first real answer"""
    m, t = Mcp(home, path), time.time()
    for _ in range(120):
        why, o = m.question('search', 'symbols', query='Logger', limit=10)
        if o and Reader(REPO, path).ids(o):
            return m, round(time.time() - t, 1)
        time.sleep(1.5)
    sys.exit(f'RESULT BAD {home.v}: no answer in {path.name} after 180 s: {why or str(o)[:200]}')


def git(*a, cwd=None):
    return subprocess.run(['git', *a], cwd=cwd or SRC / REPO, capture_output=True, text=True, check=True).stdout.strip()


def choose(home, far):
    """files with symbols that exist in both commits"""
    both = set(git('ls-tree', '-r', '--name-only', 'HEAD').splitlines()) & set(git('ls-tree', '-r', '--name-only', far).splitlines())
    c, r = home.store(), Reader(REPO, home.path)
    have = {r.path(f) for f, in c.execute(f"SELECT DISTINCT file_path FROM nodes WHERE kind IN ('function', 'method', 'type', 'interface'){home.main['nodes']}")}
    c.close()
    out = sorted(f for f in both & have if f.endswith('.go'))
    random.Random(SEED).shuffle(out)
    return out[:FILES]


def keep(home, back=False):
    """a copy of everything the daemon has written, or that copy back in its place"""
    kept = home.d / 'kept'
    a, b = (kept, home.home) if back else (home.home, kept)
    b.mkdir(exist_ok=True)
    for p in list(b.iterdir()):
        if p.name != 'bin':
            shutil.rmtree(p) if p.is_dir() and not p.is_symlink() else p.unlink()
    for p in a.iterdir():
        if p.name != 'bin':
            for s in p.rglob('*') if p.is_dir() else ():
                if s.is_socket():
                    s.unlink()
            subprocess.run(['cp', '-a', str(p), str(b / p.name)], check=True)
    subprocess.run(['sync'])


def prepare(v, far, files):
    """index the project, add the worktree with its changed files, and let its view be built"""
    home = Home(v, REPO)
    tracked = home.up()
    ready, row = home.settle()
    say(f'LISTED {v}:', {k: row.get(k) for k in ('files', 'nodes', 'edges')}, f'tracked in {tracked} s, ready {ready} s later')
    check(bool(row.get('files')), f'{v}: the project is listed with its files')
    files = files or choose(home, far)
    home.tree = home.d / 'wt' / REPO
    git('worktree', 'add', '-q', '--detach', str(home.tree), far, cwd=home.path)
    for i, f in enumerate(files[:CHANGED]):
        with open(home.tree / f, 'a') as o:
            o.write(f'\n\nfunc gortexProbe{i}() int {{ return {i} }}\n')
    m, first = awake(home, home.tree)
    home.oid = git('rev-parse', far + '^{tree}')
    ready, _ = home.settle(420, 30, tree=(home.tree, home.oid))
    routes, base, layers = home.views()
    say(f'VIEW {v}: first answer after {first} s, ready {ready} s later; served from {[r[1:] for r in routes if r[0] == str(home.tree)]}, base {base}, layers {layers}')
    m.p.stdin.close()
    home.stop()
    keep(home)
    return home, files


class Watch:
    """what the daemon does beside the answers"""

    def __init__(self, home):
        self.h, self.c = home, home.store()

    def look(self):
        """the layers being built, and what the worktree is served from"""
        busy = self.c.execute("SELECT generation_kind || ' ' || generation_id FROM view_generations WHERE state = 'building' ORDER BY generation_id").fetchall()
        route = self.c.execute('SELECT r.route_epoch, coalesce(r.commit_generation_id, 0), coalesce(r.dirty_generation_id, 0) FROM checkout_routes r'
                               ' JOIN checkouts c ON c.checkout_id = r.checkout_id WHERE c.root_path = ?', (str(self.h.tree),)).fetchall()
        return ', '.join(r[0] for r in busy), route[0] if route else None

    def built(self, since):
        """layers made after this time, in whole seconds as the store has them"""
        return self.c.execute('SELECT generation_kind, generation_id, state, created_at, published_at FROM view_generations WHERE created_at >= ? OR published_at >= ? ORDER BY generation_id', (int(since), int(since))).fetchall()


def stolen():
    """processor time of this machine: (used by anything, taken by its neighbours), in seconds"""
    f = list(map(int, P('/proc/stat').read_text().split('\n', 1)[0].split()[1:9]))
    return (sum(f) - f[3] - f[4]) / os.sysconf('SC_CLK_TCK'), f[7] / os.sysconf('SC_CLK_TCK')


def log_lines(home, since, until):
    out = []
    for f in sorted((home.home / '.gortex/cache').glob('daemon*.log*')):
        for l in f.read_text(errors='replace').splitlines():
            try:
                j = json.loads(l)
                t = float(j.get('ts', 0))
            except (ValueError, TypeError, AttributeError):
                continue
            if since <= t <= until:
                out.append((t - since, j))
    return sorted(out, key=lambda x: x[0])


ROWS = []   # one dictionary per answer
Q = {}      # the start of each round


def answer(m, home, w, n, tool, f):
    box = m.shape('read', OPS[tool]).get('max_bytes')
    a = {'operation': OPS[tool], 'target': {'file': f}}
    if box:
        a[box] = {'max_bytes': 0}
    cpu, (used, taken), t = home.cpu(), stolen(), time.time()
    why, o = m.tool('read', a)
    ms = (time.time() - t) * 1000
    symbols, links = (0, 0) if why else size(tool, o)
    busy, route = w.look()
    used2, taken2 = stolen()
    ROWS.append(dict(n=n, v=home.v, tool=tool, f=f, ms=ms, at=t - home.t0, symbols=symbols, links=links, mark='' if why else mark(o), why=why, busy=busy, route=route,
                     cpu=home.cpu() - cpu, used=used2 - used, taken=taken2 - taken))
    return ROWS[-1]


def begin(home, n, outside):
    home.at = home.home if outside else None
    home.t0 = time.time()
    home.up(track=False)
    home.at = None
    m, first = awake(home, home.tree)
    for op in OPS.values():
        m.shape('read', op)
    return m, first


def end(home, m, w, n, logs):
    until = time.time()
    built = w.built(home.t0)
    w.c.close()
    m.p.stdin.close()
    home.stop()
    say(f'BUILT {n} | {home.v} | layers made or finished since this start: {[(k, g, s, f"{c - home.t0:+.0f} s", f"{p - home.t0:+.0f} s" if p else "-") for k, g, s, c, p in built]}')
    if logs:
        seen = Counter()
        for t, j in log_lines(home, home.t0, until):
            msg = str(j.get('msg', ''))
            seen[msg] += 1
            if seen[msg] <= 3:
                say(f'LOG {n} | {home.v} | {t:6.2f} s | {j.get("level", "")} | {msg[:110]} | ' + json.dumps({k: v for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace')})[:330])
        say(f'LOG {n} | {home.v} | more of the same: ' + str({k[:70]: v for k, v in seen.items() if v > 3}))


def rounds(homes, files):
    for n, order in enumerate(ORDER, 1):
        for v in order:
            home, outside = homes[v], n % 2 == 0
            m, first = begin(home, n, outside)
            ready, _ = home.settle(150, 10, tree=(home.tree, home.oid))
            w = Watch(home)
            say(f'ROUND {n} | {v} | first answer after {first} s, ready {ready} s later, questions from {time.time() - home.t0:.1f} s after the start on; the daemon was started in {"the home folder" if outside else "the project"}')
            mine = [answer(m, home, w, n, tool, f) for tool in OPS for f in files]
            for r in mine:
                say(f'A {n} | {v} | {r["tool"]} | {r["ms"]:.1f} ms | {r["symbols"]} symbols | {r["links"]} links | {r["why"] or r["mark"] or "-"} | {r["at"]:.2f} s | building: {r["busy"] or "-"} | route {r["route"]} | '
                    f'daemon {r["cpu"] * 1000:.0f} ms, machine {r["used"] * 1000:.0f} ms, taken {r["taken"] * 1000:.0f} ms | {r["f"]}')
            end(home, m, w, n, n <= 2)


def first_starts(homes, files):
    """the store as it was after the index, then a start, and questions from the first answer on"""
    usual = {(t, f): med(r['ms'] for r in ROWS if (r['tool'], r['f']) == (t, f) and r['n'] > 1) for t in OPS for f in files}
    for i, order in enumerate(FIRST, 1):
        for v in order:
            home, n = homes[v], f'F{i}'
            keep(home, back=True)
            m, first = begin(home, n, i % 2 == 0)
            w, mine, stop = Watch(home), [], time.time() + SECONDS
            say(f'ROUND {n} | {v} | first answer after {first} s, questions from {time.time() - home.t0:.1f} s after the start on')
            while time.time() < stop:
                for f in files:
                    mine += [answer(m, home, w, n, tool, f) for tool in OPS]
                    if time.time() >= stop:
                        break
            for s in range(int(mine[0]['at']), int(mine[-1]['at']) + 1):
                r = [x for x in mine if int(x['at']) == s]
                if r:
                    low = [x for x in r if bare(x)]
                    say(f'SECOND {n} | {v} | {s} s | {len(r)} answers | median {med(x["ms"] for x in r)} ms | {med(x["ms"] / usual[x["tool"], x["f"]] * 100 for x in r):.0f} % of the usual time | '
                        f'without links or symbols {len(low)}, of those say so {sum(bool(x["mark"]) for x in low)}, marks {sum(bool(x["mark"]) for x in r)} | building: {", ".join(sorted({x["busy"] for x in r if x["busy"]})) or "-"} | '
                        f'route {sorted({str(x["route"]) for x in r})} | daemon {sum(x["cpu"] for x in r):.2f} s, machine {sum(x["used"] for x in r):.2f} s, taken {sum(x["taken"] for x in r):.2f} s')
            end(home, m, w, n, i == 1)


# outlines without links in all six answers without the 30 ms limit in the first run
NOTHING = {('outline', f) for f in ('benchmarks/kit_test.go', 'internal/level_enabler.go', 'leak_test.go', 'sink_windows_test.go', 'time.go', 'zapcore/clock_test.go', 'zapcore/console_encoder_bench_test.go', 'zapcore/entry_ext_test.go', 'zapgrpc/internal/test/grpc_test.go', 'zapio/example_test.go', 'zaptest/observer/logged_entry_test.go', 'zaptest/testingt.go', 'zaptest/writer.go')}


def bare(r):
    """an outline with symbols, but without a link; an editing context without symbols"""
    return not r['why'] and (r['tool'], r['f']) not in NOTHING and (not r['links'] if r['tool'] == 'outline' else not r['symbols'])


def report():
    say('')
    for tool in OPS:
        for v in VERSIONS:
            rows = [r for r in ROWS if (r['tool'], r['v']) == (tool, v) and isinstance(r['n'], int)]
            low = [r for r in rows if bare(r)]
            per = lambda count: ', '.join(str(count([r for r in rows if r['n'] == n])) for n in range(1, len(ORDER) + 1))
            say(f'ALONE {tool} | {v} | without {"links" if tool == "outline" else "symbols"}: {len(low)} of {len(rows)} (per round {per(lambda z: sum(map(bare, z)))}) | of those say so {sum(bool(r["mark"]) for r in low)} (per round {per(lambda z: sum(bare(r) and bool(r["mark"]) for r in z))})'
                f' | refused {sum(bool(r["why"]) for r in rows)} | median {med(r["ms"] for r in rows)} ms (per round {per(lambda z: med(r["ms"] for r in z))}) | while a layer was built: {sum(bool(r["busy"]) for r in rows)} answers')
    check(not any(r['why'] for r in ROWS), f'no answer was refused ({sum(bool(r["why"]) for r in ROWS)} of {len(ROWS)})')


def go():
    far, homes, files = git('rev-parse', 'HEAD~15'), {}, None
    say(f'the worktree: 15 commits back,{git("diff", "--shortstat", "HEAD", far)}, and {CHANGED} files changed in it; part {os.environ.get("PART")}')
    for v in VERSIONS:
        homes[v], files = prepare(v, far, files)
    say(f'{len(files)} files, the first {CHANGED} are the changed ones: {files}')
    check(len(files) == FILES, f'{FILES} files with symbols ({len(files)})')
    rounds(homes, files)
    say(f'no links there without the limit either: {len([f for t, f in NOTHING if f in files])} of the {len(files)} files')
    check(len([f for t, f in NOTHING if f in files]) == len(NOTHING), 'the same files as in the first run')
    check(not any(r['links'] for r in ROWS if (r['tool'], r['f']) in NOTHING), 'none of them has links now')
    report()
    first_starts(homes, files)
    say('RESULT all good' if not BAD else f'RESULT BAD {len(BAD)} checks failed')


if __name__ == '__main__':
    try:
        go()
    except Exception:
        traceback.print_exc()
        say('RESULT BAD stopped by an error')
END
step "the questions"
python3 -I $U/outline.py
