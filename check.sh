#!/bin/bash
# What does it cost to rebuild the contract records that v0.64.12 wrote? The version under test is the commit below this branch's own one.
# Every part does the same on its own machine with its own index, to show how much the numbers vary.
# RESULT lines have the outcome, NUMBERS, LANE and SAVES the values. The script ends with an error if a number is missing.
set -uo pipefail
MINUTES=${MINUTES:-160}
export UP_END=$(($(date +%s) + MINUTES * 60))
fail() { echo "RESULT: FAIL, $1"; exit 1; }
step() { echo "== $(date '+%T') $*"; }

step "the machine, part ${PART:-1}"
nproc; grep -m1 'model name' /proc/cpuinfo; free -m | sed -n 1,2p; df -h / /mnt 2>/dev/null; uname -r; go version; python3 -c 'import sqlite3, sys; print("python", sys.version.split()[0], "sqlite", sqlite3.sqlite_version)'
U=/mnt/up   # short, because the path of a socket must fit into 108 characters
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || fail "no work folder"
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin/new $U/bin/v0.64.12 $U/src $U/dl

step "build the version under test"
NEW=$(git rev-parse 'HEAD^'); echo "commit under test: $NEW"
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
go build -ldflags "-s -w -X main.version=0.64.15 -X main.commit=$(git rev-parse --short "$NEW")" -o $U/bin/new/gortex ./cmd/gortex/ || fail "the build failed"

step "download v0.64.12"
for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $U/dl/$f "https://github.com/zzet/gortex/releases/download/v0.64.12/$f" || fail "no download of v0.64.12"; done
(cd $U/dl && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || fail "wrong checksum of v0.64.12"
mkdir $U/dl/x && tar -xzf $U/dl/gortex_linux_amd64.tar.gz -C $U/dl/x && cp "$(find $U/dl/x -type f -name gortex | head -1)" $U/bin/v0.64.12/gortex || fail "no program in the file of v0.64.12"
for v in v0.64.12 new; do echo "$v: $(HOME=$U/t $U/bin/$v/gortex version 2>&1 | head -1)"; done

step "the repositories"
G="git -c user.name=t -c user.email=t@example.invalid -c gc.auto=0"
mkdir $U/src/gortex $U/src/gortex/upcheck && git archive --format=tar "$NEW" | tar -x -C $U/src/gortex || fail "no copy of this repository"
cat > $U/src/gortex/upcheck/routes.go <<'END_OF_ROUTES'
package upcheck

import "net/http"

func handle(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) }

// Routes adds the one route that the test renames.
func Routes(mux *http.ServeMux) { mux.HandleFunc("GET /upcheck0x", handle) }
END_OF_ROUTES
(cd $U/src/gortex && git init -q -b main && $G add -A -f && $G commit -qm "a copy") || fail "no commit in the copy"
for r in "zap uber-go/zap v1.27.0 fcf8ee58669e358bbd6460bef5c2ee7a53c0803a options.go" "cobra spf13/cobra v1.8.1 e94f6d0dd9a5e5738dca6bce03c4b1207ffbc0ec command.go"; do
  set -- $r
  git clone -q --depth 1 --branch "$3" "https://github.com/$2" $U/src/$1 2>/dev/null && [ "$(git -C $U/src/$1 rev-parse HEAD)" = "$4" ] || fail "no clone of $1 at $4"
  printf '\nfunc upcheck0x() int { return 0 }\n' >> $U/src/$1/$5
  (cd $U/src/$1 && git checkout -q -B main && $G commit -qam "a function to rename") || fail "no commit in $1"
done
for r in gortex zap cobra; do echo "$r: $(git -C $U/src/$r ls-files | wc -l) files, $(git -C $U/src/$r ls-files '*.go' | grep -vc '_test\.go$') of them Go without tests"; done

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

cat > $U/t/cost.py <<'END_OF_COST'
"""What does it cost to rebuild the contract records that v0.64.12 wrote?

An index of three repositories is made by v0.64.12 and opened by the version under test:
  gortex   this repository: the rebuild that is measured
  zap      a small repository in the same workspace, a program saves in it all the time
  cobra    a small repository in another workspace, the same
Two rebuilds are measured:
  upgrade  what the first start leaves to do. The start reads every Go file again, so most records are new already.
  all old  the same store with every record set back to the old format, as it is for languages the start doesn't read again.
"""
import base64, traceback
from lib import *

V2, V3 = 'contract-boundary-v2', 'contract-boundary-v3'
JOB = 'indexer.reconcilePrimaryContractBaseline'
SMALL = {'zap': 'options.go', 'cobra': 'command.go'}
ROUTE = 'upcheck/routes.go'
LIMIT = 2000   # ms: no other repository may be held up longer in one go


def status(b):
    r = b.sh('gortex daemon status --format json', timeout=60)
    try:
        return json.loads(r.out)
    except ValueError:
        return {}


def records(path):
    """{repository: {version: number}} of the main copy"""
    out = collections.defaultdict(dict)
    for r, v, n in one(path, 'SELECT repo_prefix, version, count(*) FROM generation_contract_boundary_receipt WHERE view_gen = 0 GROUP BY 1, 2'):
        out[r][v.rsplit('-', 1)[-1]] = n
    return dict(out)


def baselines(path):
    return {r: v.rsplit('-', 1)[-1] for r, v in one(path, 'SELECT repo_prefix, version FROM generation_contract_boundary_baseline WHERE view_gen = 0')}


def make_old(store):
    """every record and every baseline back to the old format; the number of records"""
    c = sqlite3.connect(store, timeout=20)
    n = 0
    with c:
        for repo, checkout, path, blob in c.execute('SELECT repo_prefix, checkout_id, file_path, receipt FROM generation_contract_boundary_receipt WHERE view_gen = 0').fetchall():
            j = json.loads(blob)
            j['Version'] = V2
            if j.get('Payload'):
                j['Payload'] = base64.b64encode(base64.b64decode(j['Payload']).replace(V3.encode(), V2.encode())).decode()
            c.execute('UPDATE generation_contract_boundary_receipt SET version = ?, receipt = ? WHERE view_gen = 0 AND repo_prefix = ? AND checkout_id = ? AND file_path = ?',
                      (V2, json.dumps(j, separators=(',', ':')).encode(), repo, checkout, path))
            n += 1
        c.execute('UPDATE generation_contract_boundary_baseline SET version = ? WHERE view_gen = 0', (V2,))
    c.close()
    return n


def ready(b, d, limit):
    while d.at() < limit and d.alive():
        s = status(b)
        if s.get('ready'):
            return d.at()
        time.sleep(.5)
    raise Fail(f'{d.tag}: not ready after {limit} s: {d.log("error|fail", 5) and ""}')


def quiet(b, d, limit, hold=15):
    """seconds until the start work is done and less than a quarter of one processor is used"""
    start, okay, used, wall, s, busy = time.time(), None, d.cpu(), time.time(), {}, 0
    while time.time() - start < limit:
        time.sleep(2.5)
        if not d.alive():
            raise Fail(f'{d.tag}: the daemon is gone')
        s, now, t = status(b), d.cpu(), time.time()
        busy = (now - used) / (t - wall)
        used, wall = now, t
        if s.get('ready') and s.get('enrichment_complete') and busy < .25:
            okay = okay or t
            if t - okay >= hold:
                return round(okay - d.t0, 1)
        else:
            okay = None
    raise Fail(f'{d.tag}: not quiet after {limit} s: ready={s.get("ready")} start work done={s.get("enrichment_complete")} processors in use={busy:.2f}')


def contracts(b, seconds=25):
    """(state, answer) of one question for the contracts of every repository"""
    stop = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(time.time() + seconds))
    r = b.call('contracts', {'action': 'list', 'type': 'http', 'all_repos': True, 'limit': 5, 'wait_deadline': stop}, b.path('gortex'), timeout=seconds + 60)
    try:
        j = json.loads(r.out)
        a = j.get('contract_analysis') or {}
        return a.get('state') or ('complete' if r.rc == 0 and 'total' in j else 'unknown'), json.dumps({'contract_analysis': a, 'total': j.get('total')})
    except ValueError:
        return 'refused', short(r, 300)


def until_complete(b, limit):
    t, n, state, last = time.time(), 0, '', ''
    while time.time() - t < limit:
        n += 1
        state, last = contracts(b)
        if state == 'complete':
            return round(time.time() - t, 1), n, last
        time.sleep(1)
    return None, n, last


def client(b, repo):
    return Mcp(b, 'cost-test', b.path(repo), GORTEX_TOOLS='core')   # with the single tools, not the compact list


class Saver(threading.Thread):
    """renames a small function again and again through the tools: how long does a save take, and when can it be found?"""

    def __init__(self, b, repo):
        super().__init__(daemon=True)
        self.repo, self.f, self.rows, self.quit = repo, b.path(repo) / SMALL[repo], [], False
        self.i = int(re.search(r'func upcheck(\d+)x', self.f.read_text())[1])
        self.m = client(b, repo)
        self.start()

    def run(self):
        bad_ones = 0
        while not self.quit:
            a, z = f'upcheck{self.i}x', f'upcheck{self.i + 1}x'
            t = time.time()
            bad, text = self.m.tool('edit_file', {'path': str(self.f), 'old_string': a, 'new_string': z}, 180)
            ack = time.time() - t
            if bad:
                self.rows.append((t, ack, None, text[:300]))
                bad_ones += 1
                if bad_ones > 5:
                    return
                time.sleep(1)
                continue
            self.i += 1
            seen = None
            while time.time() - t < 90 and not self.quit:
                bad, text = self.m.tool('search_symbols', {'query': z, 'limit': 5}, 90)
                if not bad and f'::{z}' in text:
                    seen = time.time() - t
                    break
                time.sleep(.05)
            self.rows.append((t, ack, seen, ''))
            time.sleep(.2)

    def between(self, a, z):
        """what the saves that ran between two times cost"""
        r = [x for x in list(self.rows) if x[0] < z and x[0] + x[1] > a]
        acks, seen = sorted(x[1] for x in r if not x[3]), sorted(x[2] for x in r if x[2])
        half = lambda v: round(v[len(v) // 2], 2) if v else None
        top = lambda v: round(v[-1], 2) if v else None
        return {'saves': len(acks), 'answered_median_s': half(acks), 'answered_longest_s': top(acks), 'found_median_s': half(seen), 'found_longest_s': top(seen),
                'refused': [x[3] for x in r if x[3]][:2]}


class Watch:
    """the state of the records and the processor time every 0.1 s, the lanes of all repositories every second"""

    def __init__(self, b, d):
        self.b, self.d, self.rows, self.lanes, self.quit = b, d, [], [], False
        self.threads = [threading.Thread(target=f, daemon=True) for f in (self.state, self.lane)]
        for t in self.threads:
            t.start()

    def state(self):
        c = None
        while not self.quit:
            try:
                c = c or ro(self.b.store)
                v = {r: x.rsplit('-', 1)[-1] for r, x in c.execute('SELECT repo_prefix, version FROM generation_contract_boundary_baseline WHERE view_gen = 0').fetchall()}
                self.rows.append((time.time(), self.d.cpu(), v))
            except Exception:
                c = None
            time.sleep(.1)

    def lane(self):
        while not self.quit:
            a = time.time()
            s = status(self.b)
            if s.get('repository_lanes'):
                self.lanes.append((a, time.time(), {x['repo']: x for x in s['repository_lanes']}))
            time.sleep(max(.2, 1 - (time.time() - a)))

    def renewed(self, repo):
        """when did the repository get its new baseline? None: not yet"""
        for t, _, v in list(self.rows):
            if v.get(repo) == 'v3':
                return t

    def cpu_at(self, t):
        near = [x for x in self.rows if x[0] <= t] or self.rows[:1]
        return near[-1][1]

    def holds(self, repo, a, z):
        """the longest hold of the repository's lane between two times: {holder: [ms, 'exact' or 'at most', number of holds]}

        The status has totals per holder. One hold can't be longer than what the total grew by from one look to the next."""
        looks = [x for x in self.lanes if repo in x[2] and x[1] >= a - 3 and x[0] <= z + 3]
        out = {}
        for (_, _, p), (_, _, q) in zip(looks, looks[1:]):
            was = {k['kind']: k for k in p[repo].get('by_kind') or []}
            for k in q[repo].get('by_kind') or []:
                o = was.get(k['kind'], {'tenures': 0, 'held_total_ms': 0})
                n, ms = k['tenures'] - o['tenures'], k['held_total_ms'] - o['held_total_ms']
                if n > 0:
                    x = out.setdefault(k['kind'], [0, 'exact', 0])
                    x[2] += n
                    if ms > x[0]:
                        x[0], x[1] = round(ms, 1), 'exact' if n == 1 else 'at most'
        for _, _, q in looks:   # the totals know the longest one exactly
            for k in q[repo].get('by_kind') or []:
                l = k['longest']
                x = out.get(k['kind'])
                if x and a * 1000 <= l['since_unix_ms'] + l['held_for_ms'] and l['since_unix_ms'] <= z * 1000:
                    x[0], x[1] = round(l['held_for_ms'], 1), 'exact'
        for _, _, q in looks:   # one that has not ended yet
            h = q[repo].get('holder')
            if h and h['held_for_ms'] > out.get(h['kind'], [0])[0]:
                out[h['kind']] = [round(h['held_for_ms'], 1), 'at least', out.get(h['kind'], [0, 0, 0])[2]]
        return out, len(looks)


def rebuild(b, name):
    """start the version under test on the present store, save in the small repositories, and measure the rebuild of gortex"""
    had, base = records(b.store), baselines(b.store)
    if base.get('gortex') != 'v2':
        raise Fail(f'{name}: the store has no old baseline for gortex before the start: {base}')
    say(f'{name}: records before the start {json.dumps(had)}, baselines {json.dumps(base)}')
    files = b.files()
    d = Daemon(b, name)
    if d.r.rc:
        d.quit = True
        raise Fail(f'{name}: the daemon did not start: {short(d.r, 600)}')
    w = Watch(b, d)
    savers = {}
    try:
        say(f'{name}: ready after {ready(b, d, 1500)} s')
        savers = {r: Saver(b, r) for r in SMALL}
        end, asked = time.time() + 1500, None
        while time.time() < end and not status(b).get('enrichment_complete') and w.renewed('gortex') is None:
            time.sleep(1)
        say(f'{name}: start work done after {d.at()} s, records {json.dumps(records(b.store))}')
        t = time.time()
        while w.renewed('gortex') is None and time.time() - t < 30:
            time.sleep(.5)
        trigger = 'a save or the start itself'
        if w.renewed('gortex') is None:
            trigger, asked = 'a question for the contracts', time.time()
            state, last = contracts(b, 20)
            say(f'{name}: asked for contracts: {state} {last}')
            t = time.time()
            while w.renewed('gortex') is None and time.time() - t < 45:
                time.sleep(.5)
        if w.renewed('gortex') is None:
            waits = [s for s, m, j in d.events() if m == 'contract analysis waits for new boundary receipts' and 'gortex' in (j.get('repos') or [])]
            if not waits:
                trigger, asked = 'a save of a route', time.time()
                m = client(b, 'gortex')
                f = b.path('gortex') / ROUTE
                n = int(re.search(r'/upcheck(\d+)x', f.read_text())[1])
                bad, text = m.tool('edit_file', {'path': str(f), 'old_string': f'/upcheck{n}x', 'new_string': f'/upcheck{n + 1}x'}, 180)
                say(f'{name}: saved a route in gortex:', 'refused' if bad else 'done', re.sub(r'\s+', ' ', text)[:200])
                m.close()
            t = time.time()
            while w.renewed('gortex') is None and time.time() - t < 1200 and d.alive():
                state, last = contracts(b, 20)
                time.sleep(1)
        z = w.renewed('gortex')
        waits = [(d.t0 + s, j) for s, m, j in d.events() if m == 'contract analysis waits for new boundary receipts' and 'gortex' in (j.get('repos') or [])]
        d.log('contract analysis waits for new boundary receipts|contract baseline', 12)
        if not z:
            raise Fail(f'{name}: the records of gortex were not renewed (baselines {json.dumps(baselines(b.store))}, records {json.dumps(records(b.store))})')
        before = [t for t, _ in waits if t <= z]
        jobs = [x['longest']['since_unix_ms'] / 1000 for _, _, q in w.lanes for x in (q.get('gortex') or {}).get('by_kind') or [] if x['kind'] == JOB]
        if not before and not jobs:
            return True, f'OK, nothing to rebuild: the start itself renewed the records of gortex after {z - d.t0:.0f} s | records now {json.dumps(records(b.store))}'
        a = before[0] if before else asked if asked and asked <= z else min(jobs)
        time.sleep(25)
        after = {r: s.between(z + 5, time.time()) for r, s in savers.items()}
        rate = (w.cpu_at(z + 24) - w.cpu_at(z + 5)) / 19
        for s in savers.values():
            s.quit = True
        whole, tries, last = until_complete(b, 400)
        whole_at = round(time.time() - a, 1) if whole is not None else None
        say(f'{name}: contracts complete {whole_at} s after the rebuild started ({tries} questions): {last}')
        during = {r: s.between(a, max(z, a + 3)) for r, s in savers.items()}
        lanes = {r: w.holds(r, a, z) for r in ('gortex', 'zap', 'cobra')}
        took, cpu = z - a, w.cpu_at(z) - w.cpu_at(a)
        logs = [x[1] for x in d.series if a - d.t0 - .2 <= x[0] <= z - d.t0 + .2]
        left_old = {r: v.get('v2', 0) for r, v in records(b.store).items()}
        show(f'NUMBERS {name}:', {
            'started_by': trigger, 'start_from_log': bool(before), 'records_gortex': had.get('gortex'), 'seconds': round(took, 2), 'processor_seconds': round(cpu, 1),
            'processors_used_by_the_saves_alone': round(rate, 2), 'log_before_MiB': mib(logs[0]) if logs else None, 'largest_log_MiB': mib(max(logs)) if logs else None,
            'largest_log_of_the_whole_start_MiB': mib(d.peak['wal']), 'peak_memory_MiB': mib(d.peak['rss_top']), 'store_files_before_MiB': files,
            'other_baselines_renewed_after_s': {r: round(w.renewed(r) - a, 1) if w.renewed(r) else None for r in SMALL}, 'old_records_left': left_old, 'contracts_complete_after_s': whole_at})
        for r, (h, n) in lanes.items():
            print(f'LANE {name}: {r}, {n} looks:', json.dumps(h), flush=True)
        for r in savers:
            print(f'SAVES {name}: {r} during:', json.dumps(during[r]), flush=True)
            print(f'SAVES {name}: {r} after: ', json.dumps(after[r]), flush=True)
        wrong = []
        own, others = lanes['gortex'][0].get(JOB), {r: lanes[r][0] for r in SMALL}
        longest = {r: max(h.items(), key=lambda x: x[1][0]) if h else None for r, h in others.items()}
        if not own:
            wrong.append('no number for the lane of gortex')
        for r in SMALL:
            if not longest[r]:
                wrong.append(f'no number for the lane of {r}')
            elif longest[r][1][0] >= LIMIT and longest[r][1][1] != 'at most':
                wrong.append(f'the lane of {r} was held for {longest[r][1][0]} ms')
            elif longest[r][1][0] >= LIMIT:
                wrong.append(f'the longest hold of the lane of {r} is not known exactly, at most {longest[r][1][0]} ms')
            if not during[r]['saves']:
                wrong.append(f'no save in {r} during the rebuild: {during[r]["refused"]}')
        if not logs:
            wrong.append('no number for the log')
        if left_old.get('gortex'):
            wrong.append(f'{left_old["gortex"]} old records are left in gortex')
        if whole is None:
            wrong.append(f'the contracts were not complete within 400 s: {last}')
        f = lambda x: f'{x[1][0]:.0f} ms ({x[1][1]}, {x[0].split(".")[-1]})' if x else 'none'
        return (not wrong, f'{"OK" if not wrong else "FAIL, " + "; ".join(wrong)} | started by {trigger} | {sum(had["gortex"].values())} records of gortex, {had["gortex"].get("v2", 0)} of them old before the start | '
                f'{took:.1f} s, {cpu:.1f} s of processor time (the saves alone use {rate:.2f} processors) | longest hold of the lane of gortex by the rebuild: {own and own[0]} ms in {own and own[2]} holds, '
                f'by anything: {f(max(lanes["gortex"][0].items(), key=lambda x: x[1][0], default=None))} | longest hold of another lane: zap {f(longest["zap"])}, cobra {f(longest["cobra"])} | '
                f'longest save meanwhile: zap {during["zap"]["answered_longest_s"]} s of {during["zap"]["saves"]}, cobra {during["cobra"]["answered_longest_s"]} s of {during["cobra"]["saves"]} '
                f'(afterwards: zap {after["zap"]["answered_longest_s"]} s of {after["zap"]["saves"]}, cobra {after["cobra"]["answered_longest_s"]} s of {after["cobra"]["saves"]}) | largest log {mib(max(logs)) if logs else None} MiB')
    finally:
        w.quit = True
        for s in savers.values():
            s.quit = True
        for s in savers.values():
            s.join(10)
            try:
                s.m.close()
            except Exception:
                pass
        d.stop()
        say(f'{name}: stopped after {d.took_stop} s, files {json.dumps(b.files())}')


def fill(b):
    """v0.64.12 reads the three repositories and answers a question for their contracts, so that it writes records"""
    b.install('v0.64.12')
    d = Daemon(b, 'v0.64.12')
    if d.r.rc:
        d.quit = True
        raise Fail('v0.64.12 did not start: ' + short(d.r, 600))
    say('v0.64.12 is quiet after', quiet(b, d, 2400), 's')
    for r in ('gortex', *SMALL):
        try:
            there = r in records(b.store)
        except sqlite3.Error:
            there = False
        t = time.time()
        while not there and time.time() - t < 1200:   # right after a start it is refused at once
            q = b.sh(f'gortex track {b.path(r)}', timeout=1200)
            if q.rc == 0:
                say(f'track {r}: {q.s} s', short(q, 200))
                break
            time.sleep(2)
    say('v0.64.12 is quiet after', quiet(b, d, 2400), 's')
    took, n, last = until_complete(b, 300)
    say(f'v0.64.12: contracts complete after {took} s, {n} questions: {last}')
    say('v0.64.12 is quiet after', quiet(b, d, 900), 's')
    d.stop()
    d.m = {'files_MiB': b.files(), 'records': records(b.store), 'baselines': baselines(b.store), 'schema': version(b.store)}
    show('INDEX of v0.64.12:', d.m)
    old = {r: v.get('v2', 0) for r, v in d.m['records'].items()}
    if not all(old.get(r) for r in ('gortex', *SMALL)) or any(d.m['baselines'].get(r) != 'v2' for r in ('gortex', *SMALL)):
        raise Fail(f'v0.64.12 left no old records or baselines, so nothing can be measured: {old} {d.m["baselines"]}')


def trial():
    """does everything that this program uses work? With the smallest repository, before the long steps"""
    b = Box('try', ['cobra'])
    b.go = False
    (b.home / '.gortex').mkdir()
    (b.home / '.gortex/config.yaml').write_text(f'repos:\n  - path: {b.path("cobra")}\n    name: cobra\n    workspace: other\n')
    b.install('new')
    d = Daemon(b, 'trial')
    if d.r.rc:
        d.quit = True
        raise Fail('the new version did not start: ' + short(d.r, 600))
    say('trial: ready after', ready(b, d, 200), 's, quiet after', quiet(b, d, 300, 5), 's')
    w, s = Watch(b, d), Saver(b, 'cobra')
    time.sleep(12)
    s.quit = w.quit = True
    s.join(20)
    got = s.between(0, time.time())
    say('trial: saves', json.dumps(got), 'lanes', json.dumps(w.holds('cobra', d.t0, time.time())), 'baselines', json.dumps(w.rows[-1][2] if w.rows else None))
    r = b.call('contracts', {'action': 'list', 'type': 'http', 'all_repos': True, 'limit': 5}, b.path('cobra'), timeout=60)
    say('trial: contracts', short(r, 400))
    s.m.close()
    d.stop()
    n = make_old(b.store)
    say('trial: made old', n, json.dumps(records(b.store)), json.dumps(baselines(b.store)))
    wrong = [t for t, bad in (('no save', not got['saves']), ('no save was found', got['found_longest_s'] is None), ('no lanes', not w.lanes), ('no records', not n), ('no question for contracts', r.rc != 0)) if bad]
    if wrong:
        raise Fail('the trial failed: ' + ', '.join(wrong))
    return True, f'OK, {got["saves"]} saves, {n} records'


def main():
    results = []

    def step(name, f):
        t = time.time()
        try:
            ok, text = f()
        except Exception as e:
            print(''.join(traceback.format_exception(e))[-2500:], flush=True)
            ok, text = False, f'FAIL, no numbers: {type(e).__name__}: {str(e)[:600]}'
        results.append((name, ok))
        print(f'RESULT {name}: {text} | took {time.time() - t:.0f} s', flush=True)
        return ok

    if not step('trial', trial):
        return False
    quit_all()
    b = Box('c', ['gortex', *SMALL])
    b.go = False   # no compiler check: it belongs to another part of the start and needs a lot of memory
    (b.home / '.gortex').mkdir()
    (b.home / '.gortex/config.yaml').write_text('repos:\n' + ''.join(f'  - path: {b.path(r)}\n    name: {r}\n    workspace: {w}\n' for r, w in (('gortex', 'demo'), ('zap', 'demo'), ('cobra', 'other'))))

    def both():
        fill(b)
        b.install('new')
        ok, text = rebuild(b, 'upgrade')
        return ok, text

    step('upgrade', both)

    def old():
        if b.v != 'new':
            raise Fail('there is no upgraded store')
        say('records set back to the old format:', make_old(b.store))
        return rebuild(b, 'all old')

    step('all old', old)
    return all(ok for _, ok in results)


def give_up():
    time.sleep(max(1, left()))
    print('RESULT: FAIL, the time is over', flush=True)
    quit_all()
    os._exit(1)


threading.Thread(target=give_up, daemon=True).start()
good = main()
quit_all()
sys.exit(0 if good else 1)
END_OF_COST

step "measure"
python3 $U/t/cost.py 2>&1 | tee $U/out.txt; rc=$?
echo; echo "================ summary of part ${PART:-1}"; grep -E '^(RESULT|NUMBERS|LANE|SAVES|INDEX)' $U/out.txt
grep -q '^RESULT all old: ' $U/out.txt || { echo "RESULT: FAIL, the program ended without its last result"; rc=1; }
step "end, code $rc"
exit $rc
