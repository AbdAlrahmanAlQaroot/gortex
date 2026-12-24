#!/bin/bash
# How long does the daemon read the git history of a large repository (co_change
# links), do questions about the code wait meanwhile, and what does the question
# about files that change together say until then?
# One large repository with its whole history, and a small one in the same store.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
failed=0
say() { echo "RESULT $*"; }
clock() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }
U=/mnt/up
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || exit 1
export UPW=$U UP_GOBIN UP_END=$(($(date +%s) + 110 * 60)); UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin/new $U/src
df -h $U | tail -1; nproc; free -m | sed -n 2p
go build -ldflags "-s -w -X main.version=0.64.15" -o $U/bin/new/gortex ./cmd/gortex/ || exit 1
go clean -cache
git clone -q https://github.com/uber-go/zap $U/src/zap && git -C $U/src/zap checkout -q -B master 5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f || exit 1
git clone -q --single-branch --branch 1.96.0 https://github.com/microsoft/vscode $U/src/vscode && git -C $U/src/vscode checkout -q -B main || exit 1
echo "clones done after $(clock)"
export GOMODCACHE=$U/gomod GOCACHE=$U/gocache GOPATH=$U/gopath GOTOOLCHAIN=local
(cd $U/src/zap && git ls-files '*go.mod' | while read -r m; do (cd "$(dirname "$m")" && go mod download && go build ./... && go vet ./...) >$U/fill.txt 2>&1 || echo "$m: $(tail -1 $U/fill.txt | cut -c1-160)"; done)
unset GOMODCACHE GOCACHE GOPATH GOTOOLCHAIN
git -C $U/src/zap checkout -q -- .
cat > $U/t/lib.py <<'END_OF_LIB'
"""Shared parts of the upgrade test: a home folder per case, a daemon that is measured, comparison of two stores.

READY means all of this in every look for HOLD seconds:
  status     `gortex daemon status` says ready and enrichment_complete, nothing is loading, rebuilding or still owed
  repos      `gortex repos --json` lists no outstanding work
  worktrees  every linked worktree has a ready view (each one is asked a question, because a view is built when it is used)
  cpu        the daemon uses less than a quarter of one processor
Not getting ready in time is a result, not an error of the test."""
import collections, hashlib, json, os, pathlib, queue, re, shutil, sqlite3, subprocess, sys, threading, time

P = pathlib.Path
Counter = collections.Counter
W = P(os.environ['UPW'])
SRC, BIN = W / 'src', W / 'bin'
END = float(os.environ['UP_END'])
GOBIN = os.environ['UP_GOBIN']
SYSPATH = '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'
R = collections.namedtuple('R', 'rc out err s')


class Fail(Exception):
    pass


def say(*a):
    print(time.strftime('%T'), *a, flush=True)


def left():
    return END - time.time()


def mib(n):
    return round(n / 2**20, 1)


def short(r, n=300):
    return f'rc={r.rc} ' + ' / '.join((r.out + '\n' + r.err).split('\n'))[:n].strip(' /')


def show(label, d):
    print(label, ' '.join(f'{k}={json.dumps(v) if isinstance(v, (dict, list)) else v}' for k, v in d.items()), flush=True)


def path_without_go():
    """The system folders, without a go command in them"""
    if not shutil.which('go', path=SYSPATH):
        return SYSPATH
    d = W / 'nogo'
    if not d.exists():
        d.mkdir()
        for s in SYSPATH.split(':'):
            for f in (P(s).iterdir() if P(s).is_dir() else ()):
                if f.name not in ('go', 'gofmt') and not (d / f.name).exists():
                    (d / f.name).symlink_to(f)
    return str(d)


def quit_all():
    """stop every program of this test that still runs"""
    for p in P('/proc').iterdir():
        if p.name.isdigit():
            try:
                if os.readlink(p / 'exe').startswith(str(W)):
                    os.kill(int(p.name), 9)
            except OSError:
                pass


class Box:
    """One home folder with its own copies of the repositories"""

    def __init__(self, name, repos):
        self.d = W / name
        shutil.rmtree(self.d, ignore_errors=True)
        self.home, self.repos, self.snaps = self.d / 'home', self.d / 'repos', self.d / 'snaps'
        for p in (self.home, self.repos, self.snaps, self.d / 'tmp', self.d / 'logs'):
            p.mkdir(parents=True)
        for r in repos:
            subprocess.run(['cp', '-a', str(SRC / r), str(self.repos / r)], check=True)
        self.go, self.v, self.runs = True, None, 0
        self.path = lambda r: self.repos / r

    @property
    def store(self):
        return self.home / '.gortex/store/store.sqlite'

    @property
    def cache(self):
        return self.home / '.gortex/cache'

    def env(self, **more):
        e = {'HOME': str(self.home), 'USER': 'user', 'LOGNAME': 'user', 'LANG': 'C.UTF-8', 'SHELL': '/bin/bash', 'TERM': 'dumb', 'TMPDIR': str(self.d / 'tmp'),
             'PATH': ':'.join([str(self.home / 'bin'), GOBIN, SYSPATH] if self.go else [str(self.home / 'bin'), path_without_go()]),
             'GOMODCACHE': str(W / 'gomod'), 'GOCACHE': str(W / 'gocache'), 'GOPATH': str(W / 'gopath'), 'GOTOOLCHAIN': 'local'}
        e.update({k: str(v) for k, v in more.items()})
        return e

    def install(self, version):
        b = self.home / 'bin'
        b.mkdir(exist_ok=True)
        shutil.copy2(BIN / version / 'gortex', b / '.next')
        os.replace(b / '.next', b / 'gortex')
        self.v = version

    def run(self, argv, timeout=120, cwd=None, **more):
        t = time.time()
        n = f'{threading.get_ident()}-{time.monotonic_ns()}'
        fo, fe = self.d / f'tmp/o{n}', self.d / f'tmp/e{n}'
        try:   # files, not pipes: a daemon that a command leaves behind must not keep this waiting
            with open(fo, 'wb') as o, open(fe, 'wb') as e:
                p = subprocess.Popen(argv, cwd=cwd or self.repos, env=self.env(**more), stdin=subprocess.DEVNULL, stdout=o, stderr=e)
                try:
                    rc = p.wait(timeout)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
                    rc = -9
            txt = lambda f: f.read_text(errors='replace')
            return R(rc, txt(fo), txt(fe) + ('' if rc != -9 else f'[stopped after {timeout} s]'), round(time.time() - t, 3))
        finally:
            fo.unlink(missing_ok=True)
            fe.unlink(missing_ok=True)

    def sh(self, cmd, **k):
        return self.run(['bash', '-c', cmd], **k)

    def call(self, tool, args, repo, timeout=120):
        return self.run(['gortex', 'call', tool, '--json', json.dumps(args), '--format', 'json', '--index', str(repo), '--quiet'], timeout=timeout, cwd=repo)

    def git(self, repo, *a):
        r = subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'gc.auto=0', *a], cwd=repo, env=self.env(), capture_output=True, text=True)
        if r.returncode:
            raise Fail(f'git {" ".join(a)}: {r.stderr.strip()[:200]}')
        return r.stdout.strip()

    def keep(self, name):
        subprocess.run(['rm', '-rf', str(self.snaps / name)], check=True)
        subprocess.run(['cp', '-a', str(self.home), str(self.snaps / name)], check=True)

    def use(self, name):
        subprocess.run(['rm', '-rf', str(self.home)], check=True)
        subprocess.run(['cp', '-a', str(self.snaps / name), str(self.home)], check=True)

    def snap(self, name):
        return self.snaps / name / '.gortex/store/store.sqlite'

    def files(self):
        d = self.store.parent
        return {f.name: mib(f.stat().st_size) for f in sorted(d.iterdir()) if f.is_file()} if d.exists() else {}


class Daemon:
    def __init__(self, box, tag, args='', limit=900, trees=(), before='', **extra):
        self.b, self.tag, self.trees = box, tag, list(trees)
        box.runs += 1
        if box.cache.exists():
            for f in box.cache.glob('daemon*.log*'):   # every start gets its own log
                shutil.move(str(f), str(box.d / 'logs' / f'{box.runs - 1:02d}-{f.name}'))
        self.pid, self.quit, self.peak, self.series, self.status, self.why, self.ready, self.m = None, False, Counter(), [], {}, {}, {}, {}
        self.t0 = time.time()
        self.th = threading.Thread(target=self.sample, daemon=True)
        self.th.start()
        self.r = box.sh(f'{before}gortex daemon start --detach {args}'.strip(), timeout=limit, **extra)
        self.up = self.at()
        while not self.r.rc and not self.pid and self.at() < self.up + 5:
            self.pid = self.pid or self.find()
            time.sleep(.05)

    def at(self):
        return round(time.time() - self.t0, 2)

    def find(self):
        home = f'HOME={self.b.home}'.encode()
        for p in P('/proc').iterdir():
            if p.name.isdigit():
                try:
                    c = (p / 'cmdline').read_bytes().split(b'\0')
                    if len(c) > 2 and c[0].endswith(b'gortex') and c[1:3] == [b'daemon', b'start']:
                        e = (p / 'environ').read_bytes().split(b'\0')
                        if home in e and b'GORTEX_DAEMON_CHILD=1' in e:
                            return int(p.name)
                except OSError:
                    pass

    def children(self):
        kids = collections.defaultdict(list)
        for p in P('/proc').iterdir():
            if p.name.isdigit():
                try:
                    kids[int((p / 'stat').read_text().rsplit(')', 1)[1].split()[1])].append(int(p.name))
                except (OSError, ValueError, IndexError):
                    pass
        out, todo = [], [self.pid]
        while todo:
            for k in kids.get(todo.pop(), ()):
                out.append(k)
                todo.append(k)
        return out

    def sample(self):
        n = 0
        while not self.quit:
            try:
                now = Counter()
                try:
                    for f in os.scandir(self.b.store.parent):
                        k = 'wal' if f.name == 'store.sqlite-wal' else 'store' if f.name == 'store.sqlite' else 'backup' if '.backup' in f.name else 'other'
                        now[k] += f.stat().st_size
                except OSError:
                    pass
                now['disk'] = sum(now.values())
                if self.pid is None and n % 2 == 0:
                    self.pid = self.find()
                if self.pid:
                    s = dict(re.findall(r'^(VmHWM|VmRSS|RssAnon):\s+(\d+)', P(f'/proc/{self.pid}/status').read_text(), re.M))
                    now['rss_top'], now['anon'] = int(s.get('VmHWM', 0)) * 1024, int(s.get('RssAnon', 0)) * 1024
                    if n % 10 == 0:
                        for k in self.children():
                            try:
                                now['helpers'] += int(re.search(r'^VmRSS:\s+(\d+)', P(f'/proc/{k}/status').read_text(), re.M)[1]) * 1024
                            except (OSError, TypeError):
                                pass
                for k, v in now.items():
                    self.peak[k] = max(self.peak[k], v)
                self.series.append((self.at(), now['wal'], now['store'], now['disk']))
            except Exception:
                pass
            n += 1
            time.sleep(.1)

    def alive(self):
        return self.pid is not None and P(f'/proc/{self.pid}').exists()

    def cpu(self):
        try:
            f = P(f'/proc/{self.pid}/stat').read_text().rsplit(')', 1)[1].split()
            return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')
        except (OSError, IndexError):
            return 0

    def first_answers(self, wanted, limit=600):
        """{repository: seconds until the first right answer}, and what was said before"""
        got, said = {}, {}
        while len(got) < len(wanted) and self.at() < limit and self.alive():
            for repo, sym in wanted.items():
                if repo not in got:
                    r = self.b.call('search_symbols', {'query': sym}, self.b.path(repo), timeout=60)
                    if r.rc == 0 and f'::{sym}' in r.out:
                        got[repo] = self.at()
                    else:
                        said.setdefault(re.sub(r'[0-9.]+', 'N', (r.err or r.out).strip().replace('\n', ' '))[:230], self.at())
            time.sleep(.2)
        return got, said

    def why_not(self):
        why = {'status': [], 'repos': [], 'worktrees': []}
        r = self.b.sh('gortex daemon status --format json', timeout=60)
        try:
            s = self.status = json.loads(r.out)
        except ValueError:
            why['status'].append('no answer: ' + short(r, 160))
            s = {}
        if s:
            why['status'] += [f'{k}=false' for k in ('ready', 'enrichment_complete') if not s.get(k)]
            if s.get('warmup_incomplete'):
                why['status'].append('incomplete: ' + str(s.get('warmup_incomplete_reason'))[:100])
            if (s.get('enrichment') or {}).get('running'):
                why['status'].append('checking: ' + json.dumps(s['enrichment'])[:140])

        def walk(o, path, into):
            if isinstance(o, dict):
                for k, v in o.items():
                    if v and k in ('relations_pending', 'loading', 'rebuild_phase', 'restamp_state', 'work_outstanding'):
                        into.append(f'{path}.{k}={json.dumps(v)[:140]}')
                    walk(v, f'{path}.{k}', into)
            elif isinstance(o, list):
                for i, v in enumerate(o):
                    walk(v, f'{path}[{i}]', into)
        walk(s, 'status', why['status'])
        r = self.b.sh('gortex repos --json', timeout=60)
        try:
            walk(json.loads(r.out), 'repos', why['repos'])
        except ValueError:
            why['repos'].append('no answer: ' + short(r, 160))
        for tree, main, sym in self.trees:
            r = self.b.run(['gortex', 'repos', 'explain-view', str(tree), '--index', str(main)], timeout=60)
            if 'ready=true' not in r.out:
                q = self.b.call('search_symbols', {'query': sym}, tree, 60)
                why['worktrees'].append(f'{tree.name}: {short(r, 200)} | asked: {short(q, 120)}')
        return why

    def settle(self, name, limit=900, hold=15):
        start, okay, used, wall, parts = time.time(), None, self.cpu(), time.time(), {}
        limit = min(limit, max(45, left() - 90))
        while time.time() - start < limit:
            if not self.alive():
                self.pid = self.pid if self.pid and P(f'/proc/{self.pid}').exists() else self.find()
                if not self.pid:
                    say(name, 'THE DAEMON IS GONE', self.at())
                    return {'gone_at': self.at()}
            time.sleep(2.5)
            why, now, t = self.why_not(), self.cpu(), time.time()
            busy = (now - used) / (t - wall)
            used, wall = now, t
            why['cpu'] = [f'{busy:.0%}'] if busy > .25 else []
            for k, v in why.items():
                if v:
                    parts.pop(k, None)
                    self.why = why
                else:
                    parts.setdefault(k, round(t - self.t0, 1))
            if any(why.values()):
                okay = None
            else:
                okay = okay or t
                if t - okay >= hold:
                    return {'ready_at': round(okay - self.t0, 1), 'waited': round(okay - start, 1), 'parts': parts}
        say(name, 'NOT READY IN TIME', json.dumps({k: v[:4] for k, v in why.items() if v})[:900])
        return {'not_ready_within': round(limit), 'parts': parts, 'still': {k: v[:2] for k, v in why.items() if v}}

    def events(self):
        """[(seconds, message, fields)] of this start"""
        out = []
        for f in sorted(self.b.cache.glob('daemon*.log*')) if self.b.cache.exists() else ():
            for l in f.read_text(errors='replace').splitlines():
                if l.startswith('{'):
                    try:
                        j = json.loads(l)
                        out.append((round(float(j.get('ts', 0)) - self.t0, 2), j.get('msg', ''), j))
                    except ValueError:
                        pass
        return sorted(out, key=lambda x: x[0])

    def timeline(self):
        t = {'start_returned': self.up}
        for s, m, j in self.events():
            if m == 'daemon: backed up the store before its schema upgrade':
                t['backup_took'] = j.get('elapsed')
            elif m == 'daemon: upgrading the store schema without a backup':
                t['no_backup'] = j.get('reason')
            elif m == 'daemon: schema migration complete':
                t.setdefault('schema_steps', {})[str(j.get('version'))] = j.get('elapsed')
                t['schema_done_at'] = s
            elif m == 'daemon: graph queryable':
                t['queryable_at'] = s
            elif m == 'daemon: enrichment complete':
                t['start_work_done_at'] = s
            elif m == 'daemon: reconciled repo from snapshot':
                t.setdefault('reread', {})[j.get('prefix', '?')] = [j.get('route'), j.get('stale_files_reindexed'), round(float(j.get('elapsed') or 0), 1)]
            elif m == 'semantic enrichment starting' and j.get('provider') == 'go-types':
                t.setdefault('go_check', []).append([j.get('repo'), s])
            elif m == 'semantic enrichment complete' and j.get('provider') == 'go-types' and t.get('go_check'):
                t['go_check'][-1] += [s, {k: j.get(k) for k in ('confirmed', 'added', 'partial', 'degraded') if j.get(k)}]
        return t

    def wal_until(self, t):
        return mib(max([w for a, w, *_ in self.series if a <= t] or [0]))

    def log(self, pattern, n=12, width=330):
        hit = [(s, m, j) for s, m, j in self.events() if re.search(pattern, m + ' ' + json.dumps(j), re.I)]
        for s, m, j in hit[:n]:
            say(f'   log {s:8.2f}', m, json.dumps({k: v for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace')})[:width])
        return hit

    def stop(self, kill=False):
        if kill and self.pid:
            os.kill(self.pid, 9)
        t = time.time()
        r = self.b.sh('gortex daemon stop', timeout=300) if not kill else R(0, '', '', 0)
        while self.alive() and time.time() - t < 320:
            time.sleep(.1)
        if self.alive():
            say(self.tag, 'did not stop in time, stopped by force:', short(r))
            os.kill(self.pid, 9)
            time.sleep(1)
        self.quit = True
        self.th.join(5)
        self.took_stop = round(time.time() - t, 1)
        return r

    def sizes(self):
        return {'peak_log_MiB': mib(self.peak['wal']), 'peak_disk_MiB': mib(self.peak['disk']), 'peak_memory_MiB': mib(self.peak['rss_top']),
                'peak_own_memory_MiB': mib(self.peak['anon']), 'peak_helpers_MiB': mib(self.peak['helpers']), 'files_after_MiB': self.b.files()}


# ---- reading a store -------------------------------------------------------------------------------------------------

def ro(path):
    return sqlite3.connect(f'{P(path).resolve().as_uri()}?mode=ro', uri=True, timeout=20)


def one(path, sql, *a):
    c = ro(path)
    try:
        return c.execute(sql, a).fetchall()
    finally:
        c.close()


def version(path):
    return one(path, 'PRAGMA user_version')[0][0]


def columns(c, table):
    return [r[1] for r in c.execute(f'PRAGMA table_xinfo({table})')]


def shape(c):
    k = columns(c, 'edges')
    made = [f"nullif({x},'')" for x in ('semantic_source', 'origin') if x in k]
    return f"coalesce({','.join(made + [repr('(none)')])})", 'view_gen = 0' if 'view_gen' in k else '1 = 1'


def go_links(path):
    """links that only the Go compiler check made, in the main copy"""
    c = ro(path)
    try:
        made, main = shape(c)
        return c.execute(f"SELECT count(*) FROM edges WHERE {main} AND {made} = 'go-types'").fetchone()[0]
    finally:
        c.close()


def edges(path):
    c = ro(path)
    try:
        made, main = shape(c)
        i = sys.intern
        return {(i(f), i(t), i(k), i(p), l): i(m) for f, t, k, p, l, m in c.execute(f'SELECT from_id, to_id, kind, file_path, line, {made} FROM edges WHERE {main}')}
    finally:
        c.close()


def nodes(path):
    c = ro(path)
    try:
        main = 'view_gen = 0' if 'view_gen' in columns(c, 'nodes') else '1 = 1'
        return dict(c.execute(f'SELECT id, kind FROM nodes WHERE {main}'))
    finally:
        c.close()


def repo_of(e):
    p = e[3] or e[0]
    return p.split('/', 1)[0] if '/' in p and '::' not in p.split('/', 1)[0] else '(outside)'


def compare(title, a_path, b_path, a='upgraded', b='fresh', examples=1, limit=40):
    """Links and symbols of the main copy in two stores. Prints kind, number and an example of every difference."""
    x, y = edges(a_path), edges(b_path)
    more, less = x.keys() - y.keys(), y.keys() - x.keys()
    total = {}
    for r in sorted({repo_of(e) for e in x} | {repo_of(e) for e in y}):
        kx, ky = Counter(e[2] for e in x if repo_of(e) == r), Counter(e[2] for e in y if repo_of(e) == r)
        dm, dl = Counter(e[2] for e in more if repo_of(e) == r), Counter(e[2] for e in less if repo_of(e) == r)
        total[r] = {a: sum(kx.values()), b: sum(ky.values()), f'only_{a}': sum(dm.values()), f'only_{b}': sum(dl.values())}
        show(f'LINKS {title} {r}:', total[r])
        for k in sorted(set(dm) | set(dl), key=lambda k: -(dm[k] + dl[k])):
            print(f'      {k:24} {a} {kx[k]:7,} {b} {ky[k]:7,}   only {a} {dm[k]:5,}   only {b} {dl[k]:5,}')
    for name, some, src in ((f'only {a}', more, x), (f'only {b}', less, y)):
        by = collections.defaultdict(list)
        for e in some:
            by[(repo_of(e), e[2], src[e])].append(e)
        for (r, k, m), es in sorted(by.items(), key=lambda z: -len(z[1]))[:limit]:
            for e in sorted(es)[:examples]:
                print(f'      {name}: {r} {k} made by {m}: {len(es)}, e.g. {e[0]} -> {e[1]} @{e[3]}:{e[4]}')
    other = Counter((repo_of(e), e[2], y[e], x[e]) for e in x.keys() & y.keys() if x[e] != y[e])
    for (r, k, m1, m2), n in other.most_common(12):
        print(f'      same link, other origin: {r} {k} {b}: {m1}, {a}: {m2}: {n}')
    nx, ny = nodes(a_path), nodes(b_path)
    for name, some, src in ((f'only {a}', nx.keys() - ny.keys(), nx), (f'only {b}', ny.keys() - nx.keys(), ny)):
        by = collections.defaultdict(list)
        for n in some:
            by[src[n]].append(n)
        for k, ns in sorted(by.items(), key=lambda z: -len(z[1]))[:12]:
            print(f'      symbols {name}: {k}: {len(ns)}, e.g. {sorted(ns)[0]}')
    sys.stdout.flush()
    return {'links': total, 'more': len(more), 'less': len(less), 'other_origin': sum(other.values()),
            'symbols_more': len(nx.keys() - ny.keys()), 'symbols_less': len(ny.keys() - nx.keys())}


def pick(path, repo, ranks=(0, 2, 5, 10, 25, 60, 120)):
    """a few functions of a repository, from the most used to rarely used ones"""
    rows = one(path, "SELECT e.to_id, n.name, count(*) c FROM edges e JOIN nodes n ON n.id = e.to_id AND n.view_gen = 0 WHERE e.view_gen = 0 AND e.kind IN ('calls', 'references') "
                     "AND n.kind IN ('function', 'method') AND n.repo_prefix = ? GROUP BY 1 ORDER BY c DESC, 1", repo)
    return [(rows[i][0], rows[i][1]) for i in ranks if i < len(rows)]


def rows_of(text):
    """the rows of an answer, without times and positions in the list"""
    rows = set()

    def walk(o, key):
        if isinstance(o, dict):
            f = o.get('from') or o.get('from_id') or o.get('id') or o.get('caller')
            if isinstance(f, str) and ('/' in f or '::' in f):
                rows.add((key, f, str(o.get('to') or o.get('to_id') or ''), str(o.get('file_path') or o.get('file') or ''), str(o.get('line') or o.get('start_line') or ''), str(o.get('kind') or ''), str(o.get('origin') or '')))
            for k, v in o.items():
                walk(v, k)
        elif isinstance(o, list):
            for v in o:
                walk(v, key)
    walk(json.loads(text), '')
    return rows


def ask(d, symbols, places):
    """{(place, tool, symbol): rows or the refusal}"""
    got = {}
    for place, where in places.items():
        for sid, name in symbols:
            for tool, args in (('get_callers', {'id': sid, 'depth': 1, 'limit': 500}), ('find_usages', {'id': sid, 'limit': 500}), ('search_symbols', {'query': name, 'limit': 20})):
                r = d.b.call(tool, args, where)
                try:
                    if r.rc:
                        raise ValueError
                    got[place, tool, sid] = rows_of(r.out)
                except ValueError:
                    got[place, tool, sid] = short(r, 200)
    return got


def compare_answers(title, x, y, a='upgraded', b='fresh', limit=30):
    same = diff = origin = refused = 0
    for k in sorted(x.keys() | y.keys()):
        p, q = x.get(k), y.get(k)
        if isinstance(p, str) or isinstance(q, str):
            refused += 1
            if p != q or refused <= 3:
                print(f'      refused {k}: {a}: {p if isinstance(p, str) else len(p or ())} | {b}: {q if isinstance(q, str) else len(q or ())}')
            continue
        if p == q:
            same += 1
            continue
        cut = lambda s: {r[:6] for r in s}
        if cut(p) == cut(q):
            origin += 1
            continue
        diff += 1
        if diff <= limit:
            m, l = sorted(cut(p) - cut(q)), sorted(cut(q) - cut(p))
            f = lambda r: f'{r[0]} {r[1]} {r[5]} @{r[3]}:{r[4]}'
            print(f'      answer differs {k}: {a} {len(p)} rows, {b} {len(q)} rows; only {a} {len(m)} {f(m[0]) if m else ""}; only {b} {len(l)} {f(l[0]) if l else ""}')
    s = {'asked': len(x.keys() | y.keys()), 'same': same, 'other_origin_only': origin, 'different': diff, 'refused': refused}
    show(f'ANSWERS {title}:', s)
    return s


def records(path):
    """contract records of the main copy: {repository: {version: number}}"""
    out = collections.defaultdict(dict)
    for r, v, n in one(path, 'SELECT repo_prefix, version, count(*) FROM generation_contract_boundary_receipt WHERE view_gen = 0 GROUP BY 1, 2'):
        out[r][v.rsplit('-', 1)[-1]] = n
    return dict(out)


def sha(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()[:16]


class Mcp:
    """A small MCP client over `gortex mcp`"""

    def __init__(self, box, client, cwd, **extra):
        self.err = open(box.d / 'tmp' / f'mcp-{time.monotonic_ns()}.err', 'w+')
        self.p = subprocess.Popen(['gortex', 'mcp'], cwd=cwd, env=box.env(**extra), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, text=True, bufsize=1)
        self.q, self.n = queue.Queue(), 0
        threading.Thread(target=lambda: [self.q.put(l) for l in self.p.stdout], daemon=True).start()
        self.hello = self.ask('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': client, 'version': '1.0'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def send(self, o):
        self.p.stdin.write(json.dumps(o) + '\n')
        self.p.stdin.flush()

    def wait(self, want, timeout=90):
        end = time.time() + timeout
        while time.time() < end:
            try:
                m = json.loads(self.q.get(timeout=1))
            except (queue.Empty, ValueError):
                if self.p.poll() is not None:
                    break
                continue
            if want(m):
                return m
        return {'error': {'message': 'no answer in time', 'exit': self.p.poll()}}

    def ask(self, method, params, timeout=90):
        self.n += 1
        n = self.n
        self.send({'jsonrpc': '2.0', 'id': n, 'method': method, 'params': params})
        return self.wait(lambda m: m.get('id') == n, timeout)

    def tool(self, name, args, timeout=90):
        """(is it an error, text)"""
        m = self.ask('tools/call', {'name': name, 'arguments': args}, timeout)
        if 'error' in m:
            return True, json.dumps(m['error'])
        r = m.get('result', {})
        t = '\n'.join(c.get('text', '') for c in r.get('content', []) if c.get('type') == 'text')
        return bool(r.get('isError')), t or json.dumps(r.get('structuredContent', r))

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()
        self.err.seek(0)
        return self.err.read()
END_OF_LIB
cat > $U/t/trial.py <<'END_OF_TRIAL'
"""One large history is read in several starts, while two agents ask about the code all the time.

Fixed before the data: every question gets a real answer, there are at least 5 of each kind while a history is read,
and the slowest of them takes at most 1 second longer than the slowest one afterwards."""
from lib import *

REPOS, STARTS = ['vscode', 'zap'], 5
bad = 0


def result(ok, text):
    global bad
    bad += not ok
    print('RESULT', 'ok  ' if ok else 'BAD ', text, flush=True)


def questions(sid, name):
    """the calls of an agent, each with the text that a real answer has to contain"""
    out = {'format': 'json'}
    yield 'search', 'search', {'operation': 'symbols', 'query': name, 'options': {'limit': 20}, 'output': out}, f'::{name}'
    yield 'usages', 'relations', {'operation': 'usages', 'target': {'symbol': sid}, 'options': {'limit': 50}, 'output': out}, '::'
    yield 'callers', 'relations', {'operation': 'callers', 'target': {'symbol': sid}, 'options': {'depth': 1, 'limit': 50}, 'output': out}, '::'


def asker(d, repo, symbols, stop, out):
    try:
        m, n = Mcp(d.b, 'check', d.b.path(repo)), 0
        while not stop.is_set():
            sid, name = symbols[n % len(symbols)]
            for kind, tool, args, want in questions(sid, name):
                t = time.time() - d.t0
                wrong, text = m.tool(tool, args)
                out.append((t, time.time() - d.t0 - t, kind, repo, text[:300] if wrong or want not in text else None))
            n += 1
        m.close()
    except Exception as e:
        out.append((time.time() - d.t0, 0, 'client', repo, repr(e)))


def together(d, file, stop, out):
    """what an agent hears about the files that change together with <file>, whenever it changes"""
    try:
        m, last = Mcp(d.b, 'check-together', d.b.path('vscode')), None
        while not stop.is_set():
            wrong, text = m.tool('analyze', {'kind': 'co_change', 'target': {'file': str(d.b.path('vscode') / file)}, 'output': {'format': 'json'}})
            try:
                j = json.loads(text)
                now = {k: j.get(k) for k in ('mining_in_progress', 'note') if j.get(k) is not None} | {'files': j.get('total')}
            except ValueError:
                now = {'refused': wrong, 'text': text[:300]}
            if now != last:
                out.append((round(time.time() - d.t0, 2), now))
                last = now
            time.sleep(.05)
        m.close()
    except Exception as e:
        out.append((time.time() - d.t0, repr(e)))


def watch(d, seen, stop):
    """{repository: (seconds, links)}: when the store says that its history was read"""
    while not stop.is_set():
        try:
            for r, n in one(d.b.store, "SELECT repo_prefix, coverage FROM enrichment_state WHERE provider = '__cochange__'"):
                seen.setdefault(r, (round(time.time() - d.t0, 2), int(n)))
        except sqlite3.Error:
            pass
        time.sleep(.05)


def threads(*jobs):
    ts = [threading.Thread(target=f, args=a, daemon=True) for f, a in jobs]
    for t in ts:
        t.start()
    return ts


def lasted(d, seen):
    """seconds each history took: they are read one after the other, from the end of the start's work"""
    at, out = d.timeline().get('start_work_done_at') or 0, {}
    for r, (t, n) in sorted(seen.items(), key=lambda x: x[1]):
        out[r], at = round(t - at, 2), t
    return out


b = Box('mining', REPOS)
(b.home / '.gortex').mkdir()
(b.home / '.gortex/config.yaml').write_text('repos:\n' + ''.join(f'  - path: {b.path(r)}\n    name: {r}\n' for r in REPOS))
for r in REPOS:
    t = time.time()
    log = subprocess.run(['git', 'log', '--no-merges', '-n', '1500', '--name-only', '--format=%x00'], cwd=b.path(r), env=b.env(), capture_output=True, text=True).stdout
    took = time.time() - t
    sizes = sorted(len([l for l in c.splitlines() if l.strip()]) for c in log.split('\0')[1:])
    show(f'HISTORY {r}:', {'commits': int(b.git(b.path(r), 'rev-list', '--count', 'HEAD')), 'files': len(b.git(b.path(r), 'ls-files').splitlines()), 'git_log_s': round(took, 2),
                           'commits_read': len(sizes), 'files_per_commit_median': sizes[len(sizes) // 2], 'commits_with_2_to_40_files': sum(2 <= n <= 40 for n in sizes)})
try:
    b.install('new')
    d, seen, stop = Daemon(b, 'first', limit=5400), {}, threading.Event()
    if d.r.rc:
        raise Fail('the daemon did not start: ' + short(d.r, 600))
    ts = threads((watch, (d, seen, stop)))
    while len(seen) < len(REPOS) and left() > 1200 and d.alive():
        time.sleep(1)
    say('settled:', json.dumps(d.settle('first', limit=3600, hold=20)))
    stop.set()
    print('FIRST INDEX: start work done at', d.timeline().get('start_work_done_at'), 's, histories read at', seen, 'took', lasted(d, seen), flush=True)
    d.stop()
    show('SIZES first index:', d.sizes())
    c = sqlite3.connect(b.store)
    print('fold the log:', c.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchall())
    size = {r: (n, c.execute('SELECT count(*) FROM edges WHERE view_gen = 0 AND file_path >= ? AND file_path < ?', (r + '/', r + '0')).fetchone()[0])
            for r, n in c.execute("SELECT repo_prefix, count(*) FROM nodes WHERE view_gen = 0 GROUP BY 1") if r in REPOS}
    links = c.execute("SELECT count(*) FROM edges WHERE kind = 'co_change'").fetchone()[0]
    file = c.execute("SELECT from_id, count(*) n FROM edges WHERE kind = 'co_change' AND from_id LIKE 'vscode/%' GROUP BY 1 ORDER BY n DESC, 1 LIMIT 1").fetchone()
    c.execute("DELETE FROM edges WHERE kind = 'co_change'")
    c.execute("DELETE FROM enrichment_state WHERE provider = '__cochange__'")
    c.commit()
    c.execute('PRAGMA wal_checkpoint(TRUNCATE)')
    c.close()
    print('STORE: symbols and links per repository', size, 'co_change links', links, 'most of them:', file, b.files(), flush=True)
    result(size.get('vscode', (0,))[0] > 100000 and size.get('zap', (0,))[0] > 1000 and links > 100 and file is not None, f'both repositories are indexed and their histories read: {size}, {links} links')
    b.keep('without')
    symbols = {r: pick(b.snap('without'), r, (3, 10, 25, 60, 120, 300)) for r in REPOS}
    while_reading, afterwards, took = [], [], collections.defaultdict(list)
    for n in range(STARTS):
        if left() < 420:
            print('RESULT note: no time for', STARTS - n, 'of the starts')
            break
        b.use('without')
        d, seen, stop, out, heard = Daemon(b, f'start-{n + 1}'), {}, threading.Event(), [], []
        if d.r.rc:
            raise Fail(f'{d.tag} did not start: {short(d.r, 600)}')
        ts = threads((watch, (d, seen, stop)), (together, (d, file[0].split('/', 1)[1], stop, heard)), *((asker, (d, r, symbols[r], stop, out)) for r in REPOS))
        while len(seen) < len(REPOS) and d.at() < 300:
            time.sleep(.1)
        time.sleep(20)
        stop.set()
        for t in ts:
            t.join(100)
        begun, over = d.timeline().get('start_work_done_at') or 0, max([t for t, _ in seen.values()] or [0])
        for r, s in lasted(d, seen).items():
            took[r].append(s)
        meanwhile = [x for x in out if x[0] + x[1] > begun and x[0] < over]
        while_reading += meanwhile
        afterwards += [x for x in out if x[0] >= over + 1]
        print(f'START {n + 1}: start work done at {begun} s, histories read {seen}, took {lasted(d, seen)}, {len(meanwhile)} questions meanwhile; about files that change together:', flush=True)
        for t, x in heard:
            print('     ', t, 's:', json.dumps(x))
        result(set(seen) == set(REPOS) and sum(k for _, k in seen.values()) == links, f'start {n + 1}: both histories were read again: {seen}')
        d.stop()
        if not meanwhile or all(x[4] for x in out):
            raise Fail(f'no real answer in {len(out)} questions, e.g. {out[:2]}')
    print('READING one history took, in all starts:', {r: v for r, v in took.items()}, flush=True)
    top = collections.defaultdict(float)
    for name, some in (('while a history is read', while_reading), ('afterwards', afterwards)):
        for kind in ('search', 'usages', 'callers'):
            v = sorted(x[1] for x in some if x[2] == kind and not x[4])
            if v:
                top[name] = max(top[name], v[-1])
                print(f'QUESTIONS {name}: {kind} answered {len(v)}, median {v[len(v) // 2] * 1000:.0f} ms, p95 {v[int(len(v) * .95)] * 1000:.0f} ms, max {v[-1] * 1000:.0f} ms')
            result(len(v) >= 5, f'{name}: {len(v)} {kind} questions got a real answer')
    wrong = [x for x in while_reading + afterwards if x[4]]
    for x in wrong[:5]:
        print('      no real answer:', x)
    result(not wrong, f'{len(wrong)} of {len(while_reading) + len(afterwards)} questions got no real answer')
    a, z = top['while a history is read'], top['afterwards']
    for name, some in (('while a history is read', while_reading), ('afterwards', afterwards)):
        real = [x for x in some if not x[4]]
        for limit in (z + 1, 1, .5):
            slow = [x for x in real if x[1] > limit]
            print(f'SLOW {name}: {len(slow)} of {len(real)} questions took more than {limit:.2f} s', dict(Counter(f'{x[2]} {x[3]}' for x in slow)), 'longest', [round(x[1], 2) for x in sorted(slow, key=lambda x: -x[1])[:12]])
    result(0 < a <= z + 1, f'the slowest question took {a:.2f} s while a history was read and {z:.2f} s afterwards')
except Exception as e:
    import traceback
    traceback.print_exc()
    result(False, f'stopped: {e!r}')
quit_all()
sys.exit(bad > 0)
END_OF_TRIAL
python3 $U/t/trial.py 2>&1 || failed=1
say "end after $(clock), failed=$failed"
exit $failed
