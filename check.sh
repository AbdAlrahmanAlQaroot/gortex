#!/bin/bash
# Tests docs/upgrade-v0.64.15.md on a clean Linux machine. The version under test is the commit below this branch's own one.
#   case 1   v0.64.14 -> new version: Go, TypeScript and Python repositories, two linked worktrees, one change that is not committed
#   case 2   v0.64.13 -> v0.64.14 -> new version: do the Go links from the compiler check come back?
#   case 4   the same without a go command at the first start
#   case 5   the full check by hand
#   case 3   v0.64.11 -> v0.64.14 -> new version: old contract records, and how long saves wait
#   case 6   every command of the guide, in its order
#   case 7   a large TypeScript project: when is the first question about its code answered after the upgrade, and what is said until then?
#   case 8   the same with a new index
#   case 9   the same for the upgrade from v0.64.13 to v0.64.14
#   case 10  no upgrade: one file got a new function while the daemon was stopped, and later while it ran
#   case 11  the same with the new version only; red if a start loses a link
#   case 12  a large TypeScript project on one machine: v0.64.14 started again, the new version, and a new index, all measured in the same way
# Every case prints one line that starts with RESULT, also when it fails. NUMBERS has the times and sizes, GUIDE the single checks.
set -uo pipefail
PLAN=("13 2")   # the cases of each part
CASES=${CASES:-${PLAN[$((${PART:-1} - 1))]}}
MINUTES=${MINUTES:-162}; [ "$CASES" = 12 ] && MINUTES=170; [ "$CASES" = "13 2" ] && MINUTES=52
export UP_END=$(($(date +%s) + MINUTES * 60))
fail() { for c in $CASES; do echo "RESULT case $c: FAIL, $1"; done; exit 1; }
step() { echo "== $(date '+%T') $*"; }

step "the machine"
echo "PROCESSOR $(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -1)"; nproc; grep -m1 'model name' /proc/cpuinfo; free -m | sed -n 1,2p; df -h / /mnt 2>/dev/null; uname -r; go version; python3 -c 'import sqlite3, sys; print("python", sys.version.split()[0], "sqlite", sqlite3.sqlite_version)'
U=/mnt/up   # short, because the path of a socket must fit into 108 characters
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || fail "no work folder"
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin $U/src $U/dl

step "build the new version like a release"
NEW=$(git rev-parse 'HEAD^'); echo "commit under test: $NEW"
mkdir -p $U/bin/new
FLAGS="-s -w -X main.version=0.64.15 -X main.commit=$(git rev-parse --short "$NEW") -X main.date=$(date -u +%FT%TZ)"
if ! CGO_ENABLED=1 go build -tags netgo,osusergo,static_link -ldflags "$FLAGS -extldflags \"-static\"" -o $U/bin/new/gortex ./cmd/gortex/ 2>$U/build.txt; then
  tail -5 $U/build.txt; echo "NOTE: the static build failed, a dynamic one is tested instead"
  CGO_ENABLED=1 go build -ldflags "$FLAGS" -o $U/bin/new/gortex ./cmd/gortex/ || fail "the build failed"
fi

step "download the old versions"
for v in v0.64.11 v0.64.13 v0.64.14; do
  mkdir -p $U/dl/$v $U/bin/$v
  for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $U/dl/$v/$f "https://github.com/zzet/gortex/releases/download/$v/$f" || fail "no download of $v"; done
  (cd $U/dl/$v && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || fail "wrong checksum of $v"
  tar -xzf $U/dl/$v/gortex_linux_amd64.tar.gz -C $U/dl/$v
  cp "$(find $U/dl/$v -type f -name gortex | head -1)" $U/bin/$v/gortex || fail "no program in the file of $v"
done
for v in v0.64.11 v0.64.13 v0.64.14 new; do echo "$v: $(HOME=$U/t $U/bin/$v/gortex version 2>&1 | head -1) $(stat -c %s $U/bin/$v/gortex) bytes"; done

step "clone the repositories"
clone() { # name, address, default branch, commit
  git clone -q "https://github.com/$2" "$U/src/$1" && git -C "$U/src/$1" checkout -q -B "$3" "$4" && echo "$1 $(git -C "$U/src/$1" rev-parse --short HEAD) $(git -C "$U/src/$1" ls-files | wc -l) files" || fail "no clone of $1"
}
clone zap uber-go/zap master 5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f
clone hono honojs/hono main 4eb101dd03e66e20dfda86e6e5ebce8045d61d05
clone fastapi fastapi/fastapi master bb8c2a64981d3e806575a445115f29eddf014c77
clone template fastapi/full-stack-fastapi-template master 7e5ca88dc26278289bddc0e50432c6c8e01d699e

case " $CASES " in *" 7 "*|*" 8 "*|*" 9 "*|*" 12 "*)
  git init -q $U/src/vscode && git -C $U/src/vscode fetch -q --depth 1 https://github.com/microsoft/vscode refs/tags/1.96.0:refs/tags/1.96.0 && git -C $U/src/vscode checkout -q -b main 1.96.0 || fail "no clone of vscode"
  echo "vscode $(git -C $U/src/vscode rev-parse --short HEAD) $(git -C $U/src/vscode ls-files | wc -l) files";;
esac

step "fill the Go caches"
export GOMODCACHE=$U/gomod GOCACHE=$U/gocache GOPATH=$U/gopath GOTOOLCHAIN=local
(cd $U/src/zap && git ls-files '*go.mod' | while read -r m; do (cd "$(dirname "$m")" && go mod download && go build ./... && go vet ./...) >$U/fill.txt 2>&1 || echo "$m: $(tail -1 $U/fill.txt | cut -c1-160)"; done)
unset GOMODCACHE GOCACHE GOPATH GOTOOLCHAIN
git -C $U/src/zap status --short | head
echo "language servers in the search path: $(PATH=$UP_GOBIN:/usr/local/bin:/usr/bin:/bin; for s in gopls clangd tsserver typescript-language-server pyright pyright-langserver pylsp rust-analyzer jdtls solargraph ruby-lsp intelephense; do command -v $s; done | tr '\n' ' ')"

cat > $U/t/lib.py <<'END_OF_LIB'
"""Shared parts of the upgrade test: a home folder per case, a daemon that is measured, comparison of two stores.

READY means all of this in every look for HOLD seconds:
  status     `gortex daemon status` says ready and enrichment_complete, nothing is loading, rebuilding or still owed
  repos      `gortex repos --json` lists no outstanding work
  worktrees  every linked worktree has a ready view (each one is asked a question, because a view is built when it is used)
  cpu        the daemon uses less than a quarter of one processor
Not getting ready in time makes the case red, as do missing files, 0 links, a refused question or no answer (see red())."""
import base64, collections, gzip, hashlib, json, os, pathlib, queue, re, shutil, sqlite3, subprocess, sys, threading, time

P = pathlib.Path
Counter = collections.Counter
W = P(os.environ['UPW'])
SRC, BIN = W / 'src', W / 'bin'
END = float(os.environ['UP_END'])
GOBIN = os.environ['UP_GOBIN']
SYSPATH = '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'
R = collections.namedtuple('R', 'rc out err s')
NAMES = {p.name for p in SRC.iterdir()} if SRC.exists() else set()
BAD = []   # why the present case is red
NO_SPACE = 'forecast exceeds free space'


class Fail(Exception):
    pass


def say(*a):
    print(time.strftime('%T'), *a, flush=True)


def red(why):
    """the case fails, whatever else it finds out"""
    if why not in BAD:
        BAD.append(why)
        print('RED', why, flush=True)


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
        self.must = []   # the repositories that must be there with files and links whenever a daemon is ready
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
        r = self.run(['bash', '-c', cmd], **k)
        if cmd.startswith('gortex track ') and r.rc and NO_SPACE not in r.err:
            t, n, said = time.time(), 0, Counter()   # right after a daemon start the command can be refused, it does not wait (#2840)
            while r.rc and NO_SPACE not in r.err and time.time() - t < 180:
                n += 1
                said[f'exit code {r.rc}: ' + re.sub(r'\s+', ' ', re.sub(r'\{.*\}', '', r.err)).strip()[:150]] += 1
                time.sleep(1)
                r = self.run(['bash', '-c', cmd], **k)
            say(f'gortex track was refused {n} times, then exit code {r.rc} after {time.time() - t:.0f} s;', dict(said))
            if r.rc:
                red(f'gortex track is still refused after 180 s: {short(r, 200)}')
        return r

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
            time.sleep(.2 if self.at() < 60 else 2)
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

        def only_the_check(v):   # "deferred passes pending: [enrich]" after the end of all work: the check of this start stopped at its time limit
            return bool(s.get('enrichment_complete')) and isinstance(v, list) and all(isinstance(w, dict) and w.get('kind') == 'deferred_passes_pending' and w.get('passes') == ['enrich'] for w in v)

        def walk(o, path, into):
            if isinstance(o, dict):
                for k, v in o.items():
                    if v and k == 'work_outstanding' and only_the_check(v):
                        self.owed = sorted({str(w.get('prefix')) for w in v})
                        continue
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
        s = self.wait_ready(name, limit, hold)
        if 'ready_at' not in s:
            red(f'{name}: not ready: {json.dumps(s)[:260]}')
        if getattr(self, 'owed', None):
            print(f'OWED {name}: the compiler or type check of {self.owed} stopped before its end; status and repos list it as pending until the next start', flush=True)
        if self.b.must and 'gone_at' not in s:
            self.listed(self.b.must)
        return s

    def wait_ready(self, name, limit, hold):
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

    def listed(self, repos):
        """every repository must be there with its files, otherwise all other numbers mean nothing"""
        try:
            rows = json.loads(self.b.sh('gortex daemon status --format json', timeout=60).out).get('tracked_repos') or []
        except ValueError:
            rows = []
        have = {P(r.get('path') or '-').name: r.get('files') or 0 for r in rows}
        want = {r: len(subprocess.run(['git', 'ls-files'], cwd=self.b.path(r), capture_output=True, text=True).stdout.splitlines()) for r in repos}
        n = links(self.b.store)
        print(f'LISTED {self.tag}:', ', '.join(f'{r} {have.get(r, "MISSING")} files indexed of {k} in Git, {n[r]} links' for r, k in want.items()), flush=True)
        bad = [r for r, k in want.items() if have.get(r, 0) < .4 * k or not n[r]]
        if bad:
            raise Fail(f'{self.tag}: not indexed, only a part of it, or no links: {bad}')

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
            elif m.startswith('dataflow: ') or m in ('DEFERRED-TIMING master.ResolveAll', 'DEFERRED-TIMING master.ResolveFilesAndIncoming'):
                t.setdefault('arguments', []).append([s, m.replace('DEFERRED-TIMING ', ''), {k: j[k] for k in ('files', 'edges', 'rewritten') if k in j}])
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

def orders(c):
    """the two orders for paths that the program adds to SQLite, close enough for this machine"""
    for name, key in (('gortex_path_exact', str), ('gortex_path_folded', str.lower)):
        c.create_collation(name, lambda a, b, key=key: (key(a) > key(b)) - (key(a) < key(b)))
    return c


def ro(path):
    return orders(sqlite3.connect(f'{P(path).resolve().as_uri()}?mode=ro', uri=True, timeout=20))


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


def links(path):
    """number of links of every repository, in the main copy"""
    c = ro(path)
    try:
        _, main = shape(c)
        out = Counter()
        for p, n in c.execute(f"SELECT substr(from_id, 1, max(0, instr(from_id, '/') - 1)), count(*) FROM edges WHERE {main} GROUP BY 1"):
            if p in NAMES:
                out[p] += n
        return out
    finally:
        c.close()


def of_kind(path, kind):
    c = ro(path)
    try:
        return c.execute(f"SELECT count(*) FROM edges WHERE {shape(c)[1]} AND kind = ?", (kind,)).fetchone()[0]
    finally:
        c.close()


def some(numbers, *names):
    """these numbers of links must not be 0, otherwise the comparison with them says nothing"""
    for k in names:
        if not numbers.get(k):
            red(f'0 links from the compiler check: {k}')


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
    for p in (e[0], e[3]):   # some links name the file without the repository
        if p.split('/', 1)[0] in NAMES:
            return p.split('/', 1)[0]
    return '(outside)'


def kinds(b, title, *snaps):
    """how many links of these kinds every store has; for arguments: how many name the parameter; for return values: how many start at the function that also receives the value"""
    for name in snaps:
        x = edges(b.snap(name))
        for r in sorted({repo_of(e) for e in x} & set(NAMES)):
            mine = [e for e in x if repo_of(e) == r]
            k = Counter(e[2] for e in mine)
            arg, ret = [e for e in mine if e[2] == 'arg_of'], [e for e in mine if e[2] == 'returns_to']
            print(f'KINDS {title} {name} {r}:', ', '.join(f'{q} {k[q]}' for q in ('similar_to', 'semantically_related', 'co_change', 'value_flow', 'calls', 'references')),
                  f'| arg_of {len(arg)}, to a parameter {sum("#param:" in e[1] for e in arg)} | returns_to {len(ret)}, from the receiving function itself {sum(e[0] == e[1].split("#")[0] for e in ret)}', flush=True)


def side_by_side(b, title, a_name, b_name, n=10):
    """the same place in both stores, with the text of the line"""
    x, y = edges(b.snap(a_name)), edges(b.snap(b_name))
    only_x, only_y = x.keys() - y.keys(), y.keys() - x.keys()
    for kind, same, other in (('arg_of', 0, 1), ('returns_to', 1, 0)):
        there = collections.defaultdict(list)
        for e in only_y:
            if e[2] == kind:
                there[(e[same], e[3], e[4])].append(e)
        rows = [(e, there[(e[same], e[3], e[4])]) for e in sorted(only_x) if e[2] == kind]
        paired = [r for r in rows if r[1]]
        shape = Counter((repo_of(e), ('names the parameter' if '#param:' in e[other] else 'names the function') if other else ('starts at the receiving function' if e[0] == e[1].split('#')[0] else 'starts at another function'),
                         ('names the parameter' if '#param:' in o[0][other] else 'names the function') if other else ('starts at the receiving function' if o[0][0] == o[0][1].split('#')[0] else 'starts at another function')) for e, o in paired)
        print(f'PAIRS {title} {kind}: {len(rows)} only in {a_name}, {len(paired)} of them have a partner in {b_name};', '; '.join(f'{r}: {a_name} {p}, {b_name} {q}: {c}' for (r, p, q), c in shape.most_common(8)), flush=True)
        step = max(1, len(paired) // n)
        for e, o in paired[::step][:n]:
            r, _, f = e[3].partition('/')
            try:
                line = (b.path(r) / f).read_text(errors='replace').split('\n')[int(e[4]) - 1].strip()[:150]
            except (OSError, ValueError, IndexError):
                line = '?'
            print(f'      {kind} {e[3]}:{e[4]} source: {line}')
            print(f'         {a_name}: {e[0]} -> {e[1]} ({x[e]})')
            for q in o[:2]:
                print(f'         {b_name}: {q[0]} -> {q[1]} ({y[q]})')
    sys.stdout.flush()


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
        if r in NAMES and not (kx and ky):
            red(f'{title}: {r} has 0 links in the store "{b if kx else a}"')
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


BESIDES = {}   # what an answer says besides its rows, for example that it is incomplete


def besides(text):
    o = json.loads(text)
    cut = lambda v: v if not isinstance(v, (dict, list)) else {k: cut(x) for k, x in v.items() if not isinstance(x, list)} if isinstance(v, dict) else f'{len(v)} rows'
    return json.dumps(cut(o))[:500]


def ask(d, symbols, places):
    """{(place, tool, symbol): rows or the refusal}"""
    got = {}
    for place, where in places.items():
        for sid, name in symbols:
            for tool, args in (('get_callers', {'id': sid, 'depth': 1, 'limit': 500}), ('find_usages', {'id': sid, 'limit': 500}), ('search_symbols', {'query': name, 'limit': 20})):
                r = d.b.call(tool, args, where)
                try:
                    if r.rc or '"error_code"' in r.out[:600]:
                        raise ValueError
                    got[place, tool, sid] = rows_of(r.out)
                    BESIDES[d.tag, place, tool, sid] = besides(r.out)
                except ValueError:
                    got[place, tool, sid] = short(r, 200)
            if len(got) == 3 and all(isinstance(v, str) for v in got.values()):   # nothing below could be believed
                raise Fail(f'the first questions got no real answer: {got}')
    return got


def compare_answers(title, x, y, a='upgraded', b='fresh', limit=30):
    same = diff = origin = refused = empty = 0
    for k in sorted(x.keys() | y.keys()):
        p, q = x.get(k), y.get(k)
        if isinstance(p, str) or isinstance(q, str):
            refused += 1
            if p != q or refused <= 3:
                print(f'      refused {k}: {a}: {p if isinstance(p, str) else len(p or ())} | {b}: {q if isinstance(q, str) else len(q or ())}')
            continue
        empty += not p and not q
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
            if k[1] != 'search_symbols':
                for t, v in BESIDES.items():
                    if t[1:] == k:
                        print(f'         {t[0]}, besides its rows: {v}')
                for name, z in ((a, m), (b, l)):
                    for r in z[1:12]:
                        print(f'         only {name}: {f(r)}')
    s = {'asked': len(x.keys() | y.keys()), 'same': same, 'other_origin_only': origin, 'different': diff, 'refused': refused, 'empty_in_both': empty}
    show(f'ANSWERS {title}:', s)
    if refused:
        red(f'{title}: {refused} of {s["asked"]} questions were refused')
    if not s['asked'] or empty * 2 > s['asked']:
        red(f'{title}: {empty} of {s["asked"]} answers are empty in both stores')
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


SHORT_NAMES = set('explore search read relations trace analyze ask change review pr recall workspace response capabilities edit refactor remember workspace_admin overlay session publish_review'.split())


class Mcp:
    """A small MCP client over `gortex mcp`. Like a coding agent it runs in the folder of the project;
    away=True is a program that starts it for the project from another folder."""

    def __init__(self, box, client, cwd, away=False, **extra):
        self.again, self.old_names = (box, client, cwd, away, extra), None
        self.err = open(box.d / 'tmp' / f'mcp-{time.monotonic_ns()}.err', 'w+')
        self.p = subprocess.Popen(['gortex', 'mcp'] if away else ['bash', '-c', 'gortex mcp; exit $?'], cwd=cwd, env=box.env(**extra), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, text=True, bufsize=1)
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
        """(is it an error, text). A session has the 21 short names; the others exist only in a session with GORTEX_TOOLS=full."""
        if name not in SHORT_NAMES and 'GORTEX_TOOLS' not in self.again[4]:
            if not self.old_names:
                box, client, cwd, away, extra = self.again
                self.old_names = Mcp(box, client, cwd, away, **extra, GORTEX_TOOLS='full')
            return self.old_names.tool(name, args, timeout)
        m = self.ask('tools/call', {'name': name, 'arguments': args}, timeout)
        if 'error' in m:
            return True, json.dumps(m['error'])
        r = m.get('result', {})
        t = '\n'.join(c.get('text', '') for c in r.get('content', []) if c.get('type') == 'text')
        return bool(r.get('isError')), t or json.dumps(r.get('structuredContent', r))

    def prove(self, text, name, args, limit=120):
        """a real answer in this session before anything is measured or compared with it"""
        end, t = time.time() + limit, ''
        while time.time() < end:
            bad, t = self.tool(name, args)
            if not bad and text in t:
                return self
            time.sleep(2)
        raise Fail(f'no real answer in a session of {self.again[1]}: {t[:300]}')

    def close(self):
        if self.old_names:
            self.old_names.close()
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()
        self.err.seek(0)
        return self.err.read()
END_OF_LIB

cat > $U/t/cases.py <<'END_OF_CASES'
"""Cases 1 to 5 of the upgrade test. Every case prints its numbers and one line that starts with RESULT."""
import traceback
from lib import *

OLD, NEW = 'v0.64.14', 'new'
WANT = {'zap': 'SugaredLogger', 'hono': 'Hono', 'fastapi': 'FastAPI', 'template': 'UserBase'}
FRESH = 'cd ~/.gortex/store && rm -f store.sqlite store.sqlite-wal store.sqlite-shm'


def want(*repos):
    return {r: WANT[r] for r in repos}


def tree(b, name, commit):
    """a linked worktree of zap with a change of its own, committed or not"""
    z, t = b.path('zap'), b.path(name)
    b.git(z, 'worktree', 'add', '-q', '-b', name, str(t))
    with open(t / 'options.go', 'a') as f:
        f.write(f'\nfunc upcheck{name[-1].upper()}() *Logger {{ return New(nil) }}\n')
    if commit:
        b.git(t, 'commit', '-qam', 'a change of its own')
    return t, z, 'SugaredLogger'


def fill(b, version, repos, trees=()):
    """an old (or the new) version, empty at first: track the repositories one after the other and wait"""
    b.install(version)
    d = Daemon(b, version, trees=trees)
    if d.r.rc:
        raise Fail(f'{version} did not start: {short(d.r)}')
    b.must = list(repos)
    for r in repos:
        q = b.sh(f'gortex track {b.path(r)}', timeout=900)
        say(f'track {r}: {q.s} s,', short(q, 200))
        if q.rc:
            raise Fail(f'{version} did not accept {r}: {short(q)}')
    say(version, 'filled:', json.dumps(d.settle(version)))
    return d


def measured(b, tag, wanted, trees=(), args='', patience=900, **extra):
    """start the installed version on the present store and measure until everything is ready"""
    had = b.files()
    d = Daemon(b, tag, args, trees=trees, **extra)
    if d.r.rc:
        d.quit = True
        raise Fail(f'{tag}: the daemon did not start: {short(d.r, 600)}')
    got, said = d.first_answers(wanted, max(600, patience))
    for r in wanted.keys() - got.keys():
        red(f'{tag}: no right answer about {r}')
    s = d.settle(tag, limit=patience)
    t = d.timeline()
    d.m = {'files_before_MiB': had, 'first_right_answer_s': got, 'ready_s': s.get('ready_at', s), 'ready_parts_s': s.get('parts'), **t}
    if 'schema_done_at' in t:
        d.m['peak_log_schema_MiB'] = d.wal_until(t['schema_done_at'] + 1)
    show(f'TIMES {tag}:', d.m)
    for text, at in list(said.items())[:6]:
        say(f'   first asked at {at} s:', text)
    return d


def end(d):
    d.stop()
    s = d.sizes()
    show(f'SIZES {d.tag}:', {**s, 'stop_s': d.took_stop, 'schema': version(d.b.store) if d.b.store.exists() else None})
    d.m = {**d.m, **s}
    return d.m


def main_file(m):
    return m['files_after_MiB'].get('store.sqlite', 0)


def brief(m):
    return (f"backup {m.get('backup_took', 'none')} s, schema steps {m.get('schema_steps')}, first answers {m['first_right_answer_s']} s, ready {m['ready_s']} s, "
            f"Go check {[[x[0], round(x[2] - x[1], 1)] for x in m.get('go_check', []) if len(x) > 2]} s, log peak {m['peak_log_MiB']} MiB (schema {m.get('peak_log_schema_MiB', '-')}), "
            f"memory peak {m['peak_memory_MiB']} MiB (own {m['peak_own_memory_MiB']}, helpers {m['peak_helpers_MiB']}), disk peak {m['peak_disk_MiB']} MiB, "
            f"store {m['files_before_MiB'].get('store.sqlite', 0)} -> {main_file(m)} MiB, files after {m['files_after_MiB']}")


def questions(b, stores, symbols, trees):
    """ask both stores the same; {store: answers}"""
    out = {}
    for name in stores:
        b.use(name)
        d = Daemon(b, f'{name}, asked', trees=trees)
        say(name, 'ready for questions:', json.dumps(d.settle(name, limit=400, hold=8)))
        out[name] = {}
        for repo, some in symbols.items():
            places = {repo: b.path(repo)}
            if repo == 'zap':
                places.update({t.name: t for t, *_ in trees})
            out[name].update(ask(d, some, places))
        d.stop()
    return out


def case1():
    """v0.64.14 to the new version: three repositories, two linked worktrees, one of them with a change that is not committed"""
    repos = ['zap', 'hono', 'fastapi']
    b = Box('c1', repos)
    trees = [tree(b, 'zap-a', True), tree(b, 'zap-b', False)]
    end(fill(b, OLD, repos, trees))
    old_links = go_links(b.store)
    b.keep('old')

    b.install(NEW)
    up = end(measured(b, 'upgrade', want(*repos), trees))
    copy = b.store.parent / 'store.sqlite.v50.backup'
    saved = version(copy) if copy.exists() else None
    b.keep('upgraded')

    # links between files that change together: does the upgrade keep them, and does the command bring them back?
    co = {'before': of_kind(b.snap('old'), 'co_change'), 'upgraded': of_kind(b.store, 'co_change')}
    for i in range(2):
        d = Daemon(b, 'co-change links' + (', one more start' if i else ''))
        d.settle(d.tag, limit=400, hold=8)
        for r in () if i else repos:
            q = b.sh(f'gortex enrich cochange {b.path(r)}', timeout=600)
            say(f'$ gortex enrich cochange {r}: {q.s} s', short(q, 200))
            if q.rc:
                red(f'gortex enrich cochange {r} is refused: {short(q, 160)}')
        d.settle(d.tag, limit=400, hold=8)
        d.stop()
        co['after one more start' if i else 'after gortex enrich cochange'] = of_kind(b.store, 'co_change')

    b.use('old')
    b.install(NEW)
    say('fresh index as in the guide:', short(b.sh(FRESH)))
    fresh = end(measured(b, 'fresh index', want(*repos), trees))
    b.keep('fresh')
    co['fresh index'] = of_kind(b.store, 'co_change')
    show('CO_CHANGE case 1:', co)
    if co['upgraded'] < .9 * co['before']:
        red(f'links between files that change together are lost: {co}')

    shutil.rmtree(b.home)
    b.home.mkdir()
    end(fill(b, NEW, repos, trees))
    b.keep('tracked')

    kinds(b, 'case 1', 'old', 'upgraded', 'fresh', 'tracked')
    side_by_side(b, 'case 1', 'upgraded', 'fresh')
    d1 = compare('upgraded/fresh', b.snap('upgraded'), b.snap('fresh'))
    d2 = compare('tracked/fresh', b.snap('tracked'), b.snap('fresh'), a='tracked')
    symbols = {r: pick(b.snap('fresh'), r) for r in repos}
    symbols['zap'] += [('zap/sugar.go::SugaredLogger.Warn', 'Warn'), ('zap/zapcore/encoder.go::ISO8601TimeEncoder', 'ISO8601TimeEncoder')]
    symbols['zap'] += [(r[0], 'New') for r in one(b.snap('fresh'), "SELECT id FROM nodes WHERE view_gen = 0 AND id LIKE '%errors%New' AND id NOT LIKE 'zap/%' ORDER BY 1 LIMIT 2")]
    say('asked about:', json.dumps({k: [s[0] for s in v] for k, v in symbols.items()}))
    a = questions(b, ('upgraded', 'fresh'), symbols, trees)
    q = compare_answers('upgraded/fresh', a['upgraded'], a['fresh'])

    must = {'schema is 52': version(b.snap('upgraded')) == 52, 'the upgraded store got ready': isinstance(up['ready_s'], float), 'the fresh index got ready': isinstance(fresh['ready_s'], float),
            'the backup is a version 50 store': saved == 50}
    bad = [k for k, v in must.items() if not v]
    show('NUMBERS case 1 upgrade:', {'text': brief(up)})
    show('NUMBERS case 1 fresh index:', {'text': brief(fresh)})
    n = {'before': old_links, 'upgraded': go_links(b.snap('upgraded')), 'fresh': go_links(b.snap('fresh'))}
    some(n, *n)
    state = 'FAIL, not true: ' + ', '.join(bad) if bad else 'OK' if not (d1['more'] or d1['less'] or q['different']) else 'WORKS, WITH DIFFERENCES'
    return (f"{state} | links only in the upgraded store {d1['more']}, only in the fresh index {d1['less']} | answers: {q} | added with track instead: only there {d2['more']}, only in the fresh index {d2['less']} | "
            f"Go links from the compiler check: {n} | links between files that change together: {co}")


def case2():
    """v0.64.13, v0.64.14, new version: do the Go links from the compiler check come back?"""
    b = Box('c2', ['zap'])
    trees = [tree(b, 'zap-a', True)]
    n = {}
    end(fill(b, 'v0.64.13', ['zap'], trees))
    n['v0.64.13'] = go_links(b.store)
    b.keep('first')
    b.install(OLD)
    end(measured(b, 'v0.64.14 after v0.64.13', want('zap'), trees))
    n['v0.64.14'] = go_links(b.store)
    b.keep('old')
    b.install(NEW)
    up = end(measured(b, 'new after v0.64.13 and v0.64.14', want('zap'), trees))
    n['new'] = go_links(b.store)
    b.keep('upgraded')
    b.use('old')
    b.install(NEW)
    b.sh(FRESH)
    fresh = end(measured(b, 'fresh index', want('zap'), trees))
    n['fresh'] = go_links(b.store)
    b.keep('fresh')
    kinds(b, 'case 2', 'first', 'old', 'upgraded', 'fresh')
    side_by_side(b, 'case 2', 'upgraded', 'fresh')
    d = compare('upgraded/fresh', b.snap('upgraded'), b.snap('fresh'), examples=3)
    a = questions(b, ('upgraded', 'fresh'), {'zap': pick(b.snap('fresh'), 'zap') + [('zap/sugar.go::SugaredLogger.Warn', 'Warn')]}, trees)
    q = compare_answers('upgraded/fresh', a['upgraded'], a['fresh'])
    show('NUMBERS case 2 upgrade:', {'text': brief(up)})
    show('NUMBERS case 2 fresh index:', {'text': brief(fresh)})
    some(n, *n)
    ok = n['fresh'] and n['new'] >= .99 * n['fresh']
    return f"{'OK' if ok else 'FAIL, the links did not come back'} | links from the compiler check: {n} | only in the upgraded store {d['more']}, only in the fresh index {d['less']} | answers: {q}"


def contracts(d, repo, limit):
    """ask for contracts until the answer is complete: (seconds or None, number of tries, last answer)"""
    t, n, last = time.time(), 0, ''
    while time.time() - t < min(limit, max(20, left() - 60)):
        n += 1
        r = d.b.call('contracts', {}, d.b.path(repo), timeout=90)
        last = re.sub(r'\s+', ' ', r.out + ' ' + r.err)
        if r.rc == 0 and not re.search(r'"fresh":\s*false|"state":\s*"(building|pending|stale|incomplete)|contract_analysis_pending|required_capability_incomplete', last):
            return round(time.time() - t, 1), n, last
        time.sleep(.7)
    return None, n, last


def told(last):
    m = re.search(r'"contract_analysis":\s*\{[^{}]*\}', last)
    return (m[0] if m else last[:260]) + ' total=' + str((re.search(r'"total":\s*(\d+)', last) or [0, '?'])[1])


class Watch(threading.Thread):
    """when does each repository have no old records any more?"""

    def __init__(self, b, t0):
        super().__init__(daemon=True)
        self.b, self.t0, self.done, self.first, self.quit = b, t0, {}, None, False
        self.start()

    def run(self):
        while not self.quit:
            try:
                r = {k: v.get('v2', 0) for k, v in records(self.b.store).items()}
                self.first = self.first or dict(r)
                for k, n in r.items():
                    if not n and self.first.get(k):
                        self.done.setdefault(k, round(time.time() - self.t0, 1))
            except Exception:
                pass
            time.sleep(.25)


class Saver(threading.Thread):
    """renames a small function again and again: how long does the save take, and when can it be found?"""

    def __init__(self, b, repo, file, name):
        super().__init__(daemon=True)
        self.b, self.repo, self.f, self.name, self.i, self.rows, self.quit = b, b.path(repo), b.path(repo) / file, name, 0, [], False
        self.m = Mcp(b, 'upgrade-test', self.repo).prove(f'::{name}0x', 'search', {'operation': 'symbols', 'query': f'{name}0x', 'options': {'limit': 5}})
        self.start()

    def tool(self, name, args):
        bad, text = self.m.tool(name, args, 120)
        return bad, text

    def run(self):
        while not self.quit:
            a, z = f'{self.name}{self.i}x', f'{self.name}{self.i + 1}x'
            t = time.time()
            bad, text = self.tool('edit', {'operation': 'file', 'target': {'file': str(self.f)}, 'match': a, 'replacement': z})
            ack = time.time() - t
            if bad:
                self.rows.append((t, ack, None, text[:200]))
                if len([r for r in self.rows if r[3]]) > 5:
                    return
                time.sleep(1)
                continue
            self.i += 1
            seen = None
            while time.time() - t < 90 and not self.quit:
                bad, text = self.tool('search', {'operation': 'symbols', 'query': z, 'options': {'limit': 5}})
                if not bad and f'::{z}' in text:
                    seen = time.time() - t
                    break
                time.sleep(.05)
            self.rows.append((t, ack, seen, ''))
            time.sleep(.2)

    def stats(self, a, z):
        r = [x for x in self.rows if a <= x[0] < z]
        f = lambda v: 'none' if not v else f'n={len(v)} median {sorted(v)[len(v) // 2]:.2f} max {max(v):.2f}'
        return f"answered [{f([x[1] for x in r if not x[3]])}] found [{f([x[2] for x in r if x[2]])}] not found in time {sum(1 for x in r if not x[2] and not x[3])} refused {[x[3] for x in r if x[3]][:2]}"


MARK = {'zap': ('options.go', '\nfunc upcheck0x() int { return 0 }\n'), 'hono': ('src/hono.ts', '\nexport function upcheck0x() { return 0 }\n'),
        'fastapi': ('fastapi/applications.py', '\n\ndef upcheck0x():\n    return 0\n'), 'template': ('backend/app/crud.py', '\n\ndef upcheck0x():\n    return 0\n')}


def case3():
    """v0.64.11, v0.64.14, new version: are old contract records renewed, how long does it take, and how long do saves wait?"""
    repos = ['zap', 'hono', 'fastapi', 'template']
    b = Box('c3', repos)
    for r, (f, text) in MARK.items():
        with open(b.path(r) / f, 'a') as h:
            h.write(text)
        b.git(b.path(r), 'commit', '-qam', 'a function to rename')
    (b.home / '.gortex').mkdir()
    (b.home / '.gortex/config.yaml').write_text('repos:\n' + ''.join(f'  - path: {b.path(r)}\n    name: {r}\n    workspace: demo\n' for r in repos))
    b.must = repos
    b.install('v0.64.11')
    d = Daemon(b, 'v0.64.11')
    if d.r.rc:
        raise Fail('v0.64.11 did not start: ' + short(d.r))
    say('v0.64.11 filled:', json.dumps(d.settle('v0.64.11')))
    s, n, last = contracts(d, 'zap', 120)
    say(f'v0.64.11 contracts: complete after {s} s, {n} tries:', told(last))
    end(d)
    say('records of v0.64.11:', json.dumps(records(b.store)))

    b.install(OLD)
    d = measured(b, 'v0.64.14 after v0.64.11', want(*repos))
    s, n, last = contracts(d, 'zap', 60)
    stuck = s is None
    say(f'v0.64.14 contracts: complete after {s} s, {n} tries:', told(last))
    fault = d.log('contract projection owner source missing', 2)
    end(d)
    old = records(b.store)
    say('records after v0.64.14:', json.dumps(old))
    b.keep('old')
    had = sum(v.get('v2', 0) for v in old.values())
    if not had:
        raise Fail('no old records are left before the last step, so nothing is tested')

    b.install(NEW)
    up = measured(b, 'new after v0.64.11 and v0.64.14', want(*repos))
    say('records after the upgrade, before anyone asks for contracts:', json.dumps(records(b.store)))
    up = end(up)
    b.keep('new')

    # the renewal on its own
    d = Daemon(b, 'renewal alone')
    d.settle('renewal alone', limit=400, hold=10)
    start = records(b.store)
    t0 = time.time()
    w = Watch(b, t0)
    s, n, last = contracts(d, 'zap', 150)   # they never got complete in the first run, in no version
    time.sleep(1)
    w.quit = True
    alone = {'old_records_before': {k: v.get('v2', 0) for k, v in start.items()}, 'complete_after_s': s, 'tries': n, 'records_renewed_after_s': w.done}
    show('RENEWAL alone:', alone)
    say('answer:', told(last))
    d.log('waits for new boundary receipts|baseline|could not be renewed|capture failed', 12)
    say('records after the renewal:', json.dumps(records(b.store)))
    end(d)
    after = records(b.store)
    say('files that still have an old record:', one(b.store, "SELECT repo_prefix, file_path, accepted FROM generation_contract_boundary_receipt WHERE view_gen = 0 AND version LIKE '%v2' LIMIT 20"))
    b.keep('renewed')

    # the same with saves going on
    b.use('new')
    d = Daemon(b, 'renewal with saves')
    d.settle('renewal with saves', limit=400, hold=10)
    savers = {r: Saver(b, r, MARK[r][0], 'upcheck') for r in ('fastapi', 'zap')}
    t1 = time.time()
    time.sleep(25)
    t2 = time.time()
    w = Watch(b, t2)
    s2, n2, last2 = contracts(d, 'zap', 150)
    t3 = time.time()
    time.sleep(20)
    w.quit = True
    show('RENEWAL with saves:', {'complete_after_s': s2, 'tries': n2, 'records_renewed_after_s': w.done})
    for r, x in savers.items():
        x.quit = True
        print(f'SAVES {r} before: {x.stats(t1, t2)}')
        print(f'SAVES {r} during: {x.stats(t2, t3)}')
        print(f'SAVES {r} after:  {x.stats(t3, time.time())}')
    saves = {r: x.stats(t2, t3) for r, x in savers.items()}
    for r, x in savers.items():
        if not [1 for y in x.rows if not y[3]]:
            red(f'{r}: no save was accepted: {[y[3] for y in x.rows][:1]}')
    for x in savers.values():
        x.join(5)
        x.m.close()
    end(d)
    say('records after the renewal with saves:', json.dumps(records(b.store)))

    # a fresh index has the same contracts?
    b.use('new')
    for r in repos:
        b.git(b.path(r), 'checkout', '-q', '-f', 'HEAD')
    b.sh(FRESH)
    d = measured(b, 'fresh index', want(*repos))
    s3, _, last3 = contracts(d, 'zap', 150)
    say(f'fresh index, contracts: complete after {s3} s:', told(last3))
    end(d)
    b.keep('fresh')
    diff = compare('renewed/fresh', b.snap('renewed'), b.snap('fresh'), a='renewed')

    # what the guide says for people who stay on v0.64.14
    b.use('old')
    b.install(OLD)
    d = Daemon(b, 'workaround on v0.64.14')
    d.settle('workaround', limit=400, hold=8)
    for r in repos:
        q = b.sh(f'gortex call index_repository --arg path={b.path(r)}', timeout=300)
        say(f'workaround {r}: {q.s} s', short(q, 240))
        if q.rc:
            q = b.sh(f'gortex call index_repository --arg path={b.path(r)}', timeout=300, cwd=b.path(r))
            say(f'   the same from inside the repository: {q.s} s', short(q, 240))
    say('workaround, settled:', json.dumps(d.settle('workaround', limit=600, hold=8)))
    s4, _, last4 = contracts(d, 'zap', 90)
    say(f'workaround, contracts: complete after {s4} s:', told(last4), 'records', json.dumps(records(b.store)))
    end(d)

    left_over = sum(v.get('v2', 0) for v in after.values())
    show('NUMBERS case 3 upgrade:', {'text': brief(up)})
    if s is None:
        red('the question about contracts is refused' + (', also in a fresh index and in v0.64.14' if s3 is None and stuck else ', but not in a fresh index' if s3 is not None else ''))
    ok = left_over <= .01 * had
    return (f"{'OK' if ok else 'FAIL, the old records were not renewed'} | v0.64.14 was stuck: {stuck}, with the known log line: {bool(fault)} | old records before {had}, after {left_over} | contracts complete after {s} s alone, "
            f"{s2} s with saves | saves during the renewal: {saves} | total now {told(last).rsplit('total=', 1)[1]}, fresh {told(last3).rsplit('total=', 1)[1]} | links only renewed {diff['more']}, only fresh {diff['less']} | "
            f"workaround on v0.64.14 works: {s4 is not None} ({s4} s)")


def case4():
    """no go command at the first start of the new version, go is there later"""
    b = Box('c4', ['zap'])
    end(fill(b, OLD, ['zap']))
    n = {'v0.64.14': go_links(b.store)}
    b.keep('old')
    b.install(NEW)
    b.go = False
    say('go at the first start:', short(b.sh('command -v go || echo "no go command"')))
    d = measured(b, 'first start, no go command', want('zap'))
    d.log('go command|toolchain|go-types|provider (un|not )available|enrichment (starting|complete)', 12)
    say('status:', short(b.sh('gortex daemon status | head -40'), 1800))
    say('an answer meanwhile:', re.sub(r'\s+', ' ', b.call('get_callers', {'id': 'zap/sugar.go::SugaredLogger.Warn', 'depth': 1}, b.path('zap')).out)[:900])
    end(d)
    n['first start, no go'] = go_links(b.store)
    say('markers:', one(b.store, 'SELECT repo_prefix, provider, substr(indexed_sha, 1, 9), coverage FROM enrichment_state WHERE view_gen = 0'))
    b.go = True
    say('go at the second start:', short(b.sh('command -v go')))
    for i, before in ((2, ''), (3, ''), (4, 'GORTEX_WARMUP_FORCE_ENRICH=1 ')):
        if i == 4 and n['start 3, go is there'] >= .99 * n['v0.64.14']:
            break
        d = Daemon(b, f'start {i}', before=before)
        say(f'start {i}:', json.dumps(d.settle(f'start {i}')))
        d.log('enrichment (starting|complete)|full check|go-types: package load', 8)
        end(d)
        n[f'start {i}, go is there' + (', forced' if before else '')] = go_links(b.store)
    some(n, 'v0.64.14', 'start 2, go is there')
    ok = n['start 2, go is there'] >= .99 * n['v0.64.14']
    return f"{'OK, the links come back by themselves' if ok else 'FAIL, the links stay missing after a normal start'} | links from the compiler check: {n}"


def case5():
    """the full check by hand, exactly as in the guide"""
    b = Box('c5', ['zap'])
    z = b.path('zap')
    branch = b.git(z, 'symbolic-ref', '--short', 'HEAD')
    end(fill(b, NEW, ['zap']))
    n = {'full': go_links(b.store)}
    b.keep('full')
    d = Daemon(b, 'a save')
    d.settle('a save', limit=300, hold=6)
    for f in ('logger.go', 'zapcore/json_encoder.go'):
        pkg = re.search(r'^package \w+$', (z / f).read_text(), re.M)[0]
        r = b.call('edit_file', {'path': str(z / f), 'old_string': pkg + '\n', 'new_string': pkg + '\n\n// a saved comment\n'}, z)
        say('save', f, r.s, 's', short(r, 160) if r.rc else 'ok')
    d.settle('after the save', limit=300, hold=6)
    d.stop()
    n['after two saves'] = go_links(b.store)
    d = Daemon(b, 'normal start')
    d.settle('normal start', limit=300)
    d.stop()
    n['after a normal start'] = go_links(b.store)

    def forced(name):
        d = Daemon(b, 'stand-in')   # the guide's two lines need a running daemon
        r = b.sh('gortex daemon stop')
        say('$ gortex daemon stop:', short(r, 200))
        d.stop()
        d = Daemon(b, name, before='GORTEX_WARMUP_FORCE_ENRICH=1 ')
        say('$ GORTEX_WARMUP_FORCE_ENRICH=1 gortex daemon start --detach:', short(d.r, 300))
        s = d.settle(name)
        say(name, json.dumps(s))
        d.log('enrichment (starting|complete)|go-types: package load', 6)
        d.stop()
        n[name] = go_links(b.store)
        return s
    s1 = forced('after the forced start')
    d = Daemon(b, 'later start')
    d.settle('later start', limit=300, hold=8)
    d.stop()
    n['after a later normal start'] = go_links(b.store)

    b.git(z, 'checkout', '-q', '-f', 'HEAD')
    b.use('full')
    d = Daemon(b, 'branch switch')
    d.settle('branch switch', limit=300, hold=6)
    b.git(z, 'checkout', '-q', '--detach', 'v1.27.0')
    time.sleep(3)
    say('on v1.27.0:', json.dumps(d.settle('on v1.27.0', limit=300, hold=8)))
    b.git(z, 'checkout', '-q', branch)
    time.sleep(3)
    say('back again:', json.dumps(d.settle('back again', limit=300, hold=8)))
    d.stop()
    n['after a branch switch and back'] = go_links(b.store)
    d = Daemon(b, 'normal start')
    d.settle('normal start', limit=300)
    d.stop()
    n['then a normal start'] = go_links(b.store)
    s2 = forced('then the forced start')
    some(n, *n)
    ok = all(n[k] >= .99 * n['full'] for k in ('after the forced start', 'then the forced start', 'after a later normal start'))
    return f"{'OK' if ok else 'FAIL, the forced start does not bring all links back'} | links from the compiler check: {n} | forced start ready after {s1.get('ready_at')} and {s2.get('ready_at')} s"


CLASS = 'CodeEditorWidget'


def big_box(name):
    b = Box(name, ['vscode'])
    b.must = ['vscode']
    (b.home / '.gortex').mkdir()
    (b.home / '.gortex/config.yaml').write_text(f'repos:\n  - path: {b.path("vscode")}\n    name: vscode\n')
    return b


def usages(b, file, when, tag):
    """what find_usages answers now, and which of its files really contain the name (whole word, anywhere in the text, so also in comments)"""
    repo, out = b.path('vscode'), {}
    r = b.sh(f'git grep -lwI {CLASS}', cwd=repo, timeout=120)
    real = set(r.out.split())
    for key, more in (('as asked', {}), ('with min_tier text_matched', {'min_tier': 'text_matched'})):
        r = b.call('find_usages', {'id': f'vscode/{file}::{CLASS}', 'limit': 0, **more}, repo, timeout=120)
        try:
            j = json.loads(r.out)
        except ValueError:
            out[key] = short(r, 300)
            continue
        e = [x for x in j.get('edges') or [] if isinstance(x, dict)]
        kinds = collections.Counter(f"{x.get('kind')}/{x.get('origin') or x.get('tier') or '-'}" for x in e)
        files = {re.sub(r'^vscode/', '', x.get('from', '')).split('::')[0] for x in e}
        wrong, missing = sorted(files - real), sorted(real - files - {file})
        out[key] = {'links': len(e), 'files': len(files), 'files without the name': len(wrong), 'files with the name that are missing': len(missing), 'kinds': dict(kinds.most_common(12)), 'summary': j.get('usage_summary'),
                    **{k: j[k] for k in ('heuristic_suppressed', 'text_matched_suppressed', 'name_only_candidates', 'total_edges', 'truncated', 'caveat', 'warming') if k in j}}
        say(f'USAGES {tag} | {when} | {key}: {len(files)} files, {len(wrong)} of them without the name, {len(missing)} files with the name are missing (of {len(real)} files with the name)')
        print('      ', json.dumps(out[key])[:900])
        print('       without the name:', wrong[:6], '| missing:', missing[:6], flush=True)
    return out


def big(b, tag, patience):
    """start the installed version on the present store and ask three questions again and again, until each has its first right answer"""
    repo, had = b.path('vscode'), b.files()
    file = str(next(repo.glob('src/**/codeEditorWidget.ts')).relative_to(repo))
    ask3 = {'search_symbols': ({'query': CLASS, 'limit': 10}, lambda t: f'::{CLASS}' in t), 'find_usages': ({'id': f'vscode/{file}::{CLASS}', 'limit': 500}, lambda t: len(set(re.findall(r'src/vs/[\w/.-]+\.ts', t))) > 1),
            'read_file': ({'path': file}, lambda t: f'class {CLASS}' in t)}
    size = lambda t: len(set(re.findall(r'src/vs/[\w/.-]+\.ts', t)))
    d = Daemon(b, tag)
    if d.r.rc:
        d.quit = True
        raise Fail(f'{tag}: the daemon did not start: {short(d.r, 600)}')
    st = b.sh('gortex daemon status', timeout=60)
    status_at = d.at()
    m = Mcp(b, 'claude-code', repo)

    short_name = {'search_symbols': ('search', {'operation': 'symbols', 'query': CLASS, 'options': {'limit': 10}}), 'read_file': ('read', {'operation': 'file', 'target': {'file': file}}),
                  'find_usages': ('relations', {'operation': 'usages', 'target': {'symbol': f'vscode/{file}::{CLASS}'}, 'options': {'limit': 500}})}

    def session(tool, args):
        bad, t = m.tool(*short_name[tool], 90)
        return not bad, t

    def command(tool, args):
        r = b.call(tool, args, repo, timeout=90)
        return not r.rc, r.out if not r.rc else r.err or r.out
    ways = {'session': session, 'command line': command}
    got, rows, said = {}, {}, collections.OrderedDict()
    done, looked = None, 0
    while len(got) < 6 and d.at() < patience and d.alive() and not (done and d.at() - done > 60):
        if d.at() - looked > 15:   # all work is done, but a question is still not answered: do not wait for ever
            looked = d.at()
            try:
                j = json.loads(b.sh('gortex daemon status --format json', timeout=60).out)
            except ValueError:
                j = {}
            done = (done or d.at()) if j.get('ready') and j.get('enrichment_complete') else None
        for way, ask_it in ways.items():
            for tool, (args, right) in ask3.items():
                if (way, tool) in got:
                    continue
                asked = d.at()
                fine, t = ask_it(tool, args)
                if fine and '"error_code"' not in t[:600] and right(t):
                    got[way, tool], rows[way, tool] = d.at(), size(t)
                    say(f'FIRST {tag} | {way}: {tool}: right answer after {d.at()} s ({size(t)} files named)')
                    if (way, tool) == ('command line', 'find_usages'):
                        usages(b, file, f'first answer, {d.at():.0f} s', tag)
                    continue
                code = (re.search(r'(repo_loading|repo_rebuilding|repo_not_tracked|repo_unavailable|family_pending)', t) or re.search(r'"error_code":\s*"(\w+)"', t) or ['', 'no error code'])[1]
                phase = (re.search(r'"phase":\s*"(\w+)"', t) or re.search(r'phase[ :=]+(\w+)', t) or ['', '-'])[1]
                k = (way, tool, code, phase)
                x = said.setdefault(k, [asked, asked, 0, re.sub(r'\s+', ' ', t)[:420], ''])
                if way == 'session' and code in ('repo_not_tracked', 'no error code') and x[2] > 40 and ('command line', tool) in got:
                    raise Fail(f'{tool} gets no real answer in the session, but on the command line: {t[:300]}')
                x[1], x[2], x[4] = d.at(), x[2] + 1, (re.search(r'"percent":\s*(\d+)', t) or ['', ''])[1]
        time.sleep(.3 if d.at() < 60 else 2)
    m.close()
    for (way, tool, code, phase), (a, z, n, text, percent) in said.items():
        print(f'REFUSED {tag} | {way}: {tool}: {code}, phase {phase}: {a:.0f} to {z:.0f} s, {n} times' + (f', percent at the end {percent}' if percent else ''))
    shown = set()
    for (way, tool, code, phase), x in said.items():
        if (code, phase) not in shown:
            shown.add((code, phase))
            print(f'      text of {code}, phase {phase}: {x[3]}')
    sys.stdout.flush()
    s = d.settle(tag, limit=patience)
    say('ids in the store:', one(b.store, f"SELECT id, kind FROM nodes WHERE view_gen = 0 AND name = '{CLASS}' LIMIT 5"))
    later = {}
    for tool, (args, right) in ask3.items():
        fine, t = command(tool, args)
        later[tool] = size(t) if fine else short(R(1, '', t, 0), 120)
    usages(b, file, 'all work done', tag)
    parts, busy = collections.Counter(), collections.Counter()
    for _, msg, j in d.events():
        if msg == 'indexer: reconcile phase complete':
            parts[j.get('phase')] += float(j.get('elapsed') or 0)
            busy[j.get('phase')] += 1
    say(f'READ AGAIN {tag}:', ', '.join(f'{k} {v:.1f} s in {busy[k]} parts' for k, v in parts.most_common(14)) or 'no such lines in the log')
    t = d.timeline()
    d.m = {'files_before_MiB': had, 'status_answers_s': status_at if not st.rc else short(st, 100), 'first_right_answer_s': {f'{w}: {k}': v for (w, k), v in got.items()}, 'files_named_first': {f'{w}: {k}': v for (w, k), v in rows.items()}, 'files_named_when_ready': later,
           'ready_s': s.get('ready_at', s), 'ready_parts_s': s.get('parts'), **t}
    show(f'TIMES {tag}:', d.m)
    for sec, msg, j in d.events():   # the steps of the start
        if msg.startswith('daemon: ') and not re.search(r'cache|socket|cap$|serving', msg):
            say(f'   log {sec:8.1f}', msg, json.dumps({k: v for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace')})[:220])
    for way in ways:
        for tool in ask3:
            if (way, tool) not in got:
                red(f'{tag}: {way}: {tool} got no right answer in {d.at():.0f} s')
    long_steps(d, tag)
    m = end(d)
    show(f'NUMBERS {tag}:', {'text': brief(m)})
    return m


def big_text(m):
    f = m['first_right_answer_s']
    return (f"status answers after {m['status_answers_s']} s, first right answers " + ', '.join(f'{k} {v} s' for k, v in f.items()) + f"; all work done {m['ready_s']} s; memory {m['peak_memory_MiB']} MiB, log {m['peak_log_MiB']} MiB, "
            f"store {m['files_after_MiB'].get('store.sqlite')} MiB; files named at first {m['files_named_first']}, when ready {m['files_named_when_ready']}")


def upgrade_of_big(name, before, after, tag):
    b = big_box(name)
    b.install(before)
    d = Daemon(b, f'{before}, first index')
    say(before, 'filled:', json.dumps(d.settle(d.tag, limit=3000)))
    end(d)
    b.install(after)
    return big_text(big(b, tag, 4500))


def case7():
    """a large TypeScript project, upgrade from v0.64.14: when are the first questions about its code answered, and what is said until then?"""
    return 'OK | upgrade from v0.64.14: ' + upgrade_of_big('c7', OLD, NEW, 'upgrade')


def case8():
    """the same project with a new index"""
    b = big_box('c8')
    b.install(NEW)
    return 'OK | new index: ' + big_text(big(b, 'new index', 3000))


def case9():
    """the same project, upgrade from v0.64.13 to v0.64.14: is it new that questions have to wait?"""
    return 'OK | upgrade from v0.64.13 to v0.64.14: ' + upgrade_of_big('c9', 'v0.64.13', OLD, 'v0.64.14 after v0.64.13')


def case10(versions=((OLD, 'c10a'), (NEW, 'c10b')), strict=False):
    """no upgrade at all: one file gets a new function at its end while the daemon is stopped. Do the links from arguments in the old functions of that file still name the parameters after the next start?
    And: a parameter gets a new name. Does the link from a call in another file, which did not change, name the parameter it has now?"""
    out, callers, file, other = {}, {}, 'zapcore/json_encoder.go', 'zapcore/caller_here.go'
    node = f'zap/{file}::'
    first, after = 'first index', 'start after a new function was added'
    # what is done: a new function, a comment, or 'old>new' for the name of the parameter of takeThis
    steps = [('a new function saved while the daemon runs', 'extraOne'), ('a parameter renamed while the daemon runs', 'label>title'),
             (after, 'extraTwo'), ('one more start', ''), ('a comment saved while the daemon runs', '//'), ('another new function saved while the daemon runs', 'extraThree'),
             ('start after a parameter was renamed', 'title>heading'), ('one more start after that', ''), ('a parameter renamed again while the daemon runs', 'heading>caption')]

    def count(path):
        e = [e for e in edges(path) if e[3] == f'zap/{file}' and '::extra' not in e[0] + e[1]]
        arg, ret = [x for x in e if x[2] == 'arg_of'], [x for x in e if x[2] == 'returns_to']
        return {'arg_of': len(arg), 'to a parameter': sum('#param:' in x[1] for x in arg), 'returns_to': len(ret), 'from the receiving function itself': sum(x[0] == x[1].split('#')[0] for x in ret)}

    def caller(path, now):
        """the links between the call in the other file and takeThis; right is exactly one arg_of, to the parameter with its present name"""
        e = sorted((e[2], e[0].split('::')[-1], e[1].split('::')[-1]) for e in edges(path) if e[3] == f'zap/{other}' and e[2] in ('arg_of', 'returns_to', 'calls'))
        return {'right': [x[2] for x in e if x[0] == 'arg_of'] == [f'takeThis#param:{now}'], 'parameter now': now, 'links': [' '.join(x) for x in e]}

    def add(b, what):
        if '>' in what:
            old, now = what.split('>')
            f = b.path('zap') / file
            s = f.read_text()
            assert s.count(f'takeThis({old} string') == 1
            f.write_text(s.replace(f'takeThis({old} string, n int) string {{ return {old} }}', f'takeThis({now} string, n int) string {{ return {now} }}'))
            return
        with open(b.path('zap') / file, 'a') as f:
            f.write('\n// one more line\n' if what == '//' else f'\nfunc {what}(n int) int {{ return n + 1 }}\n')

    def flow(b, now):
        q = b.call('flow_between', {'source_id': node + 'passOn#param:text', 'sink_id': node + 'takeIt#param:word'}, b.path('zap'))
        o = b.call('flow_between', {'source_id': f'zap/{other}::callIt#param:text', 'sink_id': node + f'takeThis#param:{now}'}, b.path('zap'))
        def said(r):
            try:
                j = json.loads(r.out)
                return f"{j['total']} paths, the first with {len(j['paths'][0].get('edges') or j['paths'][0].get('hops') or j['paths'][0]) if j['paths'] else 0} parts"
            except (ValueError, KeyError, TypeError, AttributeError, IndexError):
                return short(r, 420)
        return {'in the same file': said(q), 'from the other file': said(o)}
    paths = {}
    for v, name in versions:
        b = Box(name, ['zap'])
        with open(b.path('zap') / file, 'a') as f:
            f.write('\nfunc passOn(n int, text string) string { return takeIt(text, n) }\n\nfunc takeIt(word string, n int) string { return word }\n\nfunc takeThis(label string, n int) string { return label }\n')
        (b.path('zap') / other).write_text('package zapcore\n\nfunc callIt(text string) string { return takeThis(text, 1) }\n')
        b.git(b.path('zap'), 'add', '-A')
        b.git(b.path('zap'), 'commit', '-qm', 'four functions')
        now = 'label'
        end(fill(b, v, ['zap']))
        b.keep('before')
        out[v], callers[v] = {first: count(b.store)}, {first: caller(b.store, now)}
        for step, what in steps:
            saved = step.endswith('while the daemon runs')
            if what and not saved:
                add(b, what)
            d = Daemon(b, f'{v}, {step}')
            d.settle(d.tag, limit=400)
            if step == steps[0][0]:
                paths[v, first] = flow(b, now)
                show(f'FLOW {v}, {first}:', paths[v, first])
            if saved:
                add(b, what)
                time.sleep(12)
                d.settle(d.tag, limit=400)
            now = what.split('>')[1] if '>' in what else now
            paths[v, step] = flow(b, now)
            show(f'FLOW {d.tag}:', paths[v, step])
            t = d.timeline()
            show(f'STEPS {d.tag}:', {'reread': t.get('reread'), 'arguments': t.get('arguments')})
            d.m = {}
            end(d)
            out[v][step], callers[v][step] = count(b.store), caller(b.store, now)
            if what.startswith('extra') and not any(f'::{what}' in e[0] + e[1] for e in edges(b.store)):
                red(f'{d.tag}: the new function {what} is not in the store, so this step proves nothing')
            if step == after:
                b.keep('after')
        side_by_side(b, f'case 10 {v}', 'after', 'before', 10)
        for k, n in out[v].items():
            show(f'ARGUMENTS case 10 {v}, {k}:', n)
            show(f'CALLER case 10 {v}, {k}:', callers[v][k])
    if strict:
        # after a start as many right links as after the save before it, and both data paths are found at every point
        wrong, had = [], None
        for v, o in out.items():
            for k, n in o.items():
                if k != first and had and k != steps[0][0] and (n['to a parameter'] < had['to a parameter'] or n['from the receiving function itself'] > had['from the receiving function itself'] or n['arg_of'] != had['arg_of'] or n['returns_to'] != had['returns_to']):
                    wrong.append(f'{k}: {n}, before it {had}')
                if k == steps[0][0]:   # the state after a save, while the daemon runs, is what every later point must keep
                    had = n
                wrong += [f'{k}: no data path {w}' for w, a in paths[v, k].items() if not re.match(r'[1-9]\d* paths', a)]
                if not callers[v][k]['right']:
                    wrong.append(f'{k}: the call in the other file: {callers[v][k]}')
        return ('OK, every start keeps the links' if had and not wrong else 'FAIL, ' + '; '.join(wrong or ['nothing was compared'])) + f' | {out}'
    bad = [f'{v}: {k}' for v, o in out.items() for k, n in o.items() if n != o[first]]
    far = [f'{v}: {k}' for v, o in callers.items() for k, n in o.items() if not n['right']]
    return ('OK' if not bad + far else f'FAIL, links in the changed file differ from the first index: {bad}; the call in the other file does not name the parameter: {far}')


def case11():
    """case 10 with the new version only: red if a start loses one of the links"""
    return case10(((NEW, 'c11'),), True)


def long_steps(d, tag, n=12):
    """the longest steps of this start, and the whole log of the daemon, so that a later question needs no new run"""
    mine = [(s, m, j) for s, m, j in d.events() if s >= 0]
    took = sorted(((float(j['elapsed']), s, m, j) for s, m, j in mine if isinstance(j.get('elapsed'), (int, float)) and j['elapsed'] >= 1), key=lambda x: -x[0])
    for e, s, m, j in took[:n]:
        print(f'STEP {tag}: {e:7.1f} s, ends at {s:7.1f} s: {m}', json.dumps({k: v for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace', 'elapsed')})[:200])
    for s, m, j in mine:
        if re.search(r'semantic|enrichment|tstypes', m):
            print(f'CHECK {tag}: {s:7.1f} s: {m}', json.dumps({k: v for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace')})[:300])
    text = '\n'.join(json.dumps([s, m, {k: v for k, v in j.items() if k not in ('ts', 'msg', 'stacktrace')}]) for s, m, j in mine)
    packed = base64.b64encode(gzip.compress(text.encode(), 9)).decode()
    name = re.sub(r'\W+', '-', tag)
    print(f'WHOLE LOG {tag}: {len(mine)} lines, {len(packed)} characters packed')
    if len(packed) < 3_000_000:
        for i in range(0, len(packed), 6000):
            print(f'PACKED {name} {packed[i:i + 6000]}')
    sys.stdout.flush()


class Asker(threading.Thread):
    """asks the same two questions again and again in an agent session: how long does the longest answer take?"""

    def __init__(self, b, symbol):
        super().__init__(daemon=True)
        self.rows, self.quit = [], False
        self.asked = {'search': ('search', {'operation': 'symbols', 'query': CLASS, 'options': {'limit': 10}}), 'usages': ('relations', {'operation': 'usages', 'target': {'symbol': symbol}, 'options': {'limit': 500}})}
        self.m = Mcp(b, 'claude-code', b.path('vscode')).prove(f'::{CLASS}', *self.asked['search'], limit=300)
        self.start()

    def run(self):
        while not self.quit:
            for k, (tool, args) in self.asked.items():
                t = time.time()
                bad, text = self.m.tool(tool, args, 180)
                self.rows.append((k, time.time() - t, bad or CLASS not in text, text[:160]))
                time.sleep(.5)

    def told(self):
        out = {}
        for k in self.asked:
            v = sorted(x[1] for x in self.rows if x[0] == k and not x[2])
            out[k] = f"{len(v)} answers, median {v[len(v) // 2]:.2f} s, longest {v[-1]:.2f} s" if v else 'no answer'
            wrong = [x[3] for x in self.rows if x[0] == k and x[2]]
            if wrong:
                out[k] += f', {len(wrong)} refused or without the name, e.g. {wrong[0]}'
        return out


def owes(b):
    s, r = b.sh('gortex daemon status', timeout=60), b.sh('gortex repos', timeout=60)
    f = lambda x: next((l.strip()[:200] for l in (x.out + x.err).split('\n') if 'pending' in l), 'nothing pending')
    return {'status': f(s), 'repos': f(r)}


def without_limit(b, symbol):
    """the new version on a store whose type check stopped early, started with GORTEX_LSP_ENRICH_TIMEOUT=0: how long does the check take, does the entry go away, and how long do questions and saves take meanwhile?
    Saves come in a second start on a copy: a file that is saved during the check must be checked again, so the entry could stay because of them."""
    out = {}
    b.keep('before the check without a limit')
    d = Daemon(b, 'check without a limit', GORTEX_LSP_ENRICH_TIMEOUT='0')
    if d.r.rc:
        raise Fail(short(d.r))
    out['entry at the start'] = owes(b)
    q, over = Asker(b, symbol), None
    while left() > 780 and d.alive() and not over:
        time.sleep(5)
        over = next((s for s, m, _ in d.events() if m == 'daemon: enrichment complete' and s > 0), None)
    q.quit = True
    out['start work done after s'] = over or f'not finished after {d.at():.0f} s'
    out['type check'] = [f"{s:.0f} s: {m} " + json.dumps({k: j[k] for k in ('provider', 'language', 'deadline', 'duration_ms', 'elapsed', 'partial', 'abort_reason', 'phase', 'after', 'reason', 'error') if k in j}) for s, m, j in d.events()
                         if s >= 0 and re.search(r'semantic enrichment (starting|complete|partial|failed|deadline)|apply resuming|resume point|stopped partial', m) and 'typescript' in json.dumps(j) + m + 'typescript' * ('partial' in m)]
    time.sleep(20 if over else 0)
    out['entry at the end'] = owes(b)
    out['meanwhile'] = q.told()
    q.join(200)
    q.m.close()
    show('WITHOUT LIMIT:', out)
    long_steps(d, d.tag)
    d.m = {}
    show('WITHOUT LIMIT sizes:', end(d))
    if left() < 480:
        print('WITHOUT LIMIT saves: left out, not enough time')
        return out
    b.use('before the check without a limit')
    d = Daemon(b, 'check without a limit, with saves', GORTEX_LSP_ENRICH_TIMEOUT='0')
    q, s = Asker(b, symbol), Saver(b, 'vscode', NUMBERS, 'upcheck')
    t = time.time()
    while time.time() - t < min(240, left() - 300) and not any(m == 'daemon: enrichment complete' and a > 0 for a, m, _ in d.events()):
        time.sleep(3)
    running = not any(m == 'daemon: enrichment complete' and a > 0 for a, m, _ in d.events())
    q.quit = s.quit = True
    out['saves'] = {'text': s.stats(t, time.time()), 'the check was still running at the end': running, 'questions': q.told()}
    show('WITHOUT LIMIT saves:', out['saves'])
    d.m = {}
    end(d)
    return out


NUMBERS = 'src/vs/base/common/numbers.ts'


def case12():
    """a large TypeScript project, everything on one machine: one store made by v0.64.14, then v0.64.14 started again on it, then the new version on a copy of the same store, then a new index of the new version"""
    b, out = big_box('c12'), {}
    with open(b.path('vscode') / NUMBERS, 'a') as f:   # a small function for the saves at the end
        f.write('\nexport function upcheck0x() { return 0; }\n')
    b.git(b.path('vscode'), 'commit', '-qam', 'a function to rename')
    b.install(OLD)
    d = Daemon(b, 'v0.64.14, first index')
    say('filled:', json.dumps(d.settle(d.tag, limit=3000)))
    d.m = d.timeline()
    show(f'TIMES {d.tag}:', d.m)
    long_steps(d, d.tag)
    end(d)
    b.keep('made by v0.64.14')
    for tag, version_, limit in (('v0.64.14 started again', OLD, 2400), ('upgrade', NEW, 3600), ('new index', NEW, 3000)):
        if tag == 'new index':
            shutil.rmtree(b.home / '.gortex/store', ignore_errors=True)
        else:
            b.use('made by v0.64.14')
        b.install(version_)
        out[tag] = big(b, tag, limit)
    text = ' || '.join(f'{k}: {big_text(m)}' for k, m in out.items())
    if left() < 1500:
        print('WITHOUT LIMIT: left out, not enough time')
        return 'OK | ' + text
    file = str(next(b.path('vscode').glob('src/**/codeEditorWidget.ts')).relative_to(b.path('vscode')))
    try:
        text += ' || check without a limit: ' + json.dumps(without_limit(b, f'vscode/{file}::{CLASS}'))[:1500]
    except Exception as e:   # the last step must not take the other results along
        print(traceback.format_exc()[-1500:])
        red(f'the check without a limit: {type(e).__name__}: {str(e)[:200]}')
    return 'OK | ' + text


def compiler_gap(title, name, x_path, y_path):
    """links of the Go compiler check in a new index of the same files: are they in the other store, and who made them there?"""
    x, y = edges(x_path), edges(y_path)
    made_there = [e for e, m in y.items() if m == 'go-types']
    away = [e for e in made_there if e not in x]
    other = Counter((e[2], x[e]) for e in made_there if e in x and x[e] != 'go-types')
    extra = [e for e, m in x.items() if m == 'go-types' and e not in y]
    print(f'GAP {title}, {name}: {len(made_there)} compiler links in a new index of the same files | not there: {len(away)} {dict(Counter(e[2] for e in away).most_common(8))} | '
          f'there with another maker: {sum(other.values())}', {f'{k} by {m}': n for (k, m), n in other.most_common(6)}, f'| only here: {len(extra)} {dict(Counter(e[2] for e in extra).most_common(6))}', flush=True)
    if away:
        print('      not there, by the file they stand in:', dict(Counter(e[3] for e in away).most_common(8)))
    for word, some_ in (('not there', away), ('only here', extra)):
        seen = Counter()
        for e in sorted(some_, key=lambda e: (e[2], e[4] % 7, e[0])):
            seen[e[2]] += 1
            if seen[e[2]] <= 3:
                print(f'      {word}: {e[2]} {e[0]} -> {e[1]} @{e[3]}:{e[4]}')
    sys.stdout.flush()
    return {'not there': len(away), 'other maker': sum(other.values()), 'only here': len(extra)}


def case13():
    """case 5 again in detail, with v0.64.14 and with the new version: every step against a new index of the same files"""
    out = {}
    for v in (OLD, NEW):
        b = Box('c13', ['zap'])
        z = b.path('zap')
        branch = b.git(z, 'symbolic-ref', '--short', 'HEAD')
        force = 'GORTEX_WARMUP_FORCE_ENRICH=1 '

        def start(tag, before='', keep=True):
            d = Daemon(b, f'{v}, {tag}', before=before)
            d.settle(d.tag, limit=300, hold=8)
            if not keep:
                return d
            d.stop()
            b.keep(tag)

        def new_index(tag):
            b.sh(FRESH)
            start(tag)
        end(fill(b, v, ['zap']))
        start('started again')
        start('forced, nothing changed', force)
        new_index('new index')

        b.use('started again')
        was = {f: (z / f).stat() for f in ('logger.go', 'zapcore/json_encoder.go')}
        d = start('two saves', keep=False)
        for f in ('logger.go', 'zapcore/json_encoder.go'):
            pkg = re.search(r'^package \w+$', (z / f).read_text(), re.M)[0]
            r = b.call('edit_file', {'path': str(z / f), 'old_string': pkg + '\n', 'new_string': pkg + '\n\n// a saved comment\n'}, z)
            say('save', f, r.s, 's', short(r, 160) if r.rc else 'ok')
            if r.rc:
                red(f'{v}: the save of {f} was refused')
        d.settle(f'{v}, after the saves', limit=300, hold=8)
        d.stop()
        b.keep('two saves')
        start('saves, normal start')
        start('saves, forced start', force)
        start('saves, later normal start')
        new_index('new index with the saves')

        b.git(z, 'checkout', '-q', '-f', 'HEAD')
        for f, st in was.items():   # with the old times too, so that the next start does not find changed files
            os.utime(z / f, ns=(st.st_atime_ns, st.st_mtime_ns))
        b.use('started again')
        d = start('branch switch', keep=False)
        b.git(z, 'checkout', '-q', '--detach', 'v1.27.0')
        time.sleep(3)
        d.settle(f'{v}, on v1.27.0', limit=300, hold=8)
        b.git(z, 'checkout', '-q', branch)
        time.sleep(3)
        d.settle(f'{v}, back again', limit=300, hold=8)
        d.stop()
        b.keep('branch switch')
        start('switch, normal start')
        start('switch, forced start', force)

        steps = {'new index': ('started again', 'forced, nothing changed', 'branch switch', 'switch, normal start', 'switch, forced start'),
                 'new index with the saves': ('two saves', 'saves, normal start', 'saves, forced start', 'saves, later normal start')}
        n = {k: go_links(b.snap(k)) for against, names in steps.items() for k in (against, *names)}
        some(n, *n)
        g = {k: compiler_gap(v, k, b.snap(k), b.snap(against)) for against, names in steps.items() for k in names}
        out[v] = {k: {'compiler links': n[k], **g.get(k, {})} for k in n}
        for k, against in (('saves, forced start', 'new index with the saves'), ('switch, forced start', 'new index')):
            compare(f'{v}, {k}/{against}', b.snap(k), b.snap(against), a='forced', b='new index', examples=2, limit=10)
    print('STEPS links of the compiler check | not there | there with another maker | only here')
    for k in out[NEW]:
        print(f'STEPS {k:28}', *(f'| {v}: ' + ' / '.join(str(out[v][k].get(q, '-')) for q in ('compiler links', 'not there', 'other maker', 'only here')) for v in out))
    sys.stdout.flush()
    worse = [k for k in out[NEW] if out[NEW][k].get('not there', 0) > out[OLD][k].get('not there', 0)]
    lost = {k: out[NEW][k]['not there'] for k in ('saves, forced start', 'switch, forced start')}
    return (f"{'OK' if not any(lost.values()) else 'WORKS, WITH DIFFERENCES'} | after the forced start not there: {lost}, in v0.64.14 { {k: out[OLD][k]['not there'] for k in lost} } | "
            f"steps where the new version misses more than v0.64.14: {worse or 'none'}")
END_OF_CASES

cat > $U/t/guide.py <<'END_OF_GUIDE'
"""Case 6 of the upgrade test: the commands of the upgrade guide as they are written there, in the same order.
Every check prints a line that starts with GUIDE and says ok, NOT AS WRITTEN or look (nothing to decide by itself)."""
import traceback
from cases import *

CHECKS = []


def check(name, good, text='', width=700):
    word = 'look' if good is None else 'ok' if good else 'NOT AS WRITTEN'
    CHECKS.append((name, good))
    t = str(text).strip()
    print(f'GUIDE {len(CHECKS):02d} [{word}] {name}' + (f'\n      ' + t[:width].replace('\n', '\n      ') if t else ''), flush=True)
    return good


def text_of(r, n=700):
    return f'exit code {r.rc}, {r.s} s\n' + (r.out + ('\n[stderr] ' + r.err if r.err.strip() else '')).strip()[:n]


def cmd(b, line, good=None, cwd=None, timeout=180, width=700, **env):
    r = b.sh(line, cwd=cwd, timeout=timeout, **env)
    try:
        fine = None if good is None else bool(good(r))
    except Exception as e:
        fine, r = False, r._replace(err=f'{r.err}\n[the check itself: {e!r}]')
    check('$ ' + line.replace(str(W), '..').replace('\n', ' ; ')[:170], fine, text_of(r, width), width + 60)
    return r


def refused_in_background(b, reason, times=10, or_log=False):
    """a start in the background returns when the socket is there: does it still tell why the store was refused?"""
    said = Counter()
    for _ in range(times):
        r = b.sh('gortex daemon start --detach', timeout=100)
        text = re.sub(r'pid \d+', 'pid N', re.sub(r'\s+', ' ', r.out + r.err)).replace(str(W), '..')
        said[f'exit code {r.rc}, ' + ('names the reason' if reason in text else 'names the log file, names the reason' if or_log and 'cache/daemon.log' in text else 'does not name the reason: ' + text[:200])] += 1
        time.sleep(1)
    quit_all()
    check(f'gortex daemon start --detach tells the reason every time ("{reason[:60]}")', all(k.endswith(', names the reason') and 'exit code 0' not in k for k in said), '\n'.join(f'{n} of {times}: {k}' for k, n in said.items()), 1200)
    say('gortex daemon status after a refused start:', short(b.sh('gortex daemon status'), 500))


def callers_of_errors_new(b, where, title):
    """asked with the name that the guide uses, and with the id in the store"""
    ids = [r[0] for r in one(b.store, "SELECT DISTINCT id FROM nodes WHERE id LIKE '%errors%New' AND id NOT LIKE 'zap/%' ORDER BY 1")]
    say(title, 'ids of errors.New in the store:', ids)
    got = {}
    for i in ['errors.New', *ids[:3]]:
        for place in ('zap', where):
            r = b.call('get_callers', {'id': i, 'depth': 1, 'limit': 50}, b.path(place))
            got[i, place] = len({x for x in rows_of(r.out) if x[1].startswith('zap/')}) if not r.rc else short(r, 160)
    for k, v in got.items():
        say(f'   {title}, get_callers {k[0]} asked in {k[1]}:', v)
    return got


def start(b, tag, args='', trees=(), limit=400, hold=5, settle=True, **k):
    d = Daemon(b, tag, args, trees=trees, **k)
    if settle and not d.r.rc:
        d.ready = d.settle(tag, limit=limit, hold=hold)
    return d


def foreground(b, line, seconds):
    """run a command that may not come back: (did it come back, its text, the process)"""
    f = open(b.d / 'tmp/foreground', 'w+')
    p = subprocess.Popen(['bash', '-c', line], cwd=b.repos, env=b.env(), stdin=subprocess.DEVNULL, stdout=f, stderr=subprocess.STDOUT)
    try:
        p.wait(seconds)
    except subprocess.TimeoutExpired:
        pass
    f.seek(0)
    return p.poll() is not None, f.read(), p


def sums(b):
    """what is in the store; reading it can leave an empty log file behind, which does not count"""
    return {f.name: sha(f) for f in (b.store, b.store.with_name('store.sqlite-wal')) if f.exists() and f.stat().st_size}


def version_of_copy(b):
    """the version of a store that was cut off, read from a copy so that the store itself is not touched"""
    c = b.d / 'tmp/copy'
    shutil.rmtree(c, ignore_errors=True)
    c.mkdir()
    for f in ('store.sqlite', 'store.sqlite-wal'):
        if (b.store.parent / f).exists():
            shutil.copy2(b.store.parent / f, c / f)
    try:
        db = orders(sqlite3.connect(c / 'store.sqlite'))
        v = db.execute('PRAGMA user_version').fetchone()[0], db.execute('PRAGMA quick_check').fetchone()[0]
        db.close()
        return v
    except sqlite3.Error as e:
        return f'unreadable: {e}', '?'


def free(p):
    s = os.statvfs(p)
    return s.f_bavail * s.f_frsize


def big(b):
    return {str(f.relative_to(b.home)): mib(f.stat().st_size) for f in b.home.rglob('*') if f.is_file() and not f.is_symlink() and f.stat().st_size > 3 << 20 and 'bin/' not in str(f.relative_to(b.home))}


# ---- the parts, in the order of the guide ----------------------------------------------------------------------------

def setup(b, trees):
    d = fill(b, OLD, ['zap', 'template'], trees)
    for tool, a in (('save_note', {'body': 'UPCHECK-NOTE about options.go', 'tags': 'upgrade-check', 'pinned': True}), ('store_memory', {'body': 'UPCHECK-MEMORY about options.go', 'title': 'upgrade check', 'kind': 'decision', 'importance': 3, 'tags': 'upgrade-check'})):
        r = b.call(tool, a, b.path('zap'))
        say(tool, short(r, 160))
        if r.rc:
            red(f'{tool} is refused: {short(r, 160)}')
    callers_of_errors_new(b, 'zap-a', 'v0.64.14')
    say('v0.64.14, files larger than 3 MiB:', json.dumps(big(b)))
    d.settle('setup', limit=200, hold=5)
    end(d)
    b.keep('old')


def disk_space(b, trees):
    b.use('old')
    b.install(NEW)
    s = b.store.parent
    copy = sum(f.stat().st_size for f in s.iterdir() if f.name in ('store.sqlite', 'store.sqlite-wal'))
    ps, pages, unused = [one(b.store, f'PRAGMA {p}')[0][0] for p in ('page_size', 'page_count', 'freelist_count')]
    written = ((pages - unused) * 20 + 99) // 100
    need = 32 + written * (ps + 24) + max(0, written - unused) * ps + (64 << 20)
    say(f'store with its log {mib(copy)} MiB; expected need for the schema steps {mib(need)} MiB = 64 MiB + {100 * (need - (64 << 20)) / ((pages - unused) * ps):.0f}% of the data')
    img, aside = b.d / 'disk.img', b.d / 'aside'
    s.rename(aside)
    s.mkdir()
    for c in (['truncate', '-s', str(2 * copy + need + (400 << 20)), str(img)], ['mkfs.ext4', '-q', '-F', '-m', '0', '-O', '^has_journal', str(img)], ['sudo', 'mount', '-o', 'loop', str(img), str(s)], ['sudo', 'chown', str(os.getuid()), str(s)],
              ['cp', '-a', f'{aside}/.', str(s)]):
        subprocess.run(c, check=True)
    shutil.rmtree(aside)
    filler = s / 'filler'

    def leave(n):
        filler.unlink(missing_ok=True)
        subprocess.run(['fallocate', '-l', str(max(4096, free(s) - int(n))), str(filler)], check=True)
        return mib(free(s))
    d = None
    try:
        before = sums(b)
        say('free now', leave(need * .8), 'MiB')
        r = cmd(b, 'gortex daemon start', lambda r: r.rc and 'not enough free disk space to upgrade the sqlite store schema' in r.out + r.err and 'the store was not modified' in r.out + r.err, timeout=60)
        plain = re.sub(r'\s+', ' ', r.out + r.err)
        check('too little space: the text is the one in the guide', bool(re.search(r'not enough free disk space to upgrade the sqlite store schema: upgrading \S+ from v50 to v52 needs \d+ bytes \([\d.]+ MiB\) free, \d+ bytes \([\d.]+ MiB\) available; '
              r'the store was not modified — free disk space on that volume or move the store to a larger one, then start again', plain)), plain, 900)
        refused_in_background(b, 'not enough free disk space to upgrade the sqlite store schema')
        check('too little space: the store is unchanged and still version 50', sums(b) == before and version(b.store) == 50, f'{before} {sums(b)} version {version(b.store)}')
        say('free now', leave(need + copy / 2), 'MiB, room for the upgrade but not for a copy')
        d = Daemon(b, 'no room for a copy', '--http-addr 127.0.0.1:7411')
        began = time.time()
        end_wait = time.time() + 60
        while time.time() < end_wait and not [1 for _, m, _ in d.events() if 'schema migration complete' in m]:
            time.sleep(.2)
        filler.unlink(missing_ok=True)
        hit = d.log('upgrading the store schema without a backup', 2)
        check('no room for a copy: the upgrade runs, the log says "upgrading the store schema without a backup" and why', bool(hit) and not list(s.glob('*.backup*')), f'schema {version(b.store)}, files {b.files()}, reason {hit[0][2].get("reason") if hit else None}')
        web = lambda p: b.sh(f'curl -s -m 5 -w " HTTP %{{http_code}}" http://127.0.0.1:7411{p}')
        say(f'/healthz {time.time() - began:.0f} s after the start:', short(web('/healthz'), 400))
        d.settle('no room for a copy', limit=300, hold=5)
        while time.time() - began < 45:
            time.sleep(1)
        r = web('/healthz')
        check('/healthz answers 503 when the disk stays nearly full for 30 seconds', 'HTTP 503' in r.out, f'free {mib(free(s))} MiB\n' + short(r, 600))
        r = web('/v1/health')
        check('/v1/health answers 200 with status degraded and reasons', 'HTTP 200' in r.out and 'degraded' in r.out and '"reasons"' in r.out, short(r, 700))
        r = b.sh('gortex daemon status')
        check('gortex daemon status has a health: line', bool(re.search(r'^\s*health:', r.out, re.M)), '\n'.join(l for l in r.out.splitlines() if 'health' in l.lower()) or r.out[:600])
        big_repo = b.path('fastapi')
        subprocess.run(['cp', '-a', str(SRC / 'fastapi'), str(big_repo)], check=True)
        r = cmd(b, f'gortex track {big_repo}', lambda r: r.rc and NO_SPACE in r.out + r.err and 'remains tracked in config' in r.out + r.err, timeout=400)
        m = b.sh('gortex repos')
        check('the refused repository is listed as not indexed', any('fastapi' in l and 'not indexed' in l for l in m.out.splitlines()), m.out, 700)
    finally:
        if d:
            d.stop()
        if subprocess.run(['sudo', 'umount', str(s)]).returncode:
            subprocess.run(['sudo', 'umount', '-l', str(s)])
        img.unlink(missing_ok=True)
        shutil.rmtree(b.path('fastapi'), ignore_errors=True)


def the_backup(b, trees):
    b.use('old')
    b.install(NEW)
    had = b.files()
    d = Daemon(b, 'first start', trees=trees)
    seen, t = {}, time.time()
    while time.time() - t < 45:   # what a user sees in the status while the start works
        r = b.sh('gortex daemon status')
        for l in r.out.splitlines():
            k = re.sub(r'\d+', 'N', l.strip())
            if re.search(r'warm|check|enrich|load|pending|rebuil|ready|progress|%|health|start|upgrad|version', l, re.I) and k not in seen:
                seen[k] = (round(time.time() - d.t0, 1), l.strip()[:200])
        time.sleep(.4)
    d.settle('first start', limit=400, hold=5)
    check('gortex daemon status shows the progress of the start and of the Go check', None, '\n'.join(f'{a:6} s  {l}' for a, l in sorted(seen.values())[:45]), 5000)
    say('timeline:', json.dumps(d.timeline()))
    got = callers_of_errors_new(b, 'zap-a', 'new version')
    check('get_callers for errors.New lists the callers from a linked worktree, asked with this name', isinstance(got['errors.New', 'zap-a'], int) and got['errors.New', 'zap-a'] > 0, got, 900)
    check('get_callers for errors.New lists as many callers in a linked worktree as in the main checkout', all(v == got[i, 'zap'] for (i, w), v in got.items() if w == 'zap-a'), '')
    r = b.sh('gortex daemon status')
    check('gortex daemon status lists every stored full copy, its size and why it is kept', None, '\n'.join(l for l in r.out.splitlines() if re.search(r'cop(y|ies)|kept|base|shared', l, re.I)) or r.out, 1500)
    copy = b.store.parent / 'store.sqlite.v50.backup'
    check('the backup is next to the store', copy.exists() and version(copy) == 50, f'before {had}, now {b.files()}')
    d.stop()
    b.keep('up')

    one_sum, when = sha(copy), copy.stat().st_mtime
    for f in ('store.sqlite', 'store.sqlite-wal', 'store.sqlite-shm'):
        (b.store.parent / f).unlink(missing_ok=True)
    shutil.copy(copy, b.store)
    d = start(b, 'a second upgrade')
    hit = d.log('kept the existing pre-upgrade store backup', 1)
    check('an existing v50 backup is kept and not replaced', bool(hit) and sha(copy) == one_sum and copy.stat().st_mtime == when, f'schema {version(b.store)}, {b.files()}')
    d.stop()
    for days, stays in ((13, True), (15, False)):
        os.utime(copy, (time.time() - days * 86400,) * 2)
        d = start(b, f'backup of {days} days')
        time.sleep(5)
        check(f'a daemon start {"keeps a backup of 13 days" if stays else "removes a backup of 15 days"}', copy.exists() == stays, b.files())
        d.stop()
    b.use('up')
    d = start(b, 'clean up')
    cmd(b, 'gortex store cleanup-backup', lambda r: r.rc == 0 and not copy.exists())
    cmd(b, 'gortex store cleanup-backup', lambda r: r.rc == 0)
    d.stop()
    b.use('up')
    cmd(b, f'gortex store cleanup-backup --backend-path {b.store}', lambda r: r.rc == 0 and not copy.exists())


def going_back(b, trees):
    old = (go_links(b.snap('old')), len(edges(b.snap('old'))))
    b.use('up')
    b.install(OLD)
    before = sums(b)
    r = cmd(b, 'gortex daemon start', lambda r: r.rc and 'v52' in r.out + r.err and 'v50' in r.out + r.err, timeout=60)
    refused_in_background(b, 'stored v52, supported v50', or_log=True)   # v0.64.14 names only the log file
    say('log:', (b.cache / 'daemon.log').read_text(errors='replace')[-700:] if (b.cache / 'daemon.log').exists() else 'none')
    check('v0.64.14 names both versions as "stored v52, supported v50"', 'stored v52, supported v50' in r.out + r.err + ''.join(f.read_text(errors='replace') for f in b.cache.glob('daemon*.log')), '')
    check('v0.64.14 leaves the upgraded store unchanged', sums(b) == before, f'{before} {sums(b)}')
    b.install(NEW)
    d = start(b, 'before going back')
    block = ('gortex daemon stop\ncd ~/.gortex/store            # or the directory of your --backend-path\nrm -f store.sqlite store.sqlite-wal store.sqlite-shm\nmv store.sqlite.v50.backup store.sqlite')
    cmd(b, block, lambda r: r.rc == 0 and version(b.store) == 50)
    d.stop()
    b.install(OLD)
    back, text, p = foreground(b, 'gortex daemon start', 25)
    check('gortex daemon start without --detach keeps the terminal', not back, f'came back: {back}\n{text[:300]}')
    b.sh('gortex daemon stop', timeout=120)
    try:
        p.wait(30)
    except subprocess.TimeoutExpired:
        p.kill()
    back, text, p = foreground(b, 'gortex daemon start --detach', 60)
    check('gortex daemon start --detach gives the terminal back', back, text[:300])
    cmd(b, 'gortex daemon status', lambda r: r.rc == 0 and '0.64.14' in r.out, width=500)
    b.sh('gortex daemon stop', timeout=120)
    d = start(b, 'v0.64.14 again', trees=trees)
    say('v0.64.14 again:', json.dumps(d.ready))
    d.stop()
    now = (go_links(b.store), len(edges(b.store)))
    check('after going back, v0.64.14 has the same links as before', now == old, f'links from the compiler check and all links: before {old}, now {now}')
    b.use('up')
    b.install(OLD)
    cmd(b, FRESH, lambda r: r.rc == 0)
    d = start(b, 'v0.64.14, new index')
    say('v0.64.14, new index:', json.dumps(d.ready))
    d.stop()
    check('without a backup, v0.64.14 builds a new index', version(b.store) == 50 and go_links(b.store) > .9 * old[0], f'links from the compiler check {go_links(b.store)}, before {old[0]}')


def interrupted(b, trees):
    seen = Counter()
    for i in range(16):
        b.use('old')
        b.install(NEW)
        p = subprocess.Popen(['gortex', 'daemon', 'start'], cwd=b.repos, env=b.env(), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(.1 + i * .12)
        p.kill()
        p.wait()
        files = [f for f in b.files() if 'backup' in f]
        v, sound = version_of_copy(b)
        seen[f'version {v}, check {sound}, {"with " + ", ".join(files) if files else "no backup file"}'] += 1
        if v == 50 and files:
            b.keep('cut')
    check('a store whose upgrade was cut short is still at version 50', all(re.match('version (50|52), check ok', k) for k in seen), dict(seen), 900)
    if (b.snaps / 'cut').exists():
        b.use('cut')
        d = start(b, 'after the crash', trees=trees)
        d.log('backed up the store|kept the existing|schema migration complete', 4)
        check('the next start runs the upgrade again', version(b.store) == 52 and 'ready_at' in d.ready, f'{d.ready} {b.files()}')
        d.stop()


def uncommitted(b, trees):
    """does a change in the main checkout make the first start more expensive?"""
    z = b.path('zap')
    for name, dirty in (('clean main checkout', False), ('changed main checkout', True)):
        b.use('old')
        b.install(NEW)
        if dirty:
            with open(z / 'field.go', 'a') as f:
                f.write('\n// not committed\n')
            (z / 'extra.go').write_text('package zap\n')
        d = start(b, name, trees=trees)
        say(name, json.dumps(d.ready), json.dumps({k: v for k, v in d.timeline().items() if k in ('queryable_at', 'start_work_done_at')}))
        d.log('base (published|cop|build|pars|start)|committed base|copied from the', 6)
        d.stop()
    b.git(z, 'checkout', '-q', '-f', 'HEAD')
    (z / 'extra.go').unlink()


def default_branch(b, trees):
    b.use('up')
    for name, tree_too, cloned in (('pair', True, True), ('solo', False, True), ('unknown', True, False)):
        r = b.path(name)
        r.mkdir()
        b.git(r, 'init', '-q', '-b', 'main')
        (r / 'go.mod').write_text(f'module example.com/{name}\n\ngo 1.22\n')
        (r / 'a.go').write_text(f'package {name}\n\nfunc Hello() string {{ return "a" }}\n')
        b.git(r, 'add', '-A')
        b.git(r, 'commit', '-qm', 'first')
        if cloned:   # what `git clone` leaves behind
            b.git(r, 'update-ref', 'refs/remotes/origin/main', 'main')
            b.git(r, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
        b.git(r, 'checkout', '-q', '-b', 'topic')
        if tree_too:
            b.git(r, 'worktree', 'add', '-q', str(b.path(name + '-main')), 'main')
    d = start(b, 'default branch', trees=trees)
    r = cmd(b, f'gortex track {b.path("solo")}')
    check('gortex track: no warning for a repository with a single checkout', 'default branch' not in r.out + r.err)
    r = cmd(b, f'gortex track {b.path("pair")}')
    check('gortex track warns that the primary checkout is not on the default branch', 'not the default branch' in r.out + r.err, short(r, 500))
    r = cmd(b, f'gortex track {b.path("unknown")}')
    check('no warning if the repository has no origin/HEAD', 'default branch' not in r.out + r.err, short(r, 300))
    z = b.path('zap')
    head = z / '.git/refs/remotes/origin/HEAD'
    b.git(z, 'remote', 'set-head', 'origin', '--delete')
    cmd(b, 'git remote set-head origin --auto', lambda r: r.rc == 0 and head.read_text().strip() == 'ref: refs/remotes/origin/master', cwd=z)
    b.call('search_symbols', {'query': 'Hello'}, b.path('pair-main'))
    time.sleep(8)
    r = cmd(b, 'gortex repos families', width=2500)
    warn = [l.strip() for l in r.out.splitlines() if 'warning' in l]
    check('gortex repos families warns and names the command', any('gortex repos set-primary' in l and 'pair' in l for l in warn), '\n'.join(warn), 1200)
    check('gortex repos families: no warning for a single checkout', not any('solo' in l for l in warn))
    found = [m for l in warn if 'pair' in l for m in re.findall(r'gortex repos set-primary [^`\s;]+', l)]
    line = found[0] if found else f'gortex repos set-primary {b.path("pair-main")}'
    first = [m for l in warn if 'pair' in l for m in re.findall(r'track (\S+) and then run', l)]
    if first:
        r = b.sh(line)
        say('set-primary before the other checkout is tracked:', short(r, 300))
        cmd(b, f'gortex track {first[0]}', lambda r: r.rc == 0)
        r = b.sh('gortex repos families')
        say('the warning now:', [l.strip() for l in r.out.splitlines() if 'warning' in l])
        r = b.sh(line)
        if not check('the two commands of the warning work, in its order', r.rc == 0, short(r, 300)):
            cmd(b, f'gortex track --as-worktree {first[0]}', lambda r: r.rc == 0, timeout=300)
            d.settle('after track --as-worktree', limit=200, hold=5)
            say('the warning now:', [l.strip() for l in b.sh('gortex repos families').out.splitlines() if 'warning' in l])
    cmd(b, line, lambda r: r.rc == 0 and 'preview' in r.out)
    cmd(b, line + ' --confirm', lambda r: r.rc == 0 and 'primary set' in r.out, timeout=300)
    r = b.sh('gortex repos families')
    check('after --confirm the warning is gone', not any('warning' in l and 'pair' in l for l in r.out.splitlines()), r.out, 900)
    d.stop()


def fresh_index(b, trees):
    b.use('old')
    b.install(OLD)
    d = start(b, 'before the fresh index', settle=False)
    block = 'gortex daemon stop\ncd ~/.gortex/store            # or the directory of your --backend-path\nrm -f store.sqlite store.sqlite-wal store.sqlite-shm'
    cmd(b, block, lambda r: r.rc == 0 and not b.store.exists())
    d.stop()
    b.install(NEW)
    d = start(b, 'fresh index', trees=trees)
    say('fresh index:', json.dumps(d.ready))
    r = b.sh('gortex repos')
    check('tracked repositories stay', 'zap' in r.out and 'template' in r.out, r.out, 500)
    for tool, word in (('query_notes', 'UPCHECK-NOTE'), ('query_memories', 'UPCHECK-MEMORY')):
        r = b.call(tool, {'tag': 'upgrade-check', 'limit': 20, **({'session_id': 'all'} if 'notes' in tool else {})}, b.path('zap'))
        check(f'{tool[6:]} stay', word in r.out, short(r, 260))
    z = b.path('zap')
    prof = b.d / 'tmp/cover.out'
    b.sh(f'go test -coverprofile={prof} ./buffer ./internal/... > /dev/null 2>&1', cwd=z, timeout=300)
    cmd(b, f'gortex enrich all {z}', lambda r: r.rc == 0, timeout=300)
    if prof.exists():
        cmd(b, f'gortex enrich all {z} --coverage {prof}', lambda r: r.rc == 0, timeout=300)
    d.stop()
    b.keep('fresh')


def settings(b, trees):
    b.use('fresh')
    conf = b.home / '.gortex/config.yaml'
    text = conf.read_text()
    say('settings file has the keys', re.findall(r'^(\w+):', text, re.M))
    conf.write_text(text + '\nllm:\n  provider: uberllm\n')
    d = start(b, 'uberllm without a provider', UBERLLM_API_KEY='dummy')
    hit = d.log('uberllm|martllm', 4, 700)
    check('llm.provider: uberllm gives an error that names martllm and the guide', any('martllm' in json.dumps(j) and 'upgrade' in json.dumps(j) for _, _, j in hit), '')
    r = b.call('ask', {'question': 'what is a sugared logger?'}, b.path('zap'), timeout=60)
    say('ask:', short(r, 400))
    d.stop()
    cmd(b, 'gortex provider add uberllm --preset martllm --api-key-env UBERLLM_API_KEY', lambda r: r.rc == 0)
    cmd(b, 'gortex provider show uberllm', lambda r: r.rc == 0 and 'UBERLLM_API_KEY' in r.out)
    d = start(b, 'uberllm with a provider', UBERLLM_API_KEY='dummy')
    hit = d.log('uberllm|martllm|llm', 6, 500)
    check('after that, llm.provider: uberllm works', not any(j.get('level') in ('warn', 'error') and 'uberllm' in json.dumps(j) for _, _, j in hit), '')
    d.stop()
    conf.write_text(text)
    d = start(b, 'no download')
    b.call('search_symbols', {'query': 'how are fields encoded as json', 'assist': 'off'}, b.path('zap'))
    time.sleep(20)
    check('the ranking model is not downloaded by default', not [f for f in big(b) if not f.startswith('.gortex/store') and 'log' not in f], json.dumps(big(b)))
    d.stop()
    conf.write_text(text + '\nsearch:\n  rerank_embedder: true\n')
    d = start(b, 'download allowed')
    b.call('search_symbols', {'query': 'how are fields encoded as json', 'assist': 'off'}, b.path('zap'))
    time.sleep(45)
    d.log('embed|rerank|potion|download', 6)
    check('search.rerank_embedder: true downloads the model', bool([f for f in big(b) if not f.startswith('.gortex/store') and 'log' not in f]), json.dumps(big(b)))
    d.stop()
    conf.write_text(text)


def tools(b, trees):
    b.use('fresh')
    z = b.path('zap')
    d = start(b, 'tools', trees=trees)
    json_like = lambda t: t.lstrip().startswith('{')
    m = Mcp(b, 'claude-code', z, away=True)
    bad, t = m.tool('read', {'operation': 'file', 'target': {'file': 'zapcore/json_encoder.go'}})
    check('a session stays in the project it was started for, also if the program that starts it runs in another folder', not bad and 'package zapcore' in t, t[:300])
    m.close()
    m = Mcp(b, 'claude-code', z).prove('package zapcore', 'read', {'operation': 'file', 'target': {'file': 'zapcore/json_encoder.go'}})
    for title, name, a in (('read with operation:"file"', 'read', {'operation': 'file', 'target': {'file': 'zapcore/json_encoder.go'}}), ('search with operation:"text"', 'search', {'operation': 'text', 'query': 'func '})):
        bad, t = m.tool(name, a)
        check(f'a coding agent gets plain text from {title}', not bad and not json_like(t), f'{len(t.encode())} bytes: {t[:260]}')
        bad, t = m.tool(name, {**a, 'output': {'format': 'json'}})
        check(f'output: {{format: "json"}} gives JSON, {title}', not bad and json_like(t), f'{len(t.encode())} bytes: {t[:160]}')
    a = {'operation': 'text', 'query': 'e'}
    bad, t = m.tool('search', {**a, 'options': {'limit': 5000}})
    bad2, t2 = m.tool('search', {**a, 'options': {'limit': 5000}, 'output': {'max_bytes': 0}})
    check('long text replies are cut at 40,000 bytes; output: {max_bytes: 0} takes the limit away', len(t.encode()) <= 41000 and len(t2.encode()) > len(t.encode()), f'{len(t.encode())} and {len(t2.encode())} bytes; end of the first: {t[-200:]}\nend of the second: {t2[-120:]}')
    m.send({'jsonrpc': '2.0', 'id': None, 'method': 'ping'})
    x = m.wait(lambda q: 'error' in q and q.get('id') is None, 15)
    check('a request with "id": null gets the error -32600', (x.get('error') or {}).get('code') == -32600, json.dumps(x)[:300])
    m.close()

    m = Mcp(b, 'upgrade-test', z).prove('package zapcore', 'read', {'operation': 'file', 'target': {'file': 'zapcore/json_encoder.go'}})
    bad, t = m.tool('read', {'operation': 'file', 'target': {'file': 'zapcore/json_encoder.go'}})
    check('an unknown client still gets JSON', not bad and json_like(t), t[:160])
    bad, t = m.tool('read', {'operation': 'file', 'target': {'file': 'zapcore/json_encoder.go'}, 'output': {'format': 'text'}})
    check('output: {format: "text"} gives text in any client', not bad and not json_like(t), t[:160])

    def look(title, name, a, good, n=420):
        bad, t = m.tool(name, a)
        t = re.sub(r'\s+', ' ', t)
        check(title, bool(good(bad, t)), t[:n])
    fid = 'zap/zapcore/encoder.go::ISO8601TimeEncoder'
    look('find_usages counts hidden weak matches', 'find_usages', {'id': 'zap/logger.go::Logger.Check'}, lambda bad, t: not bad and ('suppressed' in t or 'name_only' in t))
    look('min_tier:"text_matched" is accepted', 'find_usages', {'id': fid, 'min_tier': 'text_matched'}, lambda bad, t: not bad)
    look('min_tier:"ast_resolved" is accepted', 'get_callers', {'id': fid, 'min_tier': 'ast_resolved'}, lambda bad, t: not bad)
    look('an unknown symbol is reported as symbol_not_found', 'find_usages', {'id': 'zap/logger.go::NoSuchThing'}, lambda bad, t: 'symbol_not_found' in t)
    look('a unique bare name is found', 'find_usages', {'id': 'ISO8601TimeEncoder'}, lambda bad, t: not bad and 'symbol_not_found' not in t and 'zap/' in t)
    look('several candidates are listed', 'get_dependents', {'id': 'Write'}, lambda bad, t: 'candidates' in t)
    look('explain_change_impact lists unknown ids', 'explain_change_impact', {'ids': 'zap/logger.go::NoSuchThing'}, lambda bad, t: 'unresolved_ids' in t)
    look('search refuses a field it does not know', 'search', {'operation': 'text', 'query': 'Sugar', 'file_pattern': '*.go'}, lambda bad, t: 'invalid_argument' in t and 'file_pattern' in t)
    (z / 'untracked_upcheck.go').write_text('package zap\n')
    look('change.detect says how complete it is and includes untracked files', 'change', {'operation': 'detect', 'source': {'scope': 'all'}}, lambda bad, t: all(w in t for w in ('complete', 'counts', 'timings_ms', 'untracked_upcheck')), 700)
    (z / 'untracked_upcheck.go').unlink()
    look('change.impact for a file that does not exist: absent, UNKNOWN, incomplete', 'change', {'operation': 'impact', 'target': {'file': 'not_there.go'}}, lambda bad, t: 'absent' in t and 'UNKNOWN' in t)
    look('batch edits that add parse errors are refused', 'edit', {'operation': 'batch', 'changes': [{'op': 'edit_file', 'path': 'level.go', 'old_string': 'package zap\n', 'new_string': 'package zap\n\nfunc broken( {\n'}]}, lambda bad, t: 'parse' in t and 'broken' not in (z / 'level.go').read_text())
    look('review diff_context compares with base_ref alone', 'review', {'operation': 'diff_context', 'options': {'base_ref': 'HEAD~1'}}, lambda bad, t: not bad)
    look('diff_context: base_ref together with the scope staged is an error', 'review', {'operation': 'diff_context', 'options': {'base_ref': 'HEAD~1'}, 'source': {'scope': 'staged'}}, lambda bad, t: bad or 'invalid' in t)
    look('workspace repos answers', 'workspace', {'operation': 'repos'}, lambda bad, t: not bad and 'zap' in t)
    look('search text says what it searched', 'search', {'operation': 'text', 'query': 'zzz-nothing-like-this'}, lambda bad, t: 'coverage' in t)
    look('verify_change does not guess', 'verify_change', {'changes': json.dumps([{'symbol_id': 'zap/logger.go::NoSuchThing', 'new_signature': 'func NoSuchThing()'}])}, lambda bad, t: bool(re.search(r'"clean":\s*false', t)) and 'NoSuchThing' in t)
    m.close()

    for what in ('dependents', 'deps', 'usages'):
        cmd(b, f'gortex query {what} zap/logger.go::NoSuchThing', lambda r: r.rc != 0, cwd=z, width=300)
    conf = b.home / '.gortex/config.yaml'
    text = conf.read_text()
    more = re.sub(r'(?m)^repos:\n(\s*)- ', lambda m: f'repos:\n{m[1]}- path: {b.d}/missing\n{m[1]}  name: missing\n{m[1]}- ', text, count=1)   # with the indentation of the file
    if more == text:
        say('NOTE: no entry in the configuration, the next check says nothing')
    conf.write_text(more)
    cmd(b, 'gortex daemon reload', lambda r: r.rc == 0 and 'reload applied but needs attention' in r.err, timeout=120)
    conf.write_text(text)
    cmd(b, 'gortex daemon reload', lambda r: r.rc == 0, timeout=120)
    cmd(b, f'gortex repos forget {b.path("template")}/backend', lambda r: r.rc != 0 and 'does not track' not in r.err, cwd=z)
    if cmd(b, f'gortex repos forget {b.path("template")}', lambda r: r.rc == 0).rc:   # asked in a folder that is not tracked
        cmd(b, f'gortex repos forget {b.path("template")}', lambda r: r.rc == 0, cwd=z)
    d.stop()


def agents(b, trees):
    b.use('fresh')
    z = b.path('zap')
    (b.home / '.claude').mkdir(exist_ok=True)
    start(b, 'agents')
    cmd(b, 'gortex install --yes', lambda r: r.rc == 0, width=900, timeout=240)
    cmd(b, 'gortex init --yes --no-skills', lambda r: r.rc == 0, cwd=z, width=900, timeout=300)
    s = {str(f).replace(str(b.d), '..'): len(re.findall('"Stop"', f.read_text(errors='replace'))) for f in [*b.home.glob('.claude/settings*.json'), *z.glob('.claude/settings*.json')]}
    say('settings files with a Stop hook:', s)
    r = cmd(b, 'gortex doctor', lambda r: r.rc == 0, cwd=z, width=1500, timeout=240)
    both = sum(1 for v in s.values() if v) > 1
    check('two Stop hooks: gortex doctor warns', bool(re.search(r'stop', r.out + r.err, re.I)) if both else None, '\n'.join(l for l in (r.out + r.err).splitlines() if re.search('stop', l, re.I)))
    if both:
        for line, cwd in (('gortex init --yes --no-skills', z), ('gortex install --yes', z)):
            r = b.sh(line, cwd=cwd, timeout=300)
            check(f'two Stop hooks: {line.split(" --")[0]} warns', bool(re.search(r'stop hook|Stop', r.out + r.err)), '\n'.join(l for l in (r.out + r.err).splitlines() if 'Stop' in l or 'stop' in l))
    b.git(z, 'clean', '-fdq')
    b.git(z, 'checkout', '-q', '-f', 'HEAD')
    b.sh('gortex daemon stop')


def service(b, trees):
    """a systemd service that starts v0.64.14 from another place than the new version"""
    uid = os.getuid()
    subprocess.run(['sudo', 'loginctl', 'enable-linger', str(uid)], check=False)
    time.sleep(3)
    real = P(os.environ['HOME'])
    e = {'HOME': real, 'XDG_RUNTIME_DIR': f'/run/user/{uid}', 'DBUS_SESSION_BUS_ADDRESS': f'unix:path=/run/user/{uid}/bus'}
    a, z = W / 'place-a', W / 'place-b'
    for p, v in ((a, OLD), (z, NEW)):
        p.mkdir(exist_ok=True)
        shutil.copy2(BIN / v / 'gortex', p / 'gortex')
    at = lambda p, line, **k: b.sh(line, PATH=f'{p}:{GOBIN}:{SYSPATH}', **e, **k)
    r = at(a, 'systemctl --user is-system-running')
    say('systemd for the user:', short(r))
    if 'Failed to connect' in r.err:
        check('service commands', None, 'no systemd session on this machine, not tested')
        return
    r = at(a, 'gortex daemon install-service', timeout=120)
    check('service: v0.64.14 is installed as a service', r.rc == 0, text_of(r))
    for i in range(30):
        s = at(a, 'gortex daemon status')
        if '0.64.14' in s.out:
            break
        time.sleep(1)
    say(f'the service answered after {i} s:', short(s, 200))
    if s.rc:
        say(short(at(a, 'systemctl --user status com.zzet.gortex --no-pager; journalctl --user -u com.zzet.gortex -n 15 --no-pager'), 1800))
        say('started by hand:', short(at(a, 'systemctl --user start com.zzet.gortex; sleep 5; gortex daemon status'), 300))
    say(short(at(a, f'gortex track {b.path("template")}', timeout=200)))
    m = Mcp(b, 'claude-code', b.path('template'), **e, PATH=f'{z}:{GOBIN}:{SYSPATH}')
    time.sleep(5)
    err = m.close()
    status = at(z, 'gortex daemon status')
    check('service: the new client leaves the old service running and names both paths', '0.64.14' in status.out and str(a) in err and str(z) in err, f'[client stderr] {err[:900]}\n[status] {status.out[:300]}')
    unit = real / '.config/systemd/user/com.zzet.gortex.service'
    say('unit:', [l for l in unit.read_text().splitlines() if l.startswith('ExecStart')])
    r = at(z, 'systemctl --user restart com.zzet.gortex')
    time.sleep(4)
    s = at(z, 'gortex daemon status')
    check('service: a plain restart starts the old binary again', '0.64.14' in s.out, s.out[:200])
    unit.write_text(unit.read_text().replace(str(a / 'gortex'), str(z / 'gortex')))
    for line in ('systemctl --user restart com.zzet.gortex', 'gortex daemon restart'):
        r = at(z, line, timeout=120)
        time.sleep(4)
        s = at(z, 'gortex daemon status')
        check(f'service: the file is changed, but {line} without daemon-reload still starts the old binary', '0.64.14' in s.out, f'{short(r)}\n{s.out[:200]}')
    r = at(z, 'systemctl --user daemon-reload')
    r2 = at(z, 'systemctl --user restart com.zzet.gortex', timeout=120)
    time.sleep(8)
    s = at(z, 'gortex daemon status')
    check('service: systemctl --user daemon-reload, then systemctl --user restart com.zzet.gortex starts the new version', r.rc == 0 and r2.rc == 0 and '0.64.15' in s.out, f'{short(r)} | {short(r2)}\n{s.out[:300]}')
    say(short(at(z, 'gortex daemon uninstall-service', timeout=120)))
    # does install-service with the new binary replace a service that runs the old one?
    say('the old service again:', short(at(a, 'gortex daemon install-service', timeout=120)))
    time.sleep(5)
    s = at(a, 'gortex daemon status')
    r = at(z, 'gortex daemon install-service', timeout=120)
    time.sleep(8)
    s2 = at(z, 'gortex daemon status')
    check('service: on Linux, gortex daemon install-service with the new binary replaces the old service', r.rc == 0 and '0.64.15' in s2.out, f'before: {s.out[:120]}\n{short(r, 500)}\nafter: {s2.out[:200]}')
    say(short(at(z, 'gortex daemon uninstall-service', timeout=120)))


def case6():
    b = Box('c6', ['zap', 'template'])
    trees = [tree(b, 'zap-a', True), tree(b, 'zap-b', False)]
    setup(b, trees)
    broken = []
    for part in (disk_space, the_backup, going_back, interrupted, uncommitted, default_branch, fresh_index, settings, tools, agents, service):
        if left() < 240:
            broken.append(part.__name__ + ' (no time left)')
            continue
        print(f'\n######## guide: {part.__name__}', flush=True)
        try:
            part(b, trees)
        except Exception as e:
            broken.append(part.__name__)
            print(f'      this part stopped: {e!r}\n' + ''.join(traceback.format_tb(e.__traceback__)[-3:]), flush=True)
            quit_all()
            subprocess.run(['sudo', 'umount', '-l', str(b.store.parent)], stderr=subprocess.DEVNULL)
    bad = [n for n, g in CHECKS if g is False]
    ok = sum(1 for _, g in CHECKS if g)
    return f"{'OK' if not bad and not broken else 'FAIL'} | {len(CHECKS)} checks: {ok} as written, {len(bad)} not as written, {len(CHECKS) - ok - len(bad)} to look at | not as written: {bad} | parts that stopped early: {broken}"
END_OF_GUIDE

cat > $U/t/run.py <<'END_OF_RUN'
"""usage: run.py <case number> ...   prints RESULT for every case, also if it fails or the time is over"""
import signal, traceback
import cases, guide
from lib import *

ALL = {'1': cases.case1, '2': cases.case2, '3': cases.case3, '4': cases.case4, '5': cases.case5, '6': guide.case6, '7': cases.case7, '8': cases.case8, '9': cases.case9, '10': cases.case10, '11': cases.case11, '12': cases.case12, '13': cases.case13}
todo = sys.argv[1:]
done = set()


def give_up(why):
    for c in todo:
        if c not in done:
            done.add(c)
            print(f'RESULT case {c}: FAIL, {why}', flush=True)
    os._exit(1)


signal.signal(signal.SIGTERM, lambda *_: give_up('the machine stopped the test'))
signal.signal(signal.SIGINT, lambda *_: give_up('the machine stopped the test'))
threading.Thread(target=lambda: (time.sleep(max(1, left())), give_up('the time is over')), daemon=True).start()
print('PROCESSOR', (re.search(r'model name\s*:\s*(.*)', P('/proc/cpuinfo').read_text()) or ['', 'unknown'])[1], '|', os.cpu_count(), 'processors', flush=True)
for c in todo:
    print(f'\n================ case {c}: {ALL[c].__doc__ or guide.__doc__.splitlines()[0]}', flush=True)
    t = time.time()
    BAD.clear()
    try:
        text = ALL[c]()
    except Exception as e:
        text = f'FAIL, {type(e).__name__}: {str(e)[:500]}'
        print(''.join(traceback.format_exception(e))[-2500:], flush=True)
    if BAD:
        text = ('' if text.startswith('FAIL') else 'FAIL | ') + text + ' | red because: ' + '; '.join(BAD[:8])
    done.add(c)
    print(f'RESULT case {c}: {text} | took {time.time() - t:.0f} s', flush=True)
    quit_all()
    shutil.rmtree(W / f'c{c}', ignore_errors=True)
END_OF_RUN

step "test: case $CASES"
python3 $U/t/run.py $CASES 2>&1 | tee $U/out.txt
step "the warning about the primary checkout: the worktree on the default branch has its own graph"
mkdir -p $U/five
cat > $U/five/p.py <<'END_OF_FIVE'
"""runs the commands of the warning about the primary checkout exactly as they are printed; one PRINTED line per situation, and a RESULT line"""
import collections, json, os, pathlib, queue, re, shlex, shutil, sqlite3, subprocess, sys, threading, time

P = pathlib.Path
V = sys.argv[1]
W = P(os.environ['UPW'])
D = W / f'run-{V}'
HOME, REPO, TWIN = D / 'home', D / 'repos/demo', D / 'other/demo'
CONF, STORE, CACHE = HOME / '.gortex/config.yaml', HOME / '.gortex/store/store.sqlite', HOME / '.gortex/cache'
R = collections.namedtuple('R', 'rc out err s')
facts = {}


def say(*a):
    print(time.strftime('%T'), *a, flush=True)


def run(cmd, timeout=180, cwd=None, echo=True):
    env = {'HOME': str(HOME), 'USER': 'user', 'LOGNAME': 'user', 'LANG': 'C.UTF-8', 'SHELL': '/bin/bash', 'TERM': 'dumb', 'TMPDIR': str(D / 'tmp'), 'GOTOOLCHAIN': 'local',
           'PATH': ':'.join([str(W / 'bin' / V), os.environ['UP_GOBIN'], '/usr/local/bin:/usr/bin:/bin'])}
    t = time.time()
    with open(D / 'o', 'wb') as o, open(D / 'e', 'wb') as e:   # files: a daemon left behind must not keep this waiting
        p = subprocess.Popen(['bash', '-c', cmd], cwd=cwd or REPO, env=env, stdin=subprocess.DEVNULL, stdout=o, stderr=e)
        try:
            rc = p.wait(timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
            rc = -9
    r = R(rc, (D / 'o').read_text(errors='replace'), (D / 'e').read_text(errors='replace'), round(time.time() - t, 2))
    if echo:
        print(f'\n$ {cmd.replace(str(D), "..")}\n' + '\n'.join('    ' + l for l in (r.out + r.err).replace(str(D), '..').rstrip().split('\n')[:25]) + f'\n    [exit code {r.rc}, {r.s} s]', flush=True)
    return r


def track(path):
    """right after a start the daemon can refuse this: again until it is accepted"""
    said = collections.Counter()
    for i in range(1, 121):
        r = run(f'gortex track {shlex.quote(str(path))}', echo=False)
        if r.rc != 75:
            break
        said[r.err.strip()[:300]] += 1
        time.sleep(1)
    for text, n in said.items():
        say(f'gortex track was refused {n} times with exit code 75: {text}'.replace(str(D), '..'))
    say(f'gortex track: exit code {r.rc} after {i} tries:', (r.out + r.err).replace(str(D), '..').strip()[:500])
    return r


def status():
    try:
        return json.loads(run('gortex daemon status --format json', echo=False).out)
    except ValueError:
        return {}


def settle(limit=240, hold=6):
    t0, okay = time.time(), None
    while time.time() - t0 < limit:
        s = status()
        repos = run('gortex repos --json', echo=False)
        if s.get('ready') and s.get('enrichment_complete') and not (s.get('enrichment') or {}).get('running') and repos.rc == 0 and '"work_outstanding"' not in repos.out:
            okay = okay or time.time()
            if time.time() - okay >= hold:
                return round(okay - t0, 1)
        else:
            okay = None
        time.sleep(1)
    say('NOT READY in', limit, 's:', {k: s.get(k) for k in ('ready', 'enrichment_complete', 'warmup_phase', 'warmup_incomplete_reason')}, repos.out[:300])


def reads(root):
    """the time of the last read of each source file; the disk is mounted so that every read counts"""
    return {f.name: f.stat().st_atime_ns for f in sorted(root.glob('*')) if f.is_file()}


def stored():
    c = sqlite3.connect(f'{STORE.resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    try:
        main = 'WHERE view_gen = 0' if 'view_gen' in [r[1] for r in c.execute('PRAGMA table_xinfo(nodes)')] else ''
        return {p or '-': f'{files} files, {n} nodes' for p, files, n in c.execute(f"SELECT repo_prefix, sum(kind = 'file'), count(*) FROM nodes {main} GROUP BY 1 HAVING sum(kind = 'file') > 0")}
    finally:
        c.close()


def find(symbol, root):
    r = run(f"gortex call search_symbols --json '{json.dumps({'query': symbol})}' --format json --index {shlex.quote(str(root))} --quiet", cwd=root, echo=False)
    ids = sorted(set(re.findall(rf'"([^"\s]+::{symbol})"', r.out)))
    return ids or f'nothing (exit code {r.rc}) {(r.err or r.out).strip()[:200]}'


def log_since(t):
    out = collections.Counter()
    for f in CACHE.glob('daemon*.log*'):
        for l in f.read_text(errors='replace').splitlines():
            try:
                j = json.loads(l)
            except ValueError:
                continue
            m = j.get('msg', '')
            if float(j.get('ts') or 0) >= t and re.search(r'priorMtimes|persisted file mtimes|reconciled repo|purged orphaned|collision|reload|rebind|track failed|startup track', m):
                out[m + ' ' + json.dumps({k: v for k, v in j.items() if k in ('prefix', 'count', 'route', 'stale_files_reindexed', 'looked_up_prefix', 'store_repo_prefixes', 'owner', 'action', 'files')})] += 1
    return out


def look(step, key, root=REPO, before=None, since=None, symbol='Alpha07'):
    names = [f"{x.get('name') or '-'} (prefix {x.get('prefix')})" for x in status().get('tracked_repos') or [] if x.get('path') and P(x['path']).resolve() == root.resolve()]
    table = json.loads(run('gortex repos --json', echo=False).out or '[]')
    table = table if isinstance(table, list) else table.get('repos') or table.get('repositories') or []
    listed = [x.get('name') for x in table if x.get('path') and P(x['path']).resolve() == root.resolve()]
    now = reads(root)
    n = sum(now[k] != before.get(k) for k in now) if before else None
    ids = find(symbol, root)
    facts[key] = (listed, n, ids)
    print(f'\nNAME {V} | {step}\n     gortex repos: {listed} | daemon status: {names}\n     symbol id: {ids}\n     source files read: {"-" if n is None else f"{n} of {len(now)}"}\n     in the store: {stored()}', flush=True)
    for l, k in log_since(since).items() if since else ():
        print(f'     log: {l.replace(str(D), "..")[:330]}' + (f'  ({k} times)' if k > 1 else ''))
    run('gortex repos')


def set_name(path, name):
    """write name: into the entry of this path, as a person would do it in an editor"""
    lines = CONF.read_text().split('\n')
    i = next(i for i, l in enumerate(lines) if re.search(r'path: ' + re.escape(str(path)) + r'\s*$', l))
    a = i
    while not re.match(r'\s*- ', lines[a]):
        a -= 1
    pad = re.match(r'\s*', lines[a])[0]
    z = a + 1
    while z < len(lines) and lines[z].startswith(pad + '  '):
        z += 1
    old = [j for j in range(a, z) if re.match(r'\s*(- )?name: ', lines[j])]
    if old:
        lines[old[0]] = re.sub(r'name: .*', f'name: {name}', lines[old[0]])
    else:
        lines.insert(i + 1, f'{pad}  name: {name}')
    CONF.write_text('\n'.join(lines))
    show_conf()


def show_conf():
    print('\n~/.gortex/config.yaml:\n' + '\n'.join('    ' + l for l in CONF.read_text().replace(str(D), '..').rstrip().split('\n')[:20]), flush=True)


def make(root, word):
    root.mkdir(parents=True)
    (root / 'go.mod').write_text('module example.com/demo\n\ngo 1.22\n')
    for i in range(20):
        (root / f'f{i:02}.go').write_text(f'package demo\n\n// {word}{i:02} calls the next one.\nfunc {word}{i:02}(n int) int {{\n\tif n == 0 {{\n\t\treturn {i}\n\t}}\n\treturn {word}{(i + 1) % 20:02}(n - 1)\n}}\n')
    for a in (['init', '-q', '-b', 'main'], ['add', '-A'], ['commit', '-qm', 'first']):
        subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *a], cwd=root, check=True)


def restart(command):
    settle()
    before, t = reads(REPO), time.time()
    r = run(command, timeout=300)
    took = settle()
    say(f'ready {took} s after the restart')
    return before, t, r


TREE = D / 'repos/demo-tree'
first = {}


class Mcp:
    """A small MCP client over `gortex mcp`. The program that starts it runs in the folder of the project, like an agent."""

    def __init__(self, cwd):
        env = {'HOME': str(HOME), 'USER': 'user', 'LANG': 'C.UTF-8', 'TERM': 'dumb', 'TMPDIR': str(D / 'tmp'), 'PATH': ':'.join([str(W / 'bin' / V), os.environ['UP_GOBIN'], '/usr/local/bin:/usr/bin:/bin'])}
        self.p = subprocess.Popen(['bash', '-c', 'gortex mcp; exit $?'], cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.q, self.n = queue.Queue(), 0
        threading.Thread(target=lambda: [self.q.put(l) for l in self.p.stdout], daemon=True).start()
        self.ask('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'claude-code', 'version': '1.0'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def send(self, o):
        self.p.stdin.write(json.dumps(o) + '\n')
        self.p.stdin.flush()

    def ask(self, method, params, timeout=60):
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
            if m.get('id') == self.n and ('result' in m or 'error' in m):
                return m
        return {'error': {'message': 'no answer in time'}}

    def tool(self, name, args):
        m = self.ask('tools/call', {'name': name, 'arguments': args})
        if 'error' in m:
            return False, json.dumps(m['error'])
        r = m['result']
        return not r.get('isError'), '\n'.join(c.get('text', '') for c in r.get('content', []) if c.get('type') == 'text') or json.dumps(r.get('structuredContent', r))

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()


def flat(s):
    return s.replace(str(D), '..').strip().replace('\n', ' ')[:260]


def battery(step, key, name):
    """the same questions at every step; a question that fails already at the first step says nothing later"""
    sym, out = f'{name}/f07.go::Alpha07', {}
    for root in (REPO, TREE):
        where = 'main checkout' if root == REPO else 'worktree'
        for tool, args, want in (
                ('search_symbols', {'query': 'Alpha07'}, 'Alpha07'), ('search_text', {'query': 'calls the next one'}, 'f07.go'), ('find_usages', {'id': sym}, 'Alpha06'), ('get_callers', {'id': sym}, 'Alpha06'),
                ('get_symbol_source', {'id': sym}, 'func Alpha07'), ('read_file', {'path': 'f07.go'}, 'func Alpha07'), ('get_editing_context', {'path': 'f07.go'}, 'Alpha07'), ('smart_context', {'task': 'change Alpha07'}, 'Alpha07')):
            r = run(f"gortex call {tool} --json '{json.dumps(args)}' --format json --index {root} --quiet", cwd=root, echo=False, timeout=60)
            out[f'command line, {where}: {tool}'] = (r.rc == 0 and want in r.out, flat(r.err or r.out))
        m = Mcp(root)
        for tool, args, want in (
                ('search', {'operation': 'symbols', 'query': 'Alpha07'}, 'Alpha07'), ('search', {'operation': 'text', 'query': 'calls the next one'}, 'f07.go'), ('read', {'operation': 'file', 'target': {'file': 'f07.go'}}, 'func Alpha07'),
                ('read', {'operation': 'source', 'target': {'symbol': sym}}, 'func Alpha07'), ('relations', {'operation': 'callers', 'target': {'symbol': sym}}, 'Alpha06'), ('explore', {'operation': 'task', 'task': 'change what Alpha07 returns'}, 'Alpha07'),
                ('change', {'operation': 'detect', 'source': {'scope': 'all'}}, ''), ('change', {'operation': 'impact', 'target': {'symbol': sym}}, 'Alpha06')):
            ok, text = m.tool(tool, args)
            out[f'agent session, {where}: {tool} {args["operation"]}'] = (ok and want in text, flat(text))
        for i, (ok, text) in enumerate([m.tool('edit', {'operation': 'file', 'target': {'file': 'f03.go'}, 'old_string': 'calls the next one', 'new_string': 'calls the next one'[:-1] + 'e!'}),
                                        m.tool('edit', {'operation': 'file', 'target': {'file': 'f03.go'}, 'old_string': 'calls the next one!', 'new_string': 'calls the next one'})]):
            out[f'agent session, {where}: edit file {i + 1}'] = (ok, flat(text))
        m.close()
        subprocess.run(['git', 'checkout', '-q', '--', 'f03.go'], cwd=root)
    for k, v in out.items():
        first.setdefault(k, v)
    usable = [k for k in out if first[k][0]]
    bad = [k for k in usable if not out[k][0]]
    facts[key] = (len(usable) - len(bad), len(usable), bad)
    print(f'\nBATTERY {V} | {step}: {len(usable) - len(bad)} of {len(usable)} questions answered')
    for k in bad:
        print(f'     FAILS {k}: {out[k][1]}')
    if out == {k: first[k] for k in out}:
        for k in out:
            if not out[k][0]:
                print(f'     (not usable, fails from the beginning) {k}: {out[k][1]}')
    c = sqlite3.connect(f'{STORE.resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    for g in c.execute('SELECT graph_id, repo_prefix, is_primary_base, state FROM dedicated_graphs'):
        print('     catalog: graph, name, primary, state =', g)
    print('     in the store:', stored(), flush=True)
    c.close()
    recall(step, name)


def recall(step, name):
    """is the note found, is the memory found, and are they still in their file?"""
    m = Mcp(REPO)
    sym, out = f'{name}/f07.go::Alpha07', {}
    for key, tool, args, want in (
            ('note, agent session', 'recall', {'operation': 'notes', 'arguments': {'session_id': 'all'}}, 'remember-note'), ('note asked by symbol', 'recall', {'operation': 'notes', 'arguments': {'session_id': 'all', 'symbol_id': sym}}, 'remember-note'),
            ('memory, agent session', 'recall', {'operation': 'memories'}, 'remember-memory'), ('memory asked by symbol', 'recall', {'operation': 'memories', 'arguments': {'symbol_id': sym}}, 'remember-memory'),
            ('memory offered for the symbol', 'recall', {'operation': 'surface', 'arguments': {'symbol_ids': sym, 'task': 'change Alpha07'}}, 'remember-memory')):
        ok, text = m.tool(tool, args)
        out[key] = 'found' if ok and want in text else 'NOT found' if ok else 'refused: ' + flat(text)[:150]
    m.close()
    for key, tool, args, want in (('note, command line', 'query_notes', {'session_id': 'all'}, 'remember-note'), ('memory, command line', 'query_memories', {}, 'remember-memory')):
        r = run(f"gortex call {tool} --json '{json.dumps(args)}' --format json --index {REPO} --quiet", echo=False, timeout=60)
        out[key] = 'found' if r.rc == 0 and want in r.out else 'NOT found' if r.rc == 0 else 'refused: ' + flat(r.err)[:150]
    c = sqlite3.connect(f'{(HOME / ".gortex/sidecar.sqlite").resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    rows = {'note': c.execute("SELECT workspace_id, repo_prefix, auto_links FROM notes WHERE body LIKE 'remember-note%'").fetchall(), 'memory': c.execute("SELECT workspace_id, symbol_ids, auto_links FROM memories WHERE body LIKE 'remember-memory%'").fetchall()}
    c.close()
    lost = [k for k, v in out.items() if v != 'found']
    kept[step] = f'{len(out) - len(lost)} of {len(out)} found'
    print(f'RECALL {V} | {step}: {len(out) - len(lost)} of {len(out)} ways find them' + ''.join(f'\n     {k}: {out[k]}' for k in lost))
    for k, v in rows.items():
        print(f'     in the file: {k}: {v or "NOTHING"}', flush=True)


kept, waits = {}, []


def again(command):
    settle()
    r = run(command, timeout=300)
    print('     ready after', settle(), 's', flush=True)
    return r


def text_in_worktree(n):
    """after a plain restart: when does text search answer in the linked worktree, asked again and again from the start?"""
    settle()
    t0 = time.time()
    run('gortex daemon restart', timeout=300, echo=False)
    seen, ready, first_ok = [], None, None
    while time.time() - t0 < 180 and not (ready and first_ok):
        r = run(f"gortex call search_text --json '{json.dumps({'query': 'calls the next one'})}' --format json --index {TREE} --quiet", cwd=TREE, echo=False, timeout=60)
        word = 'answered' if r.rc == 0 and 'f07.go' in r.out else re.sub(r'[0-9a-f]{8}-[0-9a-f-]+', '<id>', flat(r.err or r.out))[:170]
        if not seen or seen[-1][1] != word:
            seen.append((round(time.time() - t0, 1), word))
        if word == 'answered':
            first_ok = first_ok or round(time.time() - t0, 1)
        if not ready and status().get('ready'):
            ready = round(time.time() - t0, 1)
        time.sleep(.2)
    waits.append((ready, first_ok))
    print(f'TEXT {V} | restart {n}: daemon ready after {ready} s, text search in the worktree answered after {first_ok} s; answers: {seen}', flush=True)


def late_question(n):
    """the same, but the first question comes 20 s after the daemon is ready"""
    settle()
    run('gortex daemon restart', timeout=300, echo=False)
    settle()
    time.sleep(20)
    t0, tries = time.time(), 0
    while time.time() - t0 < 120:
        tries += 1
        r = run(f"gortex call search_text --json '{json.dumps({'query': 'calls the next one'})}' --format json --index {TREE} --quiet", cwd=TREE, echo=False, timeout=60)
        if r.rc == 0 and 'f07.go' in r.out:
            break
        if tries == 1:
            print('     first answer:', flat(r.err or r.out)[:200])
        time.sleep(.2)
    print(f'TEXT {V} | nobody asks for 20 s, then: answered {time.time() - t0:.1f} s after the first question, {tries} tries', flush=True)


def set_line(path, key, value):
    """add or change one more line of the entry of this path"""
    lines = CONF.read_text().split('\n')
    i = next(i for i, l in enumerate(lines) if re.search(r'path: ' + re.escape(str(path)) + r'\s*$', l))
    a = i
    while not re.match(r'\s*- ', lines[a]):
        a -= 1
    pad = re.match(r'\s*', lines[a])[0] + '  '
    lines.insert(i + 1, f'{pad}{key}: {value}')
    CONF.write_text('\n'.join(lines))
    show_conf()


def track_as(path, name):
    for i in range(120):
        r = run(f'gortex track --name {name} {path}', echo=False)
        if not r.rc:
            break
        time.sleep(1)
    say(f'gortex track --name {name}: exit code {r.rc} after {i + 1} tries:', flat(r.out + r.err))
    settle()
    show_conf()
    return r.rc


def untrack(path):
    r = run(f'gortex untrack {path} --confirm', timeout=300)
    for _ in range(60):
        if not re.search(r'path: ' + re.escape(str(path)) + r'\s*$', CONF.read_text(), re.M):
            break
        time.sleep(1)
    return r


def second(step):
    """the skipped entry: is it there under its own name, and does the first one still answer?"""
    b, a = find('Beta07', TWIN), find('Alpha07', REPO)
    facts[step] = (b, a)
    print(f'\nSKIPPED {V} | {step}: second checkout {b} | first checkout {a}\n     in the store: {stored()}', flush=True)
    run('gortex repos')


def skipped():
    """a second checkout whose folder has the same name, written into the configuration by hand"""
    text = CONF.read_text()
    CONF.write_text(re.sub(r'(?m)^repos:\n(\s*)- ', lambda m: f'repos:\n{m[1]}- path: {TWIN}\n{m[1]}- ', text, count=1))
    assert CONF.read_text() != text, 'no entry in the configuration'
    show_conf()


def g(root, *a):
    subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *a], cwd=root, check=True, capture_output=True)


def warnings(here):
    r = run('gortex repos families', cwd=here, echo=False)
    if r.rc:
        print('repos families was refused:', flat(r.out + r.err)[:300], flush=True)
    return [l.strip().replace(str(D), '..') for l in r.out.splitlines() if 'warning' in l], r.out


def primary(out, folder):
    """the primary line of the family that has this folder"""
    for block in out.split('\n\n'):
        if str(folder) in block:
            return (re.search(r'primary: (\S+)', block) or ['', '-'])[1]
    return '-'


def answers(folders):
    """after the change every checkout has to answer"""
    out = {}
    for f in folders:
        for _ in range(40):
            got = find('Alpha07', f)
            if isinstance(got, list):
                break
            time.sleep(1)
        out[f.name] = got if isinstance(got, list) else flat(str(got))[:120]
    return out


def setup(name, kind):
    """a repository whose tracked checkout is not on the default branch: (tracked first, checkout of the default branch or None)"""
    base = D / 'repos' / f'{name} with a space'
    seed = base / 'seed'
    make(seed, 'Alpha')
    if kind == 'bare':
        subprocess.run(['git', 'clone', '-q', '--bare', str(seed), str(base / 'repo.git')], check=True, capture_output=True)
        hub = base / 'repo.git'
        g(hub, 'symbolic-ref', 'HEAD', 'refs/heads/main')
        g(hub, 'branch', 'topic', 'main')
        g(hub, 'worktree', 'add', '-q', str(base / f'{name}-topic'), 'topic')
        g(hub, 'worktree', 'add', '-q', str(base / f'{name}-main'), 'main')
        return base / f'{name}-topic', base / f'{name}-main'
    main = base / name
    subprocess.run(['git', 'clone', '-q', str(seed), str(main)], check=True, capture_output=True)   # so that origin/HEAD is there
    if kind == 'main folder':
        g(main, 'worktree', 'add', '-q', '-b', 'topic', str(base / f'{name}-topic'))
        return base / f'{name}-topic', main
    g(main, 'checkout', '-q', '-b', 'topic')
    if kind == 'nothing on main':
        g(main, 'worktree', 'add', '-q', '-b', 'other', str(base / f'{name}-other'))
        return main, None
    g(main, 'worktree', 'add', '-q', str(base / f'{name}-main'), 'main')
    return main, base / f'{name}-main'


def family_of(folder):
    """(the graph of this folder, the primary graph of its family), read from the store: gortex repos families leaves out graphs of other workspaces"""
    c = sqlite3.connect(f'{STORE.resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    try:
        for checkout, family, root in c.execute('SELECT checkout_id, family_id, root_path FROM checkouts').fetchall():
            if os.path.realpath(root) == os.path.realpath(folder):
                own = [g for g, in c.execute('SELECT graph_id FROM dedicated_graphs WHERE owner_checkout_id = ?', (checkout,))]
                first = [g for g, in c.execute('SELECT graph_id FROM dedicated_graphs WHERE family_id = ? AND is_primary_base = 1', (family,))]
                return (own or ['no graph'])[0], (first or [None])[0]
        return 'not listed', None
    finally:
        c.close()


def main():
    shutil.rmtree(D, ignore_errors=True)
    (D / 'tmp').mkdir(parents=True)
    REPO.mkdir(parents=True)   # every command runs in this folder, which is not tracked
    HOME.mkdir()
    run('gortex version')
    if run('gortex daemon start --detach').rc:
        return 'FAIL, the daemon did not start'
    first, other = setup('r5', 'linked worktree with a graph')
    q = shlex.quote(str(other))
    track(first)
    if run(f'gortex track --as-worktree --wait {q}', timeout=400).rc:
        return 'FAIL, the worktree was not tracked'
    seen = lambda: [l.strip() for l in run('gortex repos families', cwd=first).out.splitlines() if 'warning: primary' in l]
    settle()
    apart = seen()
    print(f'WARNINGS each checkout in its own workspace: {len(apart)}', flush=True)
    for root in (first, other):
        set_line(root, 'workspace', 'shared')
    run('gortex daemon restart', timeout=300)
    say('ready', settle(), 's after the restart')
    lines = seen()
    print(f'WARNINGS both checkouts in one workspace: {len(lines)}', flush=True)
    if len(lines) != 1:
        return f'FAIL, {len(lines)} warnings with both checkouts in one workspace'
    text, wrong = lines[0], []
    say('the warning:', text.replace(str(D), '..'))
    commands = re.findall(r'`(gortex [^`]+)`', text)
    if len(commands) != 1 or not commands[0].startswith('gortex repos set-primary '):
        return f'FAIL, the warning asks for something else than set-primary: {commands}'
    before = family_of(other)
    r = run(commands[0], timeout=600)
    codes = [r.rc]
    if f'run: {commands[0]} --confirm' not in r.out:
        wrong.append('the preview does not end with the same command')
    asked = family_of(other)
    r = run(commands[0] + ' --confirm', timeout=600)
    codes.append(r.rc)
    graph, primary = family_of(other)
    left = seen()
    found = answers([first, other])
    if any(codes):
        wrong.append(f'exit codes {codes}')
    if before[0] == before[1] or asked != before:
        wrong.append(f'the primary was not another one before --confirm: {before}, {asked}')
    if graph != primary:
        wrong.append(f'the primary is not the checkout on main: {graph} and {primary}')
    if left:
        wrong.append('the warning is still there')
    if not all(isinstance(v, list) for v in found.values()):
        wrong.append('a checkout gets no answer')
    return ('FAIL, ' + '; '.join(wrong) if wrong else 'OK') + f' | command {commands[0].replace(str(D), "..")}, exit codes {codes} | graph of the checkout on main {graph[:12]}, primary graph {before[1] and before[1][:12]} -> {primary and primary[:12]} | warnings before with own workspaces {len(apart)}, in one workspace {len(lines)}, after set-primary {len(left)} | answers {found}'


try:
    text = main()
except Exception as e:
    import traceback
    traceback.print_exc()
    text = f'FAIL, {type(e).__name__}: {str(e)[:400]}'
print(f'\nRESULT situation 5: {text}', flush=True)
try:
    run('gortex daemon stop')
except Exception as e:
    print(e)
END_OF_FIVE
timeout 700 python3 $U/five/p.py new 2>&1 | tee $U/five.txt
echo; echo "================ summary"; grep -E '^(PROCESSOR|RESULT|NUMBERS|GAP|STEPS|KINDS|LISTED|RED|REFUSED|CO_CHANGE|STEP|USAGES|WITHOUT LIMIT)|FIRST |NOT AS WRITTEN' $U/out.txt
for c in $CASES; do grep -q "^RESULT case $c:" $U/out.txt || echo "RESULT case $c: FAIL, the test program ended without a result"; done
grep -E '^(RESULT|WARNINGS)' $U/five.txt || echo "RESULT situation 5: FAIL, no result"
step "end"
grep -q "^RESULT situation 5: OK" $U/five.txt && ! grep -qE "^RESULT case [0-9]+: FAIL" $U/out.txt && [ "$(grep -c "^RESULT case" $U/out.txt)" -ge "$(wc -w <<<"$CASES")" ]   # the job is red if a case is
