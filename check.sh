#!/bin/bash
# A project with route examples in comments left its whole workspace without contracts. Is that fixed?
# Part 1: the tests, with the fix and without each part of it. Part 2: a new index. Part 3: an index of v0.64.14 that is upgraded.
# The version under test is the commit below this branch's own one; "without the fix" is the commit three below that.
set -uo pipefail
MINUTES=${MINUTES:-70} PART=${PART:-1}; export PART
export UP_END=$(($(date +%s) + MINUTES * 60))
fail() { echo "RESULT part $PART: FAIL, $1"; exit 1; }
step() { echo "== $(date '+%T') $*"; }

step "the machine, part $PART"
nproc; free -m | sed -n 1,2p; go version
U=/mnt/up   # short, because the path of a socket must fit into 108 characters
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || fail "no work folder"
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin/new $U/bin/base $U/bin/named $U/bin/v0.64.14 $U/src $U/dl
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
NEW=$(git rev-parse 'HEAD^'); BASE=$(git rev-parse 'HEAD^~3'); echo "commit under test: $NEW, without the fix: $BASE"
git log --format='  %h %s' "$BASE..$NEW"
git worktree add -q --detach $U/tree "$NEW" || fail "no copy of the source"

without_first() { git show "$BASE:internal/contracts/http.go" > internal/contracts/http.go; }
without_second() { sed -i 's/files, graph.KindFile, graph.KindFixture)/files, graph.KindFile)/' internal/indexer/incremental_contracts.go && ! git diff --quiet; }
all_names() { sed -i "s/^const contractMissingOwnerNames = 10$/const contractMissingOwnerNames = $1/" internal/indexer/incremental_contracts.go && grep -q "^const contractMissingOwnerNames = $1$" internal/indexer/incremental_contracts.go; }

if [ "$PART" = 1 ]; then
  cd $U/tree || exit 1
  bad=0
  green() { # name, then the arguments of go test
    local n=$1; shift
    go test -trimpath -count=1 -timeout 40m "$@" -v > $U/t/out.txt 2>&1; local rc=$?
    local p f; p=$(grep -cE '^--- PASS' $U/t/out.txt); f=$(grep -cE '^--- FAIL' $U/t/out.txt)
    if [ $rc = 0 ] && [ "$p" -gt 0 ]; then echo "RESULT $n: PASS, $p tests"; else echo "RESULT $n: FAIL, code $rc, $p passed, $f failed"; grep -E '^\s*--- FAIL|^# |\.go:[0-9]+' $U/t/out.txt | head -60; bad=1; fi
  }
  red() { # name, what must fail (sorted, one line), then the arguments
    local n=$1 want=$2; shift 2
    go test -trimpath -count=1 -timeout 20m "$@" -v > $U/t/out.txt 2>&1
    local got; got=$(grep -E '^\s*--- FAIL' $U/t/out.txt | awk '{print $3}' | LC_ALL=C sort | paste -sd' ' -)
    if [ "$got" = "$want" ]; then echo "RESULT $n: PASS, exactly these fail: $got"; else echo "RESULT $n: FAIL, these fail: '$got', expected: '$want'"; tail -40 $U/t/out.txt; bad=1; fi
    grep -E 'missing selected|SymbolID = ' $U/t/out.txt | sort | uniq -c | head -12
  }
  T=TestContractFollowupOwnsContractsOutsideFunctions
  step "the tests of this change, with the fix"
  if go vet -trimpath ./internal/contracts ./internal/indexer ./internal/parser/languages; then echo "RESULT vet: PASS"; else echo "RESULT vet: FAIL"; bad=1; fi
  green "routes with an inline handler" ./internal/contracts -run 'Express'
  green "owners of contracts" ./internal/indexer -run "^($T|TestContractFollowupPublishesCanonicalColdFixtureFiles|TestContractFollowupFixtureOwnerRefusesNoncanonicalEvidence|TestContractMissingOwnerFieldsNamesTheFirstTen)$"
  grep -E '^\s*--- ' $U/t/out.txt
  step "without the first part of the fix"
  without_first || fail "not taken back"
  red "without the first part, routes" "TestHTTPExtractor_Express_NoHandlerNode" ./internal/contracts -run 'Express'
  red "without the first part, owners" "$T $T/route_in_a_comment $T/route_of_a_receiver_that_is_not_taken_for_a_router" ./internal/indexer -run "^$T$"
  git checkout -q .
  step "without the second part of the fix"
  without_second || fail "not taken back"
  red "without the second part" "$T $T/variable_of_a_file_of_test_data" ./internal/indexer -run "^$T$"
  git checkout -q .
  step "without the limit of the names"
  all_names 1000 || fail "not taken back"
  red "without the limit of the names" "TestContractMissingOwnerFieldsNamesTheFirstTen" ./internal/indexer -run '^TestContractMissingOwnerFieldsNamesTheFirstTen$'
  git checkout -q .
  step "the related tests"
  green "all tests of contracts" ./internal/contracts
  green "all tests of routes in JavaScript and TypeScript" ./internal/parser/languages -run 'Express|TypeScript|JavaScript'
  green "all tests of the indexer about contracts" ./internal/indexer -run 'Contract|Fixture'
  exit $bad
fi

step "build the versions"
build() { (cd $U/tree && go build -trimpath -ldflags "-s -w -X main.version=0.64.15" -o $U/bin/$1/gortex ./cmd/gortex/) || fail "the build of $1 failed"; echo "$(date '+%T') built $1"; }
build new
if [ "$PART" = 2 ]; then
  (cd $U/tree && without_first && all_names 1000) || fail "not taken back"
  build named
  git -C $U/tree checkout -q --force "$BASE" || fail "no earlier version"
  build base
fi

step "download v0.64.14"
for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $U/dl/$f "https://github.com/zzet/gortex/releases/download/v0.64.14/$f" || fail "no download of v0.64.14"; done
(cd $U/dl && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || fail "wrong checksum of v0.64.14"
mkdir $U/dl/x && tar -xzf $U/dl/gortex_linux_amd64.tar.gz -C $U/dl/x && cp "$(find $U/dl/x -type f -name gortex | head -1)" $U/bin/v0.64.14/gortex || fail "no program in the file of v0.64.14"

step "the projects"
while read -r name repo commit; do
  git init -q -b main $U/src/$name && git -C $U/src/$name fetch -q --depth 1 "https://github.com/$repo" "$commit" && git -C $U/src/$name checkout -q -B main FETCH_HEAD || fail "no clone of $name"
  echo "$name $(git -C $U/src/$name rev-parse HEAD) $(git -C $U/src/$name ls-files | wc -l) files"
done <<'END_OF_PROJECTS'
zap uber-go/zap 5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f
hono honojs/hono 4eb101dd03e66e20dfda86e6e5ebce8045d61d05
fastapi fastapi/fastapi bb8c2a64981d3e806575a445115f29eddf014c77
template fastapi/full-stack-fastapi-template 7e5ca88dc26278289bddc0e50432c6c8e01d699e
END_OF_PROJECTS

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

cat > $U/t/fixed.py <<'END_OF_FIXED'
"""Are the contracts complete with the fix: in a new index (part 2) and after an upgrade (part 3)?"""
import traceback
from lib import *

THREE = ['fastapi', 'template', 'zap']
ALL = ['zap', 'hono', 'fastapi', 'template']
NOISE = ('ts', 'msg', 'level', 'caller', 'stacktrace')
bad = []


def result(name, ok, text):
    if not ok:
        bad.append(name)
    print(f'RESULT {name}: {"PASS" if ok else "FAIL"}, {text}', flush=True)


def status(b):
    try:
        return json.loads(b.sh('gortex daemon status --format json', timeout=60).out)
    except ValueError:
        return {}


def quiet(b, d, limit, hold=6):
    start, okay, used, wall, s, busy = time.time(), None, d.cpu(), time.time(), {}, 0
    while time.time() - start < limit:
        time.sleep(2)
        if not d.alive():
            raise Fail('the daemon is gone')
        s, now, t = status(b), d.cpu(), time.time()
        busy = (now - used) / (t - wall)
        used, wall = now, t
        if s.get('ready') and s.get('enrichment_complete') and busy < .25:
            okay = okay or t
            if t - okay >= hold:
                return round(okay - d.t0, 1)
        else:
            okay = None
    raise Fail(f'not quiet after {limit} s: ready={s.get("ready")} start work done={s.get("enrichment_complete")} processors in use={busy:.2f}')


def contracts(b, repo, limit, **more):
    """asks until the answer is complete: seconds, questions, last answer"""
    t, n, last = time.time(), 0, ''
    while time.time() - t < limit:
        n += 1
        stop = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(time.time() + 25))
        r = b.call('contracts', {'action': 'list', 'type': 'http', 'all_repos': True, 'limit': 3, 'wait_deadline': stop, **more}, b.path(repo), timeout=90)
        last = short(r, 260)
        try:
            j = json.loads(r.out)
            state = (j.get('contract_analysis') or {}).get('state') or ('complete' if r.rc == 0 and 'total' in j else 'unknown')
            last = f'{state}, total {j.get("total")}'
            if state == 'complete':
                return round(time.time() - t, 1), n, last
        except ValueError:
            pass
        time.sleep(1)
    return None, n, last


def said(d, pattern):
    return [(s, m, {a: v for a, v in j.items() if a not in NOISE}) for s, m, j in d.events() if re.search(pattern, m + ' ' + str(j.get('error', '')))]


def published(b, repo):
    """the contracts of the newest published analysis of repo, each with its owner"""
    g = one(b.store, 'SELECT max(payload_generation) FROM contract_attachments WHERE repo_prefix = ?', repo)[0][0]
    return set() if g is None else set(one(b.store, "SELECT kind, from_id, to_id, file_path, line FROM edges WHERE view_gen = ? AND kind IN ('provides', 'consumes') AND file_path LIKE ? || '/%'", g, repo))


def ordinary(b, repo):
    """the same from the ordinary index, which has them even when the analysis fails"""
    return set(one(b.store, """SELECT e.kind, e.from_id, e.to_id, e.file_path, e.line FROM edges e JOIN nodes n ON n.view_gen = 0 AND n.id = e.to_id AND n.kind = 'contract'
        WHERE e.view_gen = 0 AND e.kind IN ('provides', 'consumes') AND e.file_path LIKE ? || '/%'""", repo))


ROUTE = re.compile(r"""(?:app|router|fastify)\.(?:get|post|put|delete|patch|head|options|all|del)\(""")


def handlers(repo, before, after):
    """does every route in real code keep its handler? before and after are the rows of the ordinary index"""
    text = {}
    def line(f, n):
        lines = text.setdefault(f, (SRC / repo / f[len(repo) + 1:]).read_text(errors='replace').split('\n'))
        return lines[n - 1] if 0 < n <= len(lines) else ''
    lost, gained = sorted(before - after), sorted(after - before)
    of = lambda rows: Counter('handler of the call' if '::express-handler@' in r[1] else 'file' if r[1] == r[3] else 'function' for r in rows if r[2].startswith('http::') and r[0] == 'provides')
    print(f'NUMBERS {repo}, owners of routes: before {dict(of(before))}, after {dict(of(after))}')
    two = [r for r in after if r[0] == 'provides' and len(ROUTE.findall(line(r[3], r[4]))) > 1]
    later = [r for r in after if r[0] == 'provides' and ROUTE.search(line(r[3], r[4])) and '=>' not in line(r[3], r[4])]
    for name, rows in (('two routes in one line', two), ('a route whose line has no arrow', later)):
        print(f'NUMBERS {repo}, {name}: {len(rows)}, owners {dict(of(rows))}')
    code = [r for r in after if r[1] == r[3] and r[2].startswith('http::') and r[0] == 'provides' and not re.match(r'\s*(\*|//|/\*)', line(r[3], r[4]))]
    print(f'NUMBERS {repo}, routes in code that belong to their file: {len(code)}, of them new with the fix: {len([r for r in code if r in after - before])}')
    for r in code[:15]:
        print('  ', *r, '|', line(r[3], r[4]).strip()[:100])
    of_function = [r for r in after if r[2].startswith('http::') and r[0] == 'provides' and r[1] != r[3] and '::express-handler@' not in r[1] and ROUTE.search(line(r[3], r[4]))]
    comment = [r for r in of_function if re.match(r'\s*(\*|//|/\*)', line(r[3], r[4]))]
    for name, rows in (('in a comment', comment), ('in code', [r for r in of_function if r not in comment])):
        print(f'NUMBERS {repo}, routes {name} that belong to a named function: {len(rows)}, with async in the line: {len([r for r in rows if "async" in line(r[3], r[4])])}')
        for r in sorted(rows)[:25]:
            print('  ', *r, '|', line(r[3], r[4]).strip()[:100])
    for r in lost[:20]:
        print('   only before:', *r)
    for r in gained[:50]:
        print('   only after:', *r, '|', line(r[3], r[4]).strip()[:70])
    return not lost and all(r[1] == r[3] for r in gained), len(lost), len(gained)


def without_owner(b):
    """contracts of the ordinary index that nothing owns"""
    return sorted(one(b.store, """SELECT n.id, n.file_path FROM nodes n WHERE n.view_gen = 0 AND n.kind = 'contract'
        AND NOT EXISTS (SELECT 1 FROM edges e WHERE e.view_gen = 0 AND e.to_id = n.id AND e.kind IN ('provides', 'consumes'))"""))


def numbers(rows):
    return f'{len(rows)} contracts with their owner, {len({r[2] for r in rows})} different ones'


def differ(title, a, b, x, y):
    lost, new = sorted(a - b), sorted(b - a)
    print(f'NUMBERS {title}: {x} {numbers(a)}; {y} {numbers(b)}; only {x} {len(lost)}, only {y} {len(new)}', flush=True)
    for name, rows in ((x, lost), (y, new)):
        for r in rows[:12]:
            print(f'   only {name}:', *r)
    return not lost and not new


def box(name, version, repos):
    b = Box(name, repos)
    b.go = False
    (b.home / '.gortex').mkdir()
    (b.home / '.gortex/config.yaml').write_text('repos:\n' + ''.join(f'  - path: {b.path(r)}\n    name: {r}\n    workspace: demo\n' for r in repos))
    b.install(version)
    return b


def start(b, tag):
    d = Daemon(b, tag)
    if d.r.rc:
        raise Fail('no start: ' + short(d.r, 400))
    return d


def fresh(version, repos, limit=120):
    """a new index; the seconds until the contracts were complete (None: never), what was published, and what the log says about owners"""
    tag = f'{version}, {" ".join(repos)}'
    print(f'\n======== {tag}', flush=True)
    b = box(f'{version[-4:]}{len(repos)}', version, repos)
    d = start(b, tag)
    try:
        say('quiet after', quiet(b, d, 600), 's')
        s, n, last = contracts(b, repos[0], limit)
        say(f'contracts: {s} s, {n} questions, {last}')
        log = said(d, 'source owner')
        for x in log[:6]:
            print('   log', *x[:2], json.dumps(x[2])[:30000])
        d.stop()
        rows = {r: published(b, r) for r in repos}
        rows.update({(r, 'ordinary'): ordinary(b, r) for r in repos})
        for r in repos:
            print(f'NUMBERS {tag} | {r}: {numbers(rows[r])}')
        print('NUMBERS', tag, '| contracts of the ordinary index without an owner:', len(without_owner(b)), flush=True)
        return s, rows, log
    finally:
        d.stop()
        shutil.rmtree(b.d, ignore_errors=True)


def part_fresh():
    s, old, _ = fresh('v0.64.14', THREE)
    result('v0.64.14, the three others', s is not None, f'complete after {s} s')
    s, base, _ = fresh('base', THREE)
    result('without the fix, the three others', s is not None, f'complete after {s} s')
    s, new, _ = fresh('new', THREE)
    result('with the fix, the three others', s is not None, f'complete after {s} s')
    for r in THREE:
        result(f'same contracts, {r}', bool(new[r]) and differ(f'{r}, new index', base[r], new[r], 'without', 'with'), 'with and without the fix, each with the same owner')
        differ(f'{r}, new index', old[r], new[r], 'v0.64.14', 'with')
    s, was, log = fresh('named', ['hono'], 40)
    named = [x for _, m, j in log if m == 'contract analysis: contracts without a source owner' for x in j.get('first', [])]
    named = list(dict.fromkeys(named))
    print('the contracts without an owner, without the first fix:', len(named))
    for x in named:
        print('  ', x)
    result('hono alone without the first fix', s is None and len(named) == 36 and all('express-handler@' in x for x in named), f'complete: {s is not None}, {len(named)} contracts named, {sum("express-handler@" in x for x in named)} with a handler that does not exist')
    s, alone, log = fresh('new', ['hono'])
    result('hono alone with the fix', s is not None and bool(alone['hono']) and not log, f'complete after {s} s, {len(log)} lines about owners in the log')
    okay, lost, gained = handlers('hono', was['hono', 'ordinary'], alone['hono', 'ordinary'])
    result('owners in hono', okay and gained == 36, f'{lost} contracts lost their owner, {gained} got one: their file')
    okay, lost, gained = handlers('template', base['template', 'ordinary'], new['template', 'ordinary'])
    result('owners in the template', okay and not gained, f'{lost} contracts lost their owner, {gained} got one')
    s, four, log = fresh('new', ALL)
    result('all four with the fix', s is not None and not log, f'complete after {s} s, {len(log)} lines about owners in the log')
    for r in ALL:
        a = alone[r] if r == 'hono' else new[r]
        result(f'same contracts among four, {r}', bool(a) and differ(f'{r}, alone or among four', a, four[r], 'before', 'among four'), 'as without the other repositories')


def part_upgrade():
    print('\n======== the reference: a new index of all four')
    s, want, _ = fresh('new', ALL)
    result('all four, new index', s is not None, f'complete after {s} s')
    print('\n======== an index of v0.64.14')
    b = box('up', 'v0.64.14', ALL)
    d = start(b, 'old')
    say('quiet after', quiet(b, d, 600), 's')
    s, n, last = contracts(b, 'hono', 40)
    result('all four in v0.64.14', s is None, f'complete: {s is not None}, as known: {last[:200]}')
    d.stop()
    print('NUMBERS v0.64.14 | contracts of the ordinary index without an owner:', len(without_owner(b)))
    b.keep('old')

    print('\n======== the upgrade, nobody does anything')
    b.install('new')
    d = start(b, 'upgraded')
    t = quiet(b, d, 900)
    say('quiet after', t, 's')
    left_over = without_owner(b)
    s, n, last = contracts(b, 'zap', 180)
    log = said(d, 'source owner')
    for x in log[:6]:
        print('   log', *x[:2], json.dumps(x[2])[:2000])
    result('after the upgrade', s is not None and not log, f'quiet after {t} s, contracts complete {s} s later, {n} questions, {last}, {len(log)} lines about owners in the log')
    print('NUMBERS upgraded | contracts of the ordinary index without an owner:', len(left_over), 'before the first question,', len(without_owner(b)), 'after it', left_over[:3])
    for r in ALL:
        result(f'the ordinary index after the upgrade, {r}', bool(want[r, 'ordinary']) and differ(f'{r}, ordinary index', want[r, 'ordinary'], ordinary(b, r), 'new index', 'upgraded'), 'the same contracts and owners as in a new index')
    for r in ALL:
        result(f'same contracts after the upgrade, {r}', bool(want[r]) and differ(f'{r}, upgraded', want[r], published(b, r), 'new index', 'upgraded'), 'as in a new index')

    print('\n======== saves in a file with route examples, after the upgrade')
    f = b.path('hono') / 'src/index.ts'
    f.write_text(f.read_text() + "\n// a comment more\n")
    time.sleep(3)
    s, n, last = contracts(b, 'hono', 120)
    result('after a save of a comment', s is not None, f'complete after {s} s, {last}')
    f.write_text(f.read_text() + "\n/**\n * app.get('/added-in-a-comment', (c) => c.text('x'))\n */\nconst app = new Hono()\napp.get('/added', (c) => c.text('x'))\n")
    found, t = [], time.time()
    while time.time() - t < 120 and len(found) < 2:
        time.sleep(3)
        s, n, last = contracts(b, 'hono', 60)
        found = sorted(r for r in published(b, 'hono') if '/added' in r[2])
    for r in found:
        print('  ', *r)
    owners = {r[2]: r[1] for r in found}
    result('after a save of two routes', s is not None and owners.get('http::GET::/added-in-a-comment') == 'hono/src/index.ts' and 'express-handler@' in owners.get('http::GET::/added', ''), f'{len(found)} new contracts after {time.time() - t:.0f} s, complete: {s is not None}')
    log = said(d, 'source owner')
    result('the log after the saves', not log, f'{len(log)} lines about owners')
    d.stop()

    print('\n======== the upgrade again, with a save before the first question')
    b.use('old')
    for r in ALL:
        b.git(b.path(r), 'checkout', '-q', '.')
    b.install('new')
    d = start(b, 'upgraded, save first')
    f.write_text(f.read_text() + "\n// a comment more\n")
    say('quiet after', quiet(b, d, 900), 's')
    s, n, last = contracts(b, 'zap', 180)
    log = said(d, 'source owner')
    for x in log[:6]:
        print('   log', *x[:2], json.dumps(x[2])[:2000])
    result('upgrade with an early save', s is not None and not log, f'complete after {s} s, {last}, {len(log)} lines about owners in the log')
    d.stop()


def give_up():
    time.sleep(max(1, left()))
    print('RESULT time: FAIL, the time is over', flush=True)
    os._exit(1)


if __name__ == '__main__':
    threading.Thread(target=give_up, daemon=True).start()
    part = part_fresh if os.environ.get('PART') == '2' else part_upgrade
    try:
        part()
    except Exception as e:
        print(''.join(traceback.format_exception(e))[-2500:])
        result(part.__name__, False, f'stopped: {type(e).__name__}: {str(e)[:400]}')
    quit_all()
    print('failed:', bad)
    os._exit(1 if bad else 0)
END_OF_FIXED

step "ask for contracts"
python3 $U/t/fixed.py 2>&1 | tee $U/out.txt; rc=$?
echo; echo "================ summary of part $PART"; grep -E '^(RESULT|NUMBERS)' $U/out.txt
exit $rc
