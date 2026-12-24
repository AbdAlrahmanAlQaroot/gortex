#!/bin/bash
# How much processor time does a save cost, with all the work that follows it, how long does its author wait, and how much is written to the disk
# for it? v0.64.14 and the commit below this branch's own one, turn by
# turn on one machine: first in the main checkout, then in a linked worktree. Rule, fixed before the run: up to 1.10 times the time of
# v0.64.14 is no step back.
set -uo pipefail
MINUTES=${MINUTES:-170}
export UP_END=$(($(date +%s) + MINUTES * 60))
fail() { echo "RESULT: FAIL, $1"; exit 1; }
step() { echo "== $(date '+%T') $*"; }
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"

step "the machine, part ${PART:-1}"
nproc; grep -m1 'model name' /proc/cpuinfo; free -m | sed -n 1,2p; df -h / /mnt 2>/dev/null; uname -r; go version; python3 -c 'import sqlite3, sys; print("python", sys.version.split()[0], "sqlite", sqlite3.sqlite_version)'
U=/mnt/up   # short, because the path of a socket must fit into 108 characters
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || fail "no work folder"
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin/new $U/bin/v0.64.14 $U/src $U/dl

step "build the version under test"
NEW=$(git rev-parse 'HEAD^'); echo "commit under test: $NEW"
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
go build -ldflags "-s -w -X main.version=0.64.15 -X main.commit=$(git rev-parse --short "$NEW")" -o $U/bin/new/gortex ./cmd/gortex/ || fail "the build failed"

step "download v0.64.14"
for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $U/dl/$f "https://github.com/zzet/gortex/releases/download/v0.64.14/$f" || fail "no download of v0.64.14"; done
(cd $U/dl && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || fail "wrong checksum of v0.64.14"
mkdir $U/dl/x && tar -xzf $U/dl/gortex_linux_amd64.tar.gz -C $U/dl/x && cp "$(find $U/dl/x -type f -name gortex | head -1)" $U/bin/v0.64.14/gortex || fail "no program in the file of v0.64.14"
for v in v0.64.14 new; do echo "$v: $(HOME=$U/t $U/bin/$v/gortex version 2>&1 | head -1)"; done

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
printf '\nfunc upcheck0x() int { return 0 }\n' >> $U/src/gortex/internal/indexer/watcher.go || fail "no file to save in the copy"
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
        self.older, self.frames, self.copied, self.salts = 0, 0, 0, None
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
                # The head of the log's index, there twice: the frames in the log, which begin again at 0 with other salts, and how many of them are copied into the store.
                h = open(f'{self.b.store}-shm', 'rb').read(100)
                if h[:48] == h[48:96]:
                    if h[32:40] != self.salts:
                        self.older, self.salts = self.older + self.frames, h[32:40]
                    self.frames, self.copied = int.from_bytes(h[16:20], 'little'), int.from_bytes(h[96:100], 'little')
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
        self.p = subprocess.Popen(['bash', '-c', 'gortex mcp; exit $?'], cwd=cwd, env=box.env(**extra), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, text=True, bufsize=1)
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

cat > $U/t/after.py <<'END_OF_AFTER'
"""How much processor time does a save cost, with all the work that follows it, how long does its author wait, and how much is written to the disk for it?
Two versions, turn by turn on one machine.

Both versions have a home of their own with a new index of the same three repositories: gortex (this repository, large), zap and cobra (small).
Only one version is worked with at a time, the other one is at rest. A phase starts when the daemon is at rest, and ends when it is at rest again after
the last save, at most 10 minutes later. At rest: for 15 seconds, less than 0.15 seconds of processor time in every second.
  fast     a save, then 2 seconds of nothing, in zap and cobra at the same time
  normal   one save about every 19 seconds in zap
  large    the same in gortex
All of it first in the main checkout, without any other worktree. Then every repository of these phases gets a linked worktree with one commit of its
own, and when it is ready and the daemon is at rest, the same phases follow there.
COST lines have the values of a phase, TABLE lines the comparison. Waiting time: until the save is answered, and until a search finds the new name.
Written data: what the system counts as sent to the disk by the daemon, from the first save until it is at rest again, and how much of it was appended to
the log of the store. What is in the log is copied into the store later, so the part that is not copied yet at the end is given too.
PROFILE lines say what the time went into, per save, during the saves and after them:
the largest functions with everything they call, what started the work, and what the new version does more of. LOG lines: messages of the daemon per save."""
import gzip, traceback, urllib.request
from lib import *

SMALL = {'zap': 'options.go', 'cobra': 'command.go', 'gortex': 'internal/indexer/watcher.go'}
PHASES = (('fast', 60, 2.0, ('zap', 'cobra')), ('normal', 152, 19.0, ('zap',)))
LINKED = tuple((f'{name}, linked worktree', *rest) for name, *rest in PHASES)
FIRST = 5000   # the names of the linked worktrees start here, so that none is mistaken for one of the main checkout
OLD, NEW = 'v0.64.14', 'new'
ROUNDS, REST, REST_USE, LIMIT = 4, 15, .15, 600
median = lambda v: sorted(v)[(len(v) - 1) // 2] if len(v) % 2 else (sorted(v)[len(v) // 2 - 1] + sorted(v)[len(v) // 2]) / 2 if v else None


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
    r = b.call('contracts', {'action': 'list', 'type': 'http', 'all_repos': True, 'limit': 5, 'wait_deadline': stop}, b.path('gortex' if b.path('gortex').exists() else sorted(x.name for x in b.repos.iterdir())[0]), timeout=seconds + 60)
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


SIDES = {}


def machine():
    """time that the host took away from this machine, and all time"""
    v = list(map(int, P('/proc/stat').read_text().split('\n', 1)[0].split()[1:9]))
    return v[7], sum(v)


def client(b, root):
    return Mcp(b, 'cost-test', root, GORTEX_TOOLS='core')   # with the single tools, not the compact list


class Saver(threading.Thread):
    """renames a small function again and again through the tools, only while it is told to"""

    def __init__(self, repo, b, root):
        super().__init__(daemon=True)
        self.f, self.rows, self.quit, self.pause, self.busy = root / SMALL[repo], [], False, None, False
        self.i = int(re.search(r'func upcheck(\d+)x', self.f.read_text())[1])
        self.m = client(b, root)
        self.start()

    def run(self):
        while not self.quit:
            pause = self.pause
            if pause is None:
                self.busy = False
                time.sleep(.05)
                continue
            self.busy = True
            a, z = f'upcheck{self.i}x', f'upcheck{self.i + 1}x'
            t = time.time()
            bad, text = self.m.tool('edit_file', {'path': str(self.f), 'old_string': a, 'new_string': z}, 180)
            ack = time.time() - t
            if bad:
                self.rows.append((t, ack, None, text[:300]))
                time.sleep(1)
                continue
            self.i += 1
            seen = None
            while time.time() - t < 60 and not self.quit:
                bad, text = self.m.tool('search_symbols', {'query': z, 'limit': 5}, 90)
                if not bad and f'::{z}' in text:
                    seen = time.time() - t
                    break
                time.sleep(.05)
            self.rows.append((t, ack, seen, ''))
            until = time.time() + pause
            while time.time() < until and self.pause is not None and not self.quit:
                time.sleep(.05)

    def between(self, a, z):
        r = [x for x in list(self.rows) if a <= x[0] < z]
        acks, seen = sorted(x[1] for x in r if not x[3]), sorted(x[2] for x in r if x[2])
        return {'saves': len(acks), 'answered_median_s': round(median(acks), 3) if acks else None, 'answered_longest_s': round(acks[-1], 2) if acks else None,
                'found_longest_s': round(seen[-1], 2) if seen else None, 'not_found': len(acks) - len(seen), 'refused': [x[3] for x in r if x[3]][:2]}


def known(b, repo):
    try:
        return repo in records(b.store)
    except sqlite3.Error:
        return False


def fields(b):
    """the fields of one protobuf message: (number, value), a value is a number or bytes"""
    i, n = 0, len(b)
    def number():
        nonlocal i
        r = s = 0
        while True:
            c = b[i]
            i += 1
            r |= (c & 127) << s
            if c < 128:
                return r
            s += 7
    while i < n:
        k = number()
        if k & 7 == 0:
            yield k >> 3, number()
        elif k & 7 == 2:
            size = number()
            yield k >> 3, b[i:i + size]
            i += size
        else:
            i += 8 if k & 7 == 1 else 4


def numbers(v):
    """a repeated number, packed or not"""
    if isinstance(v, int):
        return [v]
    out, r, s = [], 0, 0
    for c in v:
        r |= (c & 127) << s
        s += 7
        if c < 128:
            out.append(r)
            r = s = 0
    return out


def profile(raw):
    """[(seconds, [function, outermost last])] of a processor profile"""
    samples, places, names, text = [], {}, {}, []
    for k, v in fields(gzip.decompress(raw) if raw[:2] == b'\x1f\x8b' else raw):
        if k == 2:
            where, value = [], []
            for a, x in fields(v):
                if a == 1:
                    where += numbers(x)
                elif a == 2:
                    value += numbers(x)
            samples.append((value[-1] / 1e9, where))
        elif k == 4:
            f = list(fields(v))
            places[dict(f)[1]] = [dict(fields(x))[1] for a, x in f if a == 4]
        elif k == 5:
            f = dict(fields(v))
            names[f[1]] = f.get(2, 0)
        elif k == 6:
            text.append(v.decode(errors='replace'))
    return [(s, [text[names[f]] for w in where for f in places.get(w, ())]) for s, where in samples]


def plain(name):
    name = re.sub(r'\[go\.shape.*?\](?=[.)]|$)', '', name)
    return re.sub(r'\.func\d+(\.\d+)*(\.func\d+(\.\d+)*)*', '.func', name.replace('github.com/zzet/gortex/', '').replace('internal/', ''))


def sums(samples):
    """seconds by function with everything it calls, seconds by the function that started the work"""
    all_of, starts = Counter(), Counter()
    for s, stack in samples:
        own = [plain(x) for x in stack if x.startswith('github.com/zzet/gortex/') or x.startswith('main.')]
        for x in set(own):
            all_of[x] += s
        starts[own[-1] if own else 'runtime, no code of the program: ' + (plain(stack[-1]) if stack else '?')] += s
        if any('gcBgMarkWorker' in x or 'gcAssist' in x for x in stack):
            all_of['(memory clean-up of the runtime)'] += s
    return all_of, starts


def distinct(counted, n):
    """the largest ones; a function that only passes the same work on is left out"""
    out, last = [], None
    for x, s in counted.most_common():
        if last is None or s < .97 * last:
            out.append((x, s))
            last = s
        if len(out) == n:
            break
    return out


class Record(threading.Thread):
    """one processor profile of the daemon"""

    def __init__(self, port, seconds):
        super().__init__(daemon=True)
        self.url, self.seconds, self.got, self.why = f'http://127.0.0.1:{port}/debug/pprof/profile?seconds={int(seconds)}', seconds, [], ''
        self.start()

    def run(self):
        try:
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(self.url, timeout=self.seconds + 90) as r:
                self.got = profile(r.read())
        except Exception as e:
            self.why = f'{type(e).__name__}: {e}'


class Side:
    """one version with its own home, index and programs that save"""

    def __init__(self, v, repos):
        self.v, self.port = v, 6061 if v == OLD else 6062
        self.b = Box('a' if v == OLD else 'b', repos)
        self.b.go = False   # no compiler check: it belongs to the start and needs a lot of memory
        (self.b.home / '.gortex').mkdir()
        (self.b.home / '.gortex/config.yaml').write_text('repos:\n' + ''.join(f'  - path: {self.b.path(r)}\n    name: {r}\n    workspace: {"other" if r == "cobra" else "demo"}\n' for r in repos))
        self.b.install(v)
        self.repos, self.samples, self.messages, self.saves, self.savers = repos, {}, {}, Counter(), {}
        self.up()
        for r in repos:
            t = time.time()
            while not known(self.b, r) and time.time() - t < 1200:   # right after a start it is refused at once
                q = self.b.sh(f'gortex track {self.b.path(r)}', timeout=1200)
                if q.rc == 0:
                    say(f'track {r}: {q.s} s', short(q, 200))
                    break
                time.sleep(2)
        took, n, last = until_complete(self.b, 300)
        say(f'{v}: contracts complete after {took} s, {n} questions: {last}')
        say(f'{v} is quiet after', quiet(self.b, self.d, 900, 8), 's')
        self.join()

    def up(self, **more):
        self.d = Daemon(self.b, self.v, GORTEX_DAEMON_PPROF_ADDR=f'127.0.0.1:{self.port}', **more)
        if self.d.r.rc:
            self.d.quit = True
            raise Fail(f'{self.v} did not start: ' + short(self.d.r, 600))
        say(f'{self.v} is quiet after', quiet(self.b, self.d, 2700, 8), 's')

    def join(self):
        self.savers = {r: Saver(r, self.b, self.b.path(r)) for r in self.repos}

    def link(self, repos, limit):
        """each repository gets a linked worktree with one commit of its own; from now on the saves go there"""
        self.leave()
        for r in repos:   # the main checkout has no uncommitted change, as usual when a worktree is added
            self.b.git(self.b.path(r), 'checkout', '-q', '--', SMALL[r])
        self.rest(600)
        name, roots = f'upcheck{FIRST}x', {r: self.b.repos / f'{r}-tree' for r in repos}
        for r, root in roots.items():
            t = time.time()
            self.b.git(self.b.path(r), 'worktree', 'add', '-q', '-b', 'work', str(root))
            f = root / SMALL[r]
            f.write_text(re.sub(r'upcheck\d+x', name, f.read_text()))
            self.b.git(root, 'commit', '-qam', 'a commit of its own')
            m, text = client(self.b, root), ''
            while f'::{name}' not in text:
                if time.time() - t > limit:
                    raise Fail(f'{self.v}: no answer from the worktree of {r} after {limit} s: {text[:300]}')
                time.sleep(2)
                text = m.tool('search_symbols', {'query': name, 'limit': 5}, 90)[1]
            say(f'{self.v}: the linked worktree of {r} answers after {time.time() - t:.0f} s')
            m.close()
        self.savers, t = {r: Saver(r, self.b, root) for r, root in roots.items()}, time.time()
        if self.rest(limit)[0] is None:
            raise Fail(f'{self.v}: not at rest {limit} s after the linked worktrees')
        say(f'{self.v}: at rest {time.time() - t:.0f} s after that')

    def leave(self):
        for s in self.savers.values():
            s.quit = True
            s.join(10)
            try:
                s.m.close()
            except Exception:
                pass
        self.savers = {}

    def helpers(self):
        """processor time of the programs that the daemon started, for example git"""
        try:
            f = P(f'/proc/{self.d.pid}/stat').read_text().rsplit(')', 1)[1].split()
            return sum(map(int, f[13:15])) / os.sysconf('SC_CLK_TCK')
        except (OSError, IndexError):
            return 0

    def written(self):
        """bytes that the daemon has sent to the disk, frames it has appended to the log of the store, and those of them that are not copied into the store yet"""
        try:
            sent = int(re.search(r'^write_bytes: (\d+)', P(f'/proc/{self.d.pid}/io').read_text(), re.M)[1])
        except (OSError, TypeError):
            sent = 0
        return sent, self.d.older + self.d.frames, self.d.frames - self.d.copied

    def rest(self, limit):
        """waits until the daemon is at rest: (when the rest began, its processor time then), or None in place of the time"""
        start, used, okay, begun = time.time(), self.d.cpu(), 0, (time.time(), self.d.cpu(), self.helpers())
        while time.time() - start < limit:
            time.sleep(1)
            now = self.d.cpu()
            if now - used < REST_USE:
                okay += 1
            else:
                okay, begun = 0, (time.time(), now, self.helpers())
            used = now
            if okay >= REST:
                return begun
        return None, used, self.helpers()

    def phase(self, number, name, seconds, pause, repos, measured=True):
        before = self.rest(300)
        idle, t = self.d.cpu(), time.time()
        time.sleep(10)
        idle = (self.d.cpu() - idle) / (time.time() - t)
        rival = next((s for v, s in SIDES.items() if v != self.v), None)
        p = Record(self.port, seconds)
        a, used, kids, wrote, host, idler = time.time(), self.d.cpu(), self.helpers(), self.written(), machine(), rival.d.cpu() if rival else 0
        for r in repos:
            self.savers[r].pause = pause
        time.sleep(seconds)
        for r in repos:
            self.savers[r].pause = None
        z, during = time.time(), self.d.cpu() - used
        t = time.time()
        while any(self.savers[r].busy for r in repos) and time.time() - t < 70:
            time.sleep(.1)
        p.join(60)
        q = Record(self.port, 45)
        then, total, theirs = self.rest(LIMIT)
        now, taken, idler = self.written(), machine(), (rival.d.cpu() - idler) / (time.time() - a) if rival else 0
        q.join(90)
        saves = {r: self.savers[r].between(a, z + 70) for r in repos}
        good = [x for r in repos for x in list(self.savers[r].rows) if a <= x[0] < z + 70 and not x[3]]
        answers, founds = [x[1] for x in good], [x[2] for x in good if x[2]]
        n = sum(x['saves'] for x in saves.values())
        row = {'saves': n, 'processor_s': round(total - used, 2), 'per_save_s': round((total - used) / n, 3) if n else None, 'during_the_saves_s': round(during, 2), 'after_them_s': round(total - used - during, 2),
               'by_helpers_s': round(theirs - kids, 2), 'at_rest_s_after_the_last': round(then - z, 1) if then else None, 'idle_use_before': round(idle, 3), 'was_at_rest_before': before[0] is not None,
               'found_longest_s': max((x['found_longest_s'] or 0 for x in saves.values()), default=None), 'not_found': sum(x['not_found'] for x in saves.values()), 'refused': [y for x in saves.values() for y in x['refused']][:2],
               'answered_median_s': round(median(answers), 4) if answers else None, 'answered_longest_s': round(max(answers), 2) if answers else None, 'found_median_s': round(median(founds), 4) if founds else None,
               'written_mib': round((now[0] - wrote[0]) / 2**20, 2), 'to_the_log_mib': round((now[1] - wrote[1]) * 4120 / 2**20, 2), 'not_copied_yet_mib': round(now[2] * 4096 / 2**20, 2),
               'taken_by_the_host_percent': round(100 * (taken[0] - host[0]) / max(1, taken[1] - host[1]), 2), 'use_of_the_other_version': round(idler, 3)}
        if p.why or q.why:
            row['no_profile'] = [p.why, q.why]
        print(f'COST {self.v} | turn {number} | {name} |', json.dumps(row), flush=True)
        if measured and n:
            self.saves[name] += n
            for k, x in ((f'{name}, during the saves', p), (f'{name}, after them', q)):
                self.samples.setdefault(k, []).extend(x.got)
            end = then or time.time()
            self.messages.setdefault(name, Counter()).update(m for s, m, _ in self.d.events() if a <= self.d.t0 + s <= end + 1)
        return {'version': self.v, 'turn': number, 'phase': name, **row, 'answers': answers, 'founds': founds}

    def end(self):
        self.leave()
        self.d.stop()


def show_profiles(sides):
    for name, *_ in PHASES + LINKED:
        for part in ('during the saves', 'after them'):
            k = f'{name}, {part}'
            got = {v: (sums(s.samples.get(k, [])), max(1, s.saves[name])) for v, s in sides.items()}
            per = lambda v, which, x: got[v][0][which][x] / got[v][1]
            for v in (OLD, NEW):
                (all_of, starts), n = got[v]
                whole = sum(x[0] for x in sides[v].samples.get(k, []))
                print(f'PROFILE {k} | {v} | {whole:.1f} s in {n} saves, {1000 * whole / n:.0f} ms per save', flush=True)
                print('    started by:   ' + '; '.join(f'{1000 * s / n:.0f} ms {x}' for x, s in starts.most_common(10)))
                for x, s in distinct(all_of, 10):
                    print(f'    {1000 * s / n:7.0f} ms  {x}')
            if len(got) == 2:
                for which, title in ((1, 'more by what started it'), (0, 'more by function')):
                    names = set(got[OLD][0][which]) | set(got[NEW][0][which])
                    for x in sorted(names, key=lambda x: per(OLD, which, x) - per(NEW, which, x))[:12 if which else 30]:
                        if per(NEW, which, x) - per(OLD, which, x) > .002:
                            print(f'    {title}: {1000 * per(OLD, which, x):6.0f} -> {1000 * per(NEW, which, x):6.0f} ms  {x}')
        a, b = (Counter({m: c / max(1, sides[v].saves[name]) for m, c in sides[v].messages.get(name, {}).items()}) for v in (OLD, NEW))
        for m in sorted(set(a) | set(b), key=lambda m: -abs(b[m] - a[m]))[:25]:
            print(f'LOG {name} | per save {a[m]:.2f} -> {b[m]:.2f} | {m[:150]}')


def summary(rows, phases):
    bad = []
    for name, *_ in phases:
        line = {}
        for v in (OLD, NEW):
            r = [x for x in rows if x['version'] == v and x['phase'] == name and x['per_save_s'] is not None]
            if len(r) < 2:
                bad.append(f'{v} has only {len(r)} turns for {name}')
                continue
            line[v] = {'per_save_s': [x['per_save_s'] for x in r], 'median': round(median([x['per_save_s'] for x in r]), 3), 'without_the_idle_use': round(median(
                [x['per_save_s'] - x['idle_use_before'] * (x['processor_s'] and PHASE_TIME[name] + (x['at_rest_s_after_the_last'] or LIMIT)) / x['saves'] for x in r]), 3),
                'at_rest_s_after_the_last': [x['at_rest_s_after_the_last'] for x in r]}
        if len(line) == 2:
            f = line[NEW]['median'] / line[OLD]['median']
            line['factor'] = round(f, 2)
            line['rule'] = 'up to 1.10' if f <= 1.1 else 'above 1.10'
            print(f'RESULT processor time of a save, {name}: {"PASS" if f <= 1.1 else "FAIL"}, {line[OLD]["median"]} -> {line[NEW]["median"]} s, factor {f:.3f}, at most 1.10; turn by turn {line[OLD]["per_save_s"]} -> {line[NEW]["per_save_s"]}', flush=True)
        print(f'TABLE {name} |', json.dumps(line), flush=True)
        old, new = ([x for x in rows if x['version'] == v and x['phase'] == name and x['saves']] for v in (OLD, NEW))
        if not old or not new:
            continue
        factor = lambda a, b: f'factor {b / a:.3f}, {"within" if b <= 1.1 * a else "above"} 1.10' if a and b else 'no factor'
        both = lambda k: ' -> '.join(str([x[k] for x in r]) for r in (old, new))
        for k, turn, what in (('answers', 'answered_median_s', 'waiting time of a save, until it is answered'), ('founds', 'found_median_s', 'waiting time of a save, until a search finds the new name')):
            a, b = (sorted(y for x in r for y in x[k]) for r in (old, new))
            if a and b:
                print(f'RESULT {what}, {name}: {median(a):.4f} -> {median(b):.4f} s, {factor(median(a), median(b))}; medians of {len(a)} and {len(b)} saves, turn by turn {both(turn)}; one in twenty waits longer than {a[int(.95 * len(a))]:.3f} -> {b[int(.95 * len(b))]:.3f} s', flush=True)
        per = lambda r, k: sum(x[k] for x in r) / sum(x['saves'] for x in r)
        print(f'RESULT written data of a save, {name}: {per(old, "written_mib"):.3f} -> {per(new, "written_mib"):.3f} MiB, {factor(per(old, "written_mib"), per(new, "written_mib"))}; appended to the log {per(old, "to_the_log_mib"):.3f} -> {per(new, "to_the_log_mib"):.3f} MiB, '
              f'{factor(per(old, "to_the_log_mib"), per(new, "to_the_log_mib"))}; whole turns {both("written_mib")} MiB, to the log {both("to_the_log_mib")}, not copied yet {both("not_copied_yet_mib")}, saves {both("saves")}', flush=True)
    return bad


def undisturbed(rows):
    bad = []
    for x in rows:
        why = [k for k, b in (('not at rest before', not x['was_at_rest_before']), ('not at rest in time', x['at_rest_s_after_the_last'] is None), (f"refused: {x['refused']}", x['refused']),
                              (f"{x['not_found']} not found", x['not_found']), ('no saves', not x['saves']), (f"{x['taken_by_the_host_percent']} % of the machine's time taken by the host", x['taken_by_the_host_percent'] > 3),
                              (f"the other version used {x['use_of_the_other_version']} of a processor", x['use_of_the_other_version'] > .05)) if b]
        if why:
            bad.append(f"{x['version']} turn {x['turn']} {x['phase']}: {', '.join(why)}")
    print('RESULT no phase was disturbed: ' + (f'FAIL, {len(bad)} of {len(rows)}: ' + '; '.join(bad) if bad else f'PASS, {len(rows)} phases'), flush=True)


PHASE_TIME = {x[0]: x[1] for x in PHASES + LINKED}


def turns(sides, rows, phases, reserve):
    turn = 0
    for i in range(ROUNDS):
        t = time.time()
        if left() < 1.3 * turn + reserve:
            say(f'no time for turn {i + 1}')
            break
        for v in (OLD, NEW) if i % 2 == 0 else (NEW, OLD):
            for x in phases:
                rows.append(sides[v].phase(i + 1, *x))
        turn = time.time() - t
    return summary(rows, phases)


def main():
    rows, sides, t = [], SIDES, time.time()
    try:   # does everything work? With the smallest repository, before the long steps
        for v in (OLD, NEW):
            s = sides[v] = Side(v, ['cobra'])
            for name in ('trial', 'trial, linked worktree'):
                if name != 'trial':
                    s.link(['cobra'], 300)
                got = s.phase(0, name, 12, 1.0, ('cobra',), False)
                if not all(got[k] for k in ('saves', 'processor_s', 'answered_median_s', 'found_median_s', 'written_mib')) or got.get('no_profile'):
                    raise Fail(f'the {name} with {v} has no numbers: {got}')
    finally:
        for s in sides.values():
            s.end()
    print(f'RESULT trial: OK | took {time.time() - t:.0f} s', flush=True)
    quit_all()
    sides.clear()
    try:
        for v in (OLD, NEW):
            sides[v] = Side(v, ['gortex', 'zap', 'cobra'])
        say(subprocess.run(['free', '-m'], capture_output=True, text=True).stdout.replace('\n', ' / '))
        bad = turns(sides, rows, PHASES, 4000)
        try:
            for v in (OLD, NEW):
                sides[v].link(sorted({r for x in LINKED for r in x[3]}), 2700)
            bad += turns(sides, rows, LINKED, 120)
        except Exception as e:
            print(''.join(traceback.format_exception(e))[-2500:], flush=True)
            bad.append(f'linked worktree, no numbers: {type(e).__name__}: {str(e)[:400]}')
        undisturbed(rows)
        show_profiles(sides)
    finally:
        for s in sides.values():
            s.end()
    print('RESULT cost of a save:', 'FAIL, ' + '; '.join(bad) if bad else f'done, {len(rows)} phases', flush=True)
    return not bad


def give_up():
    time.sleep(max(1, left()))
    print('RESULT: FAIL, the time is over', flush=True)
    quit_all()
    os._exit(1)


threading.Thread(target=give_up, daemon=True).start()
try:
    good = main()
except Exception as e:
    print(''.join(traceback.format_exception(e))[-2500:], flush=True)
    print(f'RESULT cost of a save: FAIL, no numbers: {type(e).__name__}: {str(e)[:600]}', flush=True)
    good = False
quit_all()
sys.exit(0 if good else 1)
END_OF_AFTER

step "measure"
python3 $U/t/after.py 2>&1 | tee $U/out.txt; rc=$?
echo; echo "================ summary"; echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"; grep -E '^(RESULT|TABLE|COST)' $U/out.txt
grep -q '^RESULT cost of a save: done' $U/out.txt || rc=1
grep -q '^RESULT processor time of a save, .*: FAIL' $U/out.txt && rc=1
step "end, code $rc"
exit $rc
