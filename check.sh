#!/bin/bash
# After a save the program reads which repositories the links at the saved files join. It now skips the links that stay inside one repository.
# Part 1: the tests, with the plans of both reads under three kinds of statistics. Part 2: the answers and the time of both reads, before and now, on three real repositories.
# The engine of the program decides about the time; the numbers of the SQLite in Python only stand next to it.
# The version with the change is the commit below this branch's own one.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"; go version
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
NEW=$(git rev-parse 'HEAD^'); OLD=$(git rev-parse 'HEAD~2'); T=$(mktemp -d); S=./internal/graph/store_sqlite; R=./internal/reach; bad=0
echo "with the change: $NEW"; git log --format='  %h %s' "$NEW~2..$NEW"
RACE=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
result() { echo "RESULT $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -trimpath -v -count=1 "$@" > $T/out.txt 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' $T/out.txt)
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' $T/out.txt) skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed"; grep -E '^ *--- FAIL|^FAIL|panic:' $T/out.txt | head -40; echo "---- the output around the failures"; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' $T/out.txt | cut -c1-600 | head -300; fi
}
red() { # name, the tests that must fail and no others, arguments
  local n=$1 want=$2 got; shift 2
  go test -trimpath -v -count=1 "$@" > $T/out.txt 2>&1; got=$(grep -oE '^ *--- FAIL: [^ ]+' $T/out.txt | sed 's/.*: //' | sort | tr '\n' ' ')
  want=$(echo $want | tr ' ' '\n' | sort | tr '\n' ' ')
  if [ "$got" = "$want" ]; then result "$n" "PASS, exactly the expected tests fail"; else result "$n" "FAIL"; echo "  expected: $want"; echo "  got:      $got"; tail -60 $T/out.txt | cut -c1-600; fi
  grep -E '_test.go:[0-9]+: ' $T/out.txt | cut -c1-260 | sort | uniq -c | head -14
}
change() { # file, old text, new text
  python3 - "$@" <<'Y'
import pathlib, sys
f, old, new = sys.argv[1:]
p = pathlib.Path(f); s = p.read_text()
assert s.count(old) == 1, (f, old, s.count(old))
p.write_text(s.replace(old, new))
Y
}
BASE=$(git rev-parse 'HEAD~4'); echo "before all three commits: $BASE"
if [ "$PART" = 1 ]; then
  F=internal/graph/store_sqlite/reach_coupling.go; P=TestPerSaveFrontierPlansLockedAcrossStatisticsRegimes; ALL="^TestRepoCoupling|^$P\$"
  step "format"
  out=$(git diff --name-only "$BASE" "$NEW" -- '*.go' | xargs gofmt -l); [ -z "$out" ] && result format PASS || result format "FAIL, $out"
  step "the tests with the change"
  green "plans and answers of the reads, race" 14 "${RACE[@]}" $S -run "$ALL"
  green "the same ten times, race" 140 "${RACE[@]}" -count=10 $S -run "$ALL"
  walks() { grep -oE '_test.go:[0-9]+: .*(walks the generation|does not seek).*' $T/out.txt | sed -E 's/^_test.go:[0-9]+: //' | cut -c1-200 | sort | uniq -c; }
  any_red() { # name, arguments: the plan test must fail, and no other test
    local n=$1 got; shift
    go test -trimpath -v -count=1 "${RACE[@]}" "$@" > $T/out.txt 2>&1
    got=$(grep -oE '^ *--- FAIL: [^ ]+' $T/out.txt | sed 's/.*: //' | sort -u)
    if [ "$(echo "$got" | sed 's,/.*,,' | grep . | sort -u)" = "$P" ]; then result "$n" "PASS, only the plan test fails, with these statistics: $(echo "$got" | sed -n 's,.*/,,p' | tr '\n' ' ')"
    else result "$n" "FAIL, failing: $(echo "$got" | tr '\n' ' ')"; tail -60 $T/out.txt | cut -c1-400; fi
    walks
  }
  step "without the fixed order"; git checkout -q "$OLD" -- $F
  any_red "without the fixed order" $S -run "$ALL"
  cat > internal/graph/store_sqlite/zz_shape_check_test.go <<'END_OF_SHAPE'
package store_sqlite

import (
	"context"
	"database/sql"
	"fmt"
	"testing"

	"github.com/zzet/gortex/internal/graph"
)

// The shape on which the read went wrong: many nodes, and links that start at
// nodes no repository owns.
func TestShapeCheck(t *testing.T) {
	var nodes []*graph.Node
	var edges []*graph.Edge
	for f := range 400 {
		file := fmt.Sprintf("a/f%03d.go", f)
		hub := fmt.Sprintf("dep::m/p%02d::Hub", f%40)
		if f < 40 {
			nodes = append(nodes, &graph.Node{ID: hub, Kind: graph.KindFunction, Name: "Hub"})
		}
		for n := range 20 {
			id := fmt.Sprintf("%s::F%02d", file, n)
			nodes = append(nodes, &graph.Node{ID: id, Kind: graph.KindFunction, Name: fmt.Sprintf("F%02d", n), FilePath: file, RepoPrefix: "a"})
			edges = append(edges,
				&graph.Edge{From: id, To: fmt.Sprintf("a/f%03d.go::F%02d", (f+1)%400, n), Kind: graph.EdgeCalls, FilePath: file, Line: n + 1},
				&graph.Edge{From: id, To: hub, Kind: graph.EdgeCalls, FilePath: file, Line: n + 30})
		}
		edges = append(edges, &graph.Edge{From: hub, To: file + "::F00", Kind: graph.EdgeCalls, FilePath: file, Line: 60})
	}
	store := couplingStore(t, nodes, edges...)
	for _, statistics := range []string{"none", "of the program", "complete"} {
		t.Run(statistics, func(t *testing.T) {
			if statistics == "of the program" {
				store.writeMu.Lock()
				err := store.refreshPlannerStatsLocked(context.Background())
				store.writeMu.Unlock()
				if err != nil {
					t.Fatal(err)
				}
			}
			withReceiverPlanLockWriter(t, store, func(ctx context.Context, conn *sql.Conn) {
				if statistics == "complete" {
					for _, q := range []string{`PRAGMA analysis_limit = 0`, `ANALYZE`} {
						if _, err := conn.ExecContext(ctx, q); err != nil {
							t.Fatal(err)
						}
					}
					reloadPlannerStats(t, ctx, conn)
				}
				plan := explainOnConn(t, ctx, conn, repoCouplingPairsForFilesSQL, `["a/f000.go"]`, `["a/f000.go"]`, `["a/f000.go"]`, 0, 0, 0)
				assertNoGenerationWalk(t, "shape", plan, "n", "e", "nf", "nt", "o", "i", "ni")
			})
		})
	}
}
END_OF_SHAPE
  go test -trimpath -v -count=1 "${RACE[@]}" $S -run '^TestShapeCheck$' > $T/out.txt 2>&1
  echo "INFO many nodes and links from a node without a repository, without the fixed order: it fails with these statistics: $(grep -oE '^ +--- FAIL: [^ ]+' $T/out.txt | sed 's,.*/,,' | tr '\n' ' ')"; walks; git checkout -q HEAD -- .
  green "many nodes and links from a node without a repository, with the change" 4 "${RACE[@]}" $S -run '^TestShapeCheck$'; rm internal/graph/store_sqlite/zz_shape_check_test.go
  step "only the last join without a fixed order"
  change $F 'CROSS JOIN nodes ni INDEXED BY ` + nodesPrimaryKeyIndexName + ` ON' 'JOIN nodes ni ON'
  any_red "only the last join without a fixed order" $S -run "$ALL"; git checkout -q HEAD -- .
  step "the order alone, without the primary key"
  for a in nf nt ni; do change $F "nodes $a INDEXED BY \` + nodesPrimaryKeyIndexName + \` ON" "nodes $a ON"; done
  go test -trimpath -v -count=1 "${RACE[@]}" $S -run "$ALL" > $T/out.txt 2>&1; echo "INFO the order alone, without the primary key: code $?, failing: $(grep -oE '^ *--- FAIL: [^ ]+' $T/out.txt | sed 's/.*: //' | tr '\n' ' ')"; walks; git checkout -q HEAD -- .
  step "the reach index, race"; green "package reach" 50 "${RACE[@]}" -timeout 20m $R/...
  step "vet"; go vet $S $R > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
  step "the linter, in the version of the CI"
  export GOMEMLIMIT=9GiB; v=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml); n="golangci-lint-$v-linux-amd64"
  if (cd $T && for f in "$n.tar.gz" "golangci-lint-$v-checksums.txt"; do curl -sSfLO --retry 5 "https://github.com/golangci/golangci-lint/releases/download/v$v/$f" || exit 1; done && grep " $n.tar.gz\$" "golangci-lint-$v-checksums.txt" | sha256sum -c - && tar xzf "$n.tar.gz") > $T/lint.txt 2>&1 &&
     "$T/$n/golangci-lint" run --timeout=30m $S/... > $T/lint.txt 2>&1; then result "linter $v" PASS; else result "linter $v" FAIL; tail -40 $T/lint.txt; fi
  step "end, code $bad"; exit $bad
fi

step "three real repositories, part 2"
export UP_END=$(($(date +%s) + 70 * 60)) REPO=$PWD BASE NEW
fail() { echo "RESULT part 2: FAIL, $1"; exit 1; }
U=/mnt/up   # short, because the path of a socket must fit into 108 characters
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || fail "no work folder"
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin/new $U/bin/v0.64.14 $U/src $U/dl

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

cat > $U/t/pairs.py <<'END_OF_PAIRS'
"""Which repositories do the links at a file join? For every file of three real repositories, with the query before and after the change.
The answers must be equal, and together they must have every pair that the read of the whole store has."""
import gzip, traceback, urllib.request
from lib import *

SMALL = {'zap': 'options.go', 'cobra': 'command.go', 'gortex': 'internal/indexer/watcher.go'}
PHASES = (('fast', 60, 2.0, ('zap', 'cobra')), ('normal', 152, 19.0, ('zap',)))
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


def client(b, repo):
    return Mcp(b, 'cost-test', b.path(repo), GORTEX_TOOLS='core')   # with the single tools, not the compact list


class Saver(threading.Thread):
    """renames a small function again and again through the tools, only while it is told to"""

    def __init__(self, b, repo):
        super().__init__(daemon=True)
        self.f, self.rows, self.quit, self.pause, self.busy = b.path(repo) / SMALL[repo], [], False, None, False
        self.i = int(re.search(r'func upcheck(\d+)x', self.f.read_text())[1])
        self.m = client(b, repo)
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
        self.savers = {r: Saver(self.b, r) for r in self.repos}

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
        p = Record(self.port, seconds)
        a, used, kids = time.time(), self.d.cpu(), self.helpers()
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
        q.join(90)
        saves = {r: self.savers[r].between(a, z + 70) for r in repos}
        n = sum(x['saves'] for x in saves.values())
        row = {'saves': n, 'processor_s': round(total - used, 2), 'per_save_s': round((total - used) / n, 3) if n else None, 'during_the_saves_s': round(during, 2), 'after_them_s': round(total - used - during, 2),
               'by_helpers_s': round(theirs - kids, 2), 'at_rest_s_after_the_last': round(then - z, 1) if then else None, 'idle_use_before': round(idle, 3), 'was_at_rest_before': before[0] is not None,
               'found_longest_s': max((x['found_longest_s'] or 0 for x in saves.values()), default=None), 'not_found': sum(x['not_found'] for x in saves.values()), 'refused': [y for x in saves.values() for y in x['refused']][:2]}
        if p.why or q.why:
            row['no_profile'] = [p.why, q.why]
        print(f'COST {self.v} | turn {number} | {name} |', json.dumps(row), flush=True)
        if measured and n:
            self.saves[name] += n
            for k, x in ((f'{name}, during the saves', p), (f'{name}, after them', q)):
                self.samples.setdefault(k, []).extend(x.got)
            end = then or time.time()
            self.messages.setdefault(name, Counter()).update(m for s, m, _ in self.d.events() if a <= self.d.t0 + s <= end + 1)
        return {'version': self.v, 'turn': number, 'phase': name, **row}

    def gate(self):
        """the same saves as in the phase "fast", with the watch that names who holds the writer"""
        self.leave()
        self.d.stop()
        self.up(GORTEX_STORE_HOLD_WATCHDOG='40ms')
        self.join()
        self.rest(300)
        logs = lambda: '\n'.join(f.read_text(errors='replace') for f in sorted(self.b.cache.glob('daemon*.log*')))
        old = len(logs())
        for r in ('zap', 'cobra'):
            self.savers[r].pause = 2.0
        time.sleep(75)
        for r in ('zap', 'cobra'):
            self.savers[r].pause = None
        time.sleep(5)
        text, who, long = logs()[old:], Counter(), Counter()
        for m in re.finditer(r'store_sqlite: write gate held (\S+) \(statement .*?\) by:\n((?:.*\n\t.*\n)+)', text):
            own = [plain(x) for x in m[2].split('\n') if x.startswith('github.com/zzet/gortex/')]
            own = [x for x in own if 'sqliteWriteGate' not in x and 'newHoldRecord' not in x and 'atomic' not in x.lower()]
            name = ' < '.join(own[:2] + ['...'] * (len(own) > 5) + own[2:][-3:])
            who[name] += 1
        for m in re.finditer(r'store_sqlite: write gate released after (\S+) ', text):
            long[m[1]] += 1
        print(f'GATE {self.v} | {sum(who.values())} holds of 40 ms or longer were seen (the watch looks twice a second); their lengths: {", ".join(list(long)[:40])}', flush=True)
        for name, n in who.most_common(12):
            print(f'GATE {self.v} | {n} x {name}', flush=True)

    def end(self):
        self.leave()
        self.d.stop()


D = 'internal/graph/store_sqlite/'


def queries(rev):
    """the query for some files and the query for a part of the whole store, as this commit has them"""
    t = '\n'.join(subprocess.run(['git', 'show', f'{rev}:{D}{f}'], capture_output=True, text=True, check=True, cwd=os.environ['REPO']).stdout for f in ('reach_coupling.go', 'store.go', 'store_lookups.go'))

    def value(name):
        m = re.search(r'(?m)^(?:const |\t)' + name + r' = ((?:`[^`]*`|"[^"\n]*"|\s*\+\s*|[A-Za-z]\w*)+)', t)
        return ''.join(a[1:-1] if a[0] in '`"' else value(a) for a in re.findall(r'`[^`]*`|"[^"\n]*"|[A-Za-z]\w*', m[1]))
    return value('repoCouplingPairsForFilesSQL'), value('repoCouplingPairsSQL')


def main():
    sound = True

    def result(what, ok, text=''):
        nonlocal sound
        sound = sound and ok
        print(f'RESULT {what}: {"PASS" if ok else "FAIL"}, {text}', flush=True)

    before, page_before = queries(os.environ['BASE'])
    now, page = queries(os.environ['NEW'])
    s = Side(NEW, ['gortex', 'zap', 'cobra'])
    s.leave()
    s.d.stop()
    print('RESULT three repositories: OK, their index is complete', flush=True)
    c = ro(s.b.store)
    c.execute('PRAGMA cache_size = -400000')
    files = [r[0] for r in c.execute("SELECT file_path FROM nodes WHERE view_gen = 0 AND file_path <> '' UNION SELECT file_path FROM edges WHERE view_gen = 0 AND file_path <> ''")]
    print('INFO files:', len(files), 'nodes by repository:', c.execute('SELECT repo_prefix, count(*) FROM nodes WHERE view_gen = 0 GROUP BY 1').fetchall(),
          'links:', c.execute('SELECT count(*) FROM edges WHERE view_gen = 0').fetchone()[0], 'SQLite of Python:', sqlite3.sqlite_version, flush=True)
    for r in c.execute("SELECT tbl, idx, stat FROM sqlite_stat1 WHERE tbl IN ('nodes', 'edges') ORDER BY 1, 2").fetchall():
        print('INFO statistics:', *r)
    # for the same questions in the engine of the program, which decides about the time
    for f in sorted(s.b.store.parent.iterdir()):
        if f.name.startswith('store.sqlite') and 'backup' not in f.name:
            shutil.copy2(f, W / 't' / f.name)
    (W / 't/ask.json').write_text(json.dumps({'old': before, 'old_page': page_before, 'files': files}))

    def ask(q, some):
        j = json.dumps(some)
        t = time.process_time()
        r = c.execute(q, (j, j, j, 0, 0, 0)).fetchall()
        return sorted(r), (time.process_time() - t) * 1000

    took, bad, every = Counter(), [], set()
    for i, f in enumerate(files):
        got = {}
        for name, q in (('before', before), ('now', now)) if i % 2 else (('now', now), ('before', before)):
            got[name], ms = ask(q, [f])
            took[name] += ms / 1000
        if got['before'] != got['now']:
            bad.append((f, got))
        every |= set(got['now'])
    result('the same answer for every file', not bad, f'{len(bad)} of {len(files)} differ {bad[:3] or ""}, {len(every)} different pairs')
    print(f'INFO time in the SQLite of Python, all files one by one: before {took["before"]:.2f} s, now {took["now"]:.2f} s, factor {took["now"] / took["before"]:.2f}', flush=True)
    some = [files[i:i + 64] for i in range(0, len(files), 64)]
    differ = [x[0] for x in some if ask(before, x)[0] != ask(now, x)[0]]
    result('the same answer for 64 files at once', not differ, f'{len(differ)} of {len(some)} differ {differ[:3] or ""}')

    pairs = {}
    for name, q in (('before', page_before), ('now', page)):
        t = time.process_time()
        pairs[name] = sorted(c.execute(q, (0, 0, 1 << 60)).fetchall())
        print(f'INFO time in the SQLite of Python, the whole store {name}: {time.process_time() - t:.2f} s', flush=True)
    result('the same pairs in the whole store', pairs['before'] == pairs['now'], str(pairs['now']))
    lost = set(pairs['now']) - every
    result('nothing lost against the whole store', not lost, str(sorted(lost) or ''))

    own = "(instr(e.from_id, '/') > 1 AND instr(substr(e.from_id, 1, instr(e.from_id, '/')), ':') = 0 AND substr(e.to_id, 1, instr(e.from_id, '/')) = substr(e.from_id, 1, instr(e.from_id, '/')))"
    count = now.split('joined(from_id', 1)[0].rstrip().rstrip(',') + f' SELECT count(*), sum({own}) FROM frontier f CROSS JOIN edges e ON e.id = f.id WHERE e.view_gen = 0'
    for f in ('gortex/internal/indexer/watcher.go', 'zap/options.go', 'cobra/command.go', 'gortex/internal/mcp/tools_enhancements.go', 'gortex/internal/mcp/server.go', 'gortex/internal/indexer/indexer.go', 'gortex/internal/indexer/multi.go'):
        n, inside = c.execute(count, [json.dumps([f])] * 3).fetchone()
        b, x = (median([ask(q, [f])[1] for _ in range(7)]) for q in (before, now))
        print(f'INFO time in the SQLite of Python: before {b:.1f} ms, now {x:.1f} ms, factor {x / b:.2f} | {n} links, {inside or 0} of them inside one repository | {f}', flush=True)
    print('INFO plan in the SQLite of Python:', ' | '.join(r[3] for r in c.execute('EXPLAIN QUERY PLAN ' + now, ('["zap/options.go"]',) * 3 + (0, 0, 0))), flush=True)
    c.close()
    return sound


def give_up():
    time.sleep(max(1, left()))
    print('RESULT part 2: FAIL, the time is over', flush=True)
    quit_all()
    os._exit(1)


threading.Thread(target=give_up, daemon=True).start()
try:
    good = main()
except Exception as e:
    print(''.join(traceback.format_exception(e))[-2500:], flush=True)
    print(f'RESULT part 2: FAIL, {type(e).__name__}: {str(e)[:600]}', flush=True)
    good = False
quit_all()
sys.exit(0 if good else 1)
END_OF_PAIRS
python3 -m py_compile $U/t/lib.py $U/t/pairs.py || fail "the script has a fault"

step "build the version with the change"
go build -trimpath -ldflags "-s -w -X main.version=0.64.15" -o $U/bin/new/gortex ./cmd/gortex/ || fail "the build failed"
step "the answers"
python3 $U/t/pairs.py || bad=1
step "the time, in the engine of the program"
[ -s $U/t/ask.json ] || fail "nothing to ask the engine"
cat > internal/graph/store_sqlite/zz_engine_check_test.go <<'END_OF_ENGINE'
package store_sqlite

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

// The reads before and after the change in the engine of the program, on the
// index of three real repositories. The time of the old reads with the
// statistics that the program left in the store is what every case is held to.
func TestEngineCheck(t *testing.T) {
	const allLimit, oneLimit, oneMore = 0.8, 1.2, 2.0 // all files together; one question: factor and milliseconds
	dir := os.Getenv("CHECK_DIR")
	raw, err := os.ReadFile(filepath.Join(dir, "ask.json"))
	if err != nil {
		t.Fatal(err)
	}
	var in struct {
		Old     string   `json:"old"`
		OldPage string   `json:"old_page"`
		Files   []string `json:"files"`
	}
	if err := json.Unmarshal(raw, &in); err != nil {
		t.Fatal(err)
	}
	s, err := Open(filepath.Join(dir, "store.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	// Their work would count as time of the reads, and the second one may
	// bring back statistics that a case has taken away.
	s.stopCheckpointLoop()
	s.stopMaintenanceLane()
	var engine string
	if err := s.db.QueryRow(`SELECT sqlite_version()`).Scan(&engine); err != nil {
		t.Fatal(err)
	}
	fmt.Printf("INFO engine: SQLite %s, %d files\n", engine, len(in.Files))

	result := func(what string, ok bool, format string, args ...any) {
		verdict := "PASS"
		if !ok {
			verdict = "FAIL"
			t.Fail()
		}
		fmt.Printf("RESULT engine, %s: %s, %s\n", what, verdict, fmt.Sprintf(format, args...))
	}
	used := func() float64 {
		var u syscall.Rusage
		if err := syscall.Getrusage(syscall.RUSAGE_SELF, &u); err != nil {
			t.Fatal(err)
		}
		return float64(u.Utime.Nano()+u.Stime.Nano()) / 1e6
	}
	sorted := func(pairs [][2]string) string {
		slices.SortFunc(pairs, func(a, b [2]string) int { return slices.Compare(a[:], b[:]) })
		return fmt.Sprint(slices.Compact(pairs))
	}
	middle := func(n int, one func() float64) float64 {
		var all []float64
		for range n {
			all = append(all, one())
		}
		slices.Sort(all)
		return all[len(all)/2]
	}
	fits := func(before, now float64) bool { return now <= oneLimit*before+oneMore }

	ask := func(query string, files []string) (string, float64) {
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Minute)
		defer cancel()
		scope, _ := projectionJSON(files)
		start := used()
		pairs, err := repoCouplingPairs(ctx, s.db, query, scope, scope, scope, s.viewGen, s.viewGen, s.viewGen)
		took := used() - start
		if err != nil {
			t.Fatalf("%d files: %v", len(files), err)
		}
		return sorted(pairs), took
	}
	timed := func(query string, files []string) func() float64 {
		return func() float64 { _, ms := ask(query, files); return ms }
	}
	whole := func(query string) (string, float64) {
		var all [][2]string
		start := used()
		for after, last := int64(0), false; !last; {
			var end int64
			err := s.db.QueryRowContext(t.Context(), repoCouplingPageEndSQL, s.viewGen, after, repoCouplingPageEdges-1).Scan(&end)
			if errors.Is(err, sql.ErrNoRows) {
				end, last = math.MaxInt64, true
			} else if err != nil {
				t.Fatal(err)
			}
			page, err := repoCouplingPairs(t.Context(), s.db, query, s.viewGen, after, end)
			if err != nil {
				t.Fatal(err)
			}
			all = append(all, page...)
			after = end
		}
		return sorted(all), used() - start
	}

	spread := func(n int) []string {
		step := max(1, len(in.Files)/n)
		var some []string
		for i := 0; i < len(in.Files) && len(some) < n; i += step {
			some = append(some, in.Files[i])
		}
		return some
	}
	sizes := []int{64, 500, 4000}

	// Every file on its own, three times: the last answer and the middle time
	// of each file, and the sum of the times. Stops when it takes too long.
	everyFile := func(query string, most float64) (map[string]string, map[string]float64, float64) {
		answers, took, middles, sum := map[string]string{}, map[string][]float64{}, map[string]float64{}, 0.0
		for range 3 {
			for _, file := range in.Files {
				got, ms := ask(query, []string{file})
				answers[file] = got
				took[file] = append(took[file], ms)
				if sum += ms; sum > most {
					t.Errorf("stopped after %.0f s, at %s with %.0f ms", sum/1000, file, ms)
					return answers, middles, math.Inf(1)
				}
			}
		}
		sum = 0
		for file, all := range took {
			slices.Sort(all)
			middles[file] = all[1]
			sum += all[1]
		}
		return answers, middles, sum
	}

	// The old reads, with the statistics as the program left them.
	const minute = 60_000
	answer, before, allBefore := everyFile(in.Old, 10*minute)
	atOnce, atOnceBefore := map[int]string{}, map[int]float64{}
	for _, n := range sizes {
		some := spread(n)
		atOnce[n], _ = ask(in.Old, some)
		atOnceBefore[n] = middle(3, timed(in.Old, some))
	}
	wholeAnswer, _ := whole(in.OldPage)
	wholeBefore := middle(3, func() float64 { _, ms := whole(in.OldPage); return ms })
	fmt.Printf("INFO engine, before the change: all files one by one %.1f s, the whole store %.0f ms: %s\n", allBefore/1000, wholeBefore, wholeAnswer)

	check := func(name string, limit float64, wholeCounts bool) {
		plan := explainQueryPlanArgs(t, s, repoCouplingPairsForFilesSQL, "[]", "[]", "[]", 0, 0, 0)
		fmt.Printf("INFO engine, %s, plan: %s\n", name, strings.Join(plan, " | "))
		var suspects []string
		answers, now, all := everyFile(repoCouplingPairsForFilesSQL, 10*allBefore)
		if math.IsInf(all, 1) {
			result(name, false, "too slow, the rest of this case is not measured")
			return
		}
		differ := 0
		for _, file := range in.Files {
			if answers[file] != answer[file] {
				differ++
			}
			if !fits(before[file], now[file]) {
				suspects = append(suspects, file)
			}
		}
		result(name+", time of all files, one by one", all <= limit*allBefore, "before %.1f s, now %.1f s, factor %.2f, at most %.2f", allBefore/1000, all/1000, all/allBefore, limit)
		result(name+", the same answer for every file", differ == 0, "%d of %d differ", differ, len(in.Files))
		var over []string
		for _, file := range suspects[:min(len(suspects), 200)] {
			b, n := before[file], middle(7, timed(repoCouplingPairsForFilesSQL, []string{file}))
			if !fits(b, n) {
				over = append(over, fmt.Sprintf("%.1f to %.1f ms %s", b, n, file))
			}
		}
		result(name+", time of every single file", len(over) == 0 && len(suspects) <= 200, "%d of %d take more than %.1f times + %.0f ms, %d measured again %v",
			len(over), len(in.Files), oneLimit, oneMore, len(suspects), over[:min(len(over), 5)])
		for _, n := range sizes {
			some := spread(n)
			got, _ := ask(repoCouplingPairsForFilesSQL, some)
			ms := middle(3, timed(repoCouplingPairsForFilesSQL, some))
			result(fmt.Sprintf("%s, one call with %d files", name, len(some)), got == atOnce[n] && fits(atOnceBefore[n], ms), "same answer: %t, before %.0f ms, now %.0f ms, factor %.2f, at most %.1f times + %.0f ms",
				got == atOnce[n], atOnceBefore[n], ms, ms/atOnceBefore[n], oneLimit, oneMore)
		}
		got, _ := whole(repoCouplingPairsSQL)
		ms := middle(3, func() float64 { _, ms := whole(repoCouplingPairsSQL); return ms })
		text := fmt.Sprintf("same pairs: %t, before %.0f ms, now %.0f ms, factor %.2f", got == wholeAnswer, wholeBefore, ms, ms/wholeBefore)
		if wholeCounts {
			result(name+", the whole store", got == wholeAnswer && fits(wholeBefore, ms), "%s, at most %.1f times", text, oneLimit)
		} else {
			result(name+", the whole store, answer only", got == wholeAnswer, "%s", text)
		}
		for _, file := range []string{"gortex/internal/indexer/watcher.go", "zap/options.go", "cobra/command.go", "gortex/internal/mcp/tools_enhancements.go", "gortex/internal/mcp/server.go"} {
			fmt.Printf("INFO engine, %s: before %.1f ms, now %.1f ms, factor %.2f | %s\n", name, before[file], now[file], now[file]/before[file], file)
		}
	}
	statistics := func(changes ...string) {
		withReceiverPlanLockWriter(t, s, func(ctx context.Context, conn *sql.Conn) {
			for _, change := range changes {
				if _, err := conn.ExecContext(ctx, change); err != nil {
					t.Fatalf("%s: %v", change, err)
				}
			}
			reloadPlannerStats(t, ctx, conn)
		})
		recycleStatsReadPool(s.db, s.writerDB)
	}

	check("statistics of the program", allLimit, true)
	// While a repository's name holds a slash nothing is skipped.
	s.AddBatch([]*graph.Node{{ID: "team/api/f.go::F", Kind: graph.KindFunction, Name: "F", FilePath: "team/api/f.go", RepoPrefix: "team/api"}}, nil)
	check("a repository name with a slash", oneLimit, false)
	statistics(`DELETE FROM nodes WHERE repo_prefix = 'team/api'`, `PRAGMA analysis_limit = 0`, `ANALYZE nodes`, `ANALYZE edges`)
	check("new and complete statistics", allLimit, true)
	statistics(`DELETE FROM sqlite_stat1`)
	check("no statistics", allLimit, true)
}
END_OF_ENGINE
CHECK_DIR=$U/t go test -trimpath -v -count=1 -timeout 45m $S -run '^TestEngineCheck$' > $T/engine.txt 2>&1 || bad=1
grep -E '^(RESULT|INFO)|stopped after' $T/engine.txt; grep -qE '^RESULT engine, no statistics(, the whole store)?: ' $T/engine.txt || { result "the time in the engine" "FAIL, it did not come to its end"; tail -60 $T/engine.txt | cut -c1-600; }
step "end, code $bad"
exit $bad
