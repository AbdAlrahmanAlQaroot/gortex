#!/bin/bash
# A linked worktree gets a copy of its repository's index. Since 9dde2e968 the
# copy also takes the symbols outside the repository that its links lead to.
# 1. The test of the query plan, and that it fails with a plan that reads too much.
# 2. What the longer copy costs, on a normal and on a large store that also has a
#    second repository, in turns with and without the change.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
END=$(($(date +%s) + 170 * 60))
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
OUT=$RUNNER_TEMP/out; mkdir -p "$OUT"
failed=0
say() { echo "RESULT $*"; }
clock() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }
# passes <what> <command...>: the command has to succeed.
passes() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "ok   $what ($(clock)): $(grep -c '^ *--- PASS' "$OUT/last.txt") passed, $(tail -n 1 "$OUT/last.txt" | cut -c1-120)"
  else
    say "BAD  $what ($(clock))"; failed=1
    echo "--- what failed"; grep -nE '^ *--- FAIL|^FAIL|^panic|^fatal error|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' "$OUT/last.txt" | cut -c1-400 | head -n 100
    echo "--- why"; grep -nE '_test\.go:[0-9]+:|Error Trace:|Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-1500 | head -n 120
    echo "--- end of the output"; tail -n 60 "$OUT/last.txt" | cut -c1-900
  fi
}
# breaks <what> <command...>: the command has to fail in a test, not in the build.
breaks() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "BAD  without $what ($(clock)): still passes"; failed=1
  elif grep -q '^ *--- FAIL' "$OUT/last.txt"; then say "ok   without $what ($(clock)): fails"
  else say "BAD  without $what ($(clock)): no test failed"; failed=1; tail -n 40 "$OUT/last.txt"; fi
  grep -E '^ *--- (FAIL|PASS)' "$OUT/last.txt" | sort | uniq -c | head -n 40
  grep -E 'Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-300 | head -n 24
}
# swap <file> <old> <new>: replaces a text that has to be there exactly once.
swap() {
  python3 - "$@" <<'PY' || { say "BAD  $1 has changed"; failed=1; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, (path, text.count(old), old)
open(path, 'w').write(text.replace(old, new))
PY
  git diff --stat | head -n 1
}
undo() { git checkout -q -- internal cmd; }
red() { local what=$1 tests=$2; shift 2; breaks "$what" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$tests" "$@"; undo; }
lint() {
  local url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
  (mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
    grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
  GOFLAGS="${RACE[*]}" passes "golangci-lint of $*" "$OUT/lint/golangci-lint" run --timeout=20m "$@"
}
COPY=internal/graph/store_sqlite/payload_generation_copy.go
STORE=./internal/graph/store_sqlite/
if [ "${TESTS:-}" = yes ]; then # these passed in copy-cost-1 and copy-cost-2
unformatted=$(gofmt -s -l internal/graph/store_sqlite/payload_generation_copy*.go)
if [ -z "$unformatted" ]; then say "ok   gofmt"; else say "BAD  gofmt $unformatted"; failed=1; fi
passes "the tests of the copy, 5 times" go test "${RACE[@]}" -v -count=5 -timeout=20m -run '^(TestCopyPayloadGeneration|TestGenerationCopy)' $STORE
swap $COPY $'e INDEXED BY edges_by_from ON e.from_id = o.id AND e.view_gen = ?2\n WHERE o.repo_prefix' $'e INDEXED BY edges_by_from ON +e.from_id = o.id AND e.view_gen = ?2\n WHERE o.repo_prefix'
red "the search by source" '^TestGenerationCopySeeksTheLinksOfOutsideSymbols$' $STORE
passes "go vet" go vet "${RACE[@]}" $STORE
lint $STORE
fi
go clean -cache

U=/mnt/up
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || exit 1
export UPW=$U UP_GOBIN UP_END=$END; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/src
df -h $U | tail -1; nproc; free -m | sed -n 2p
cat > $U/t/cost_test.go <<'END_OF_COST'
package store_sqlite

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

func costLine(t *testing.T, v map[string]any) {
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Println("COST " + string(b))
}

func diskWrites() int64 {
	b, _ := os.ReadFile("/proc/self/io")
	for _, l := range strings.Split(string(b), "\n") {
		if n, ok := strings.CutPrefix(l, "write_bytes: "); ok {
			v, _ := strconv.ParseInt(n, 10, 64)
			return v
		}
	}
	return 0
}

func costStore(t *testing.T) (*Store, string, string, string) {
	path := os.Getenv("COST_STORE")
	if path == "" {
		t.Skip("no store given")
	}
	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s, path, os.Getenv("COST_REPO"), os.Getenv("COST_OTHER")
}

func costGeneration(t *testing.T, s *Store) int64 {
	name := strconv.FormatInt(time.Now().UnixNano(), 10)
	id, _, err := s.BeginPayloadGeneration(context.Background(), PayloadGenerationRequest{
		OwnerKind: "ref_view", GraphID: "graph-cost", LayerID: name, GenerationKind: "commit", TreeOID: "tree-" + name, CreatedAt: 10,
	})
	if err != nil {
		t.Fatal(err)
	}
	return id
}

// costCopy copies as the daemon does: one transaction in a bulk window that
// gives way to a waiting writer. started is called once the window is open.
func costCopy(t *testing.T, s *Store, to int64, repo string, started func()) (counts GenerationCopyCounts, copied, whole time.Duration, err error) {
	begin := time.Now()
	window, err := s.BeginGenerationBulkLoad(to)
	if err != nil {
		t.Fatal(err)
	}
	at := time.Now()
	if started != nil {
		started()
	}
	counts, err = s.CopyPayloadGenerationCooperatively(context.Background(), 0, to, repo)
	copied = time.Since(at)
	if window {
		if err := s.EndGenerationBulkLoadFor(to); err != nil {
			t.Fatal(err)
		}
	}
	return counts, copied, time.Since(begin), err
}

// One undisturbed copy.
func TestCostOfOneCopy(t *testing.T) {
	s, path, repo, _ := costStore(t)
	for try := range 5 {
		to, before := costGeneration(t, s), diskWrites()
		counts, copied, whole, err := costCopy(t, s, to, repo, nil)
		if errors.Is(err, ErrGenerationCopyYielded) {
			fmt.Println("gave way to the store's own writer, once more:", try+1, err)
			time.Sleep(2 * time.Second)
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		var log int64
		if fi, err := os.Stat(path + "-wal"); err == nil {
			log = fi.Size()
		}
		costLine(t, map[string]any{"copy_s": copied.Seconds(), "whole_s": whole.Seconds(), "rows": counts.Rows, "nodes": counts.Nodes, "edges": counts.Edges,
			"log_mib": float64(log) / (1 << 20), "written_mib": float64(diskWrites()-before) / (1 << 20)})
		return
	}
	t.Fatal("the copy gave way five times")
}

// One small write of another repository at each of the given moments of a copy.
func TestCostOfASaveMeanwhile(t *testing.T) {
	s, _, repo, other := costStore(t)
	n := 0
	save := func() time.Duration {
		n++
		path := other + "/zz_cost.go"
		at := time.Now()
		err := s.AddBatchChecked([]*graph.Node{{ID: fmt.Sprintf("%s::W%d", path, n), Kind: graph.KindFunction, Name: fmt.Sprintf("W%d", n),
			FilePath: path, RepoPrefix: other, Language: "go", StartLine: n}}, nil)
		if err != nil {
			t.Error(err)
		}
		return time.Since(at)
	}
	var alone []float64
	for range 5 {
		alone = append(alone, save().Seconds())
	}
	costLine(t, map[string]any{"alone_s": alone})
	to := costGeneration(t, s)
	for _, text := range strings.Fields(os.Getenv("COST_MOMENTS")) {
		seconds, err := strconv.ParseFloat(text, 64)
		if err != nil {
			t.Fatal(err)
		}
		waited := make(chan time.Duration, 1)
		_, copied, _, err := costCopy(t, s, to, repo, func() {
			go func() {
				time.Sleep(time.Duration(seconds * float64(time.Second)))
				waited <- save()
			}()
		})
		took := <-waited
		if err != nil && !errors.Is(err, ErrGenerationCopyYielded) {
			t.Fatal(err)
		}
		costLine(t, map[string]any{"moment_s": seconds, "waited_s": took.Seconds(), "copy_s": copied.Seconds(), "gave_way": err != nil})
		if err == nil {
			to = costGeneration(t, s) // it was through before the write came
		}
		time.Sleep(200 * time.Millisecond)
	}
}
END_OF_COST
cat > $U/t/steps_test.go <<'END_OF_STEPS'
package store_sqlite

import (
	"context"
	"testing"
	"time"
)

// The steps of one copy, to see which statement costs how much.
func TestCostOfTheSteps(t *testing.T) {
	s, _, repo, _ := costStore(t)
	ctx, to := context.Background(), costGeneration(t, s)
	window, err := s.BeginGenerationBulkLoad(to)
	if err != nil {
		t.Fatal(err)
	}
	destination, err := s.AtManagedGeneration(to)
	if err != nil {
		t.Fatal(err)
	}
	s.writeMu.Lock()
	tx, err := destination.beginWriteContext(ctx)
	if err != nil {
		s.writeMu.Unlock()
		t.Fatal(err)
	}
	last := time.Now()
	steps := map[string]any{}
	step := func(name string, n int64, err error) {
		if err != nil {
			t.Error(name, err)
		}
		now := time.Now()
		steps[name+"_rows"], steps[name+"_s"] = n, now.Sub(last).Seconds()
		last = now
	}
	n, err := copyGenerationTableTx(ctx, tx, "nodes", 0, to, repo)
	step("nodes", n, err)
	n, err = copyGenerationEdgesTx(ctx, tx, 0, to, repo)
	step("edges", n, err)
	n, err = copyGenerationSelectionTx(ctx, tx, "edges", "e", generationCopyUnresolvedEdgesSQL, to, 0, repo)
	step("unresolved_edges", n, err)
	n, err = copyGenerationSelectionTx(ctx, tx, "nodes", "n", generationCopySharedNodesSQL, to, 0, repo)
	step("shared_nodes", n, err)
	n, err = copyGenerationSelectionTx(ctx, tx, "edges", "e", generationCopySharedEdgesSQL, to, 0, repo)
	step("shared_edges", n, err)
	_ = tx.Rollback()
	s.writeMu.Unlock()
	if window {
		if err := s.EndGenerationBulkLoadFor(to); err != nil {
			t.Error(err)
		}
	}
	costLine(t, steps)
}
END_OF_STEPS
for v in with without; do
  T=$RUNNER_TEMP/$v; mkdir -p $U/bin/$v
  git worktree add -q --detach "$T" HEAD || exit 1
  (cd "$T" && if [ $v = without ]; then git checkout -q 9dde2e9681e351ec245bb48a967df4dfdb050343^ -- $COPY && git diff --stat HEAD -- $COPY; fi
    go build -ldflags "-s -w -X main.version=0.64.15" -o $U/bin/$v/gortex ./cmd/gortex/ &&
    rm internal/graph/store_sqlite/*_test.go && cp $U/t/cost_test.go internal/graph/store_sqlite/ &&
    if [ $v = with ]; then cp $U/t/steps_test.go internal/graph/store_sqlite/; fi &&
    go vet $STORE && go test -c -o $U/$v.test $STORE) || { say "BAD  the build $v"; exit 1; }
  git worktree remove --force "$T"
done
go clean -cache
git clone -q https://github.com/uber-go/zap $U/src/zap && git -C $U/src/zap checkout -q -B master 5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f || exit 1
git clone -q https://github.com/honojs/hono $U/src/hono && git -C $U/src/hono checkout -q -B main 4eb101dd03e66e20dfda86e6e5ebce8045d61d05 || exit 1
git init -q $U/src/vscode && git -C $U/src/vscode fetch -q --depth 1 https://github.com/microsoft/vscode refs/tags/1.96.0 && git -C $U/src/vscode checkout -q -B main FETCH_HEAD || exit 1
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
        self.cwd = str(cwd)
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
        m = self.ask('tools/call', {'name': name, 'arguments': args, '_meta': {'cwd': self.cwd}}, timeout)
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
"""What it costs that the copy of a repository's index also takes the symbols outside the repository.

`with` is main, `without` is main with the copy as it was before. Every comparison alternates between both on one machine.
Fixed before the data: a copy may take 10% or 1 second longer (whichever is more), and no save may wait more than 0.5 s longer."""
import statistics
from lib import *

SAVED = {'zap': ('options.go', '\nfunc copychk0x() int { return 0 }\n')}
WANT = {'zap': 'SugaredLogger', 'hono': 'Hono', 'vscode': 'CodeEditorWidget'}
VERSIONS = ('with', 'without')
bad, skipped = 0, []


def result(ok, text):
    global bad
    bad += not ok
    print('RESULT', 'ok  ' if ok else 'BAD ', text, flush=True)


def order(n):
    """with, without, without, with, with, ... so that neither is always first"""
    for i in range(n):
        yield from VERSIONS if i % 2 == 0 else reversed(VERSIONS)


def filled(name, repos, look=False):
    b = Box(name, repos)
    f, text = SAVED['zap']
    with open(b.path('zap') / f, 'a') as h:
        h.write(text)
    b.git(b.path('zap'), 'commit', '-qam', 'a function to rename')
    (b.home / '.gortex').mkdir()
    (b.home / '.gortex/config.yaml').write_text('repos:\n' + ''.join(f'  - path: {b.path(r)}\n    name: {r}\n' for r in repos))
    b.install('with')
    d = Daemon(b, f'{name}-fill', limit=5400)
    if d.r.rc:
        raise Fail('the daemon did not start: ' + short(d.r, 600))
    say('filled:', json.dumps(d.settle(name, limit=5400, hold=5 if look else 45)))
    saver = Saver(b, 2)
    while saver.is_alive() and len(saver.rows) < 3 and saver.misses() < (1 if look else 2):
        time.sleep(.5)
    saver.quit = True
    saver.join(130)
    saver.m.close()
    found = len(saver.rows) - saver.misses()
    print(name, 'saves of zap, seconds until found:', [s and round(s, 2) for _, s in saver.rows], 'last refusal:', saver.said, 'last answer:', saver.heard, flush=True)
    if look:
        d.stop()
        b.git(b.path('zap'), 'checkout', '-q', '--', '.')
        subprocess.run(['rm', '-rf', str(b.d)], check=True)
        if found < 3:
            raise Fail('the saves of zap are not found, so nothing about waiting saves can be measured')
        return
    result(found >= 3, f'{name}: {found} saves of zap were found')
    b.git(b.path('zap'), 'checkout', '-q', '--', '.')
    say('settled:', json.dumps(d.settle(name, limit=900, hold=20)))
    d.log('committed base', 5)
    d.stop()
    c = sqlite3.connect(b.store)
    print('fold the log:', c.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchall())
    print(name, 'rows:', c.execute("SELECT repo_prefix, count(*) FROM nodes WHERE view_gen = 0 GROUP BY 1").fetchall(), 'links', c.execute('SELECT count(*) FROM edges WHERE view_gen = 0').fetchone(),
          'generations', c.execute('SELECT view_gen, count(*) FROM nodes GROUP BY 1').fetchall())
    size = dict(c.execute("SELECT repo_prefix, count(*) FROM nodes WHERE view_gen = 0 GROUP BY 1").fetchall())
    c.close()
    show(f'STORE {name}:', b.files())
    if not all(size.get(r, 0) > 1000 for r in repos):
        raise Fail(f'not every repository is in the store: {size}')
    b.keep('filled')
    subprocess.run(['rm', '-rf', str(b.home)], check=True)
    return b


def cost(b, version, test, repo, other, moments=()):
    """runs one store test on its own copy of the filled store and returns its lines"""
    d = b.d / 'cost'
    subprocess.run(['rm', '-rf', str(d)], check=True)
    d.mkdir()
    subprocess.run(['cp', str(b.snap('filled')), str(d / 'store.sqlite')], check=True)
    r = b.run([str(W / f'{version}.test'), '-test.v', '-test.timeout=40m', '-test.run', f'^{test}$'], timeout=2500, cwd=d,
              COST_STORE=d / 'store.sqlite', COST_REPO=repo, COST_OTHER=other, COST_MOMENTS=' '.join(f'{m:.3f}' for m in moments))
    subprocess.run(['rm', '-rf', str(d)], check=True)
    lines = [json.loads(l[5:]) for l in r.out.splitlines() if l.startswith('COST ')]
    if r.rc or not lines:
        raise Fail(f'{test} {version} {repo}: ' + (r.out + r.err)[-1500:])
    return lines


def compare_copies(b, repo, other, times):
    got = collections.defaultdict(list)
    for v in order(times):
        x = cost(b, v, 'TestCostOfOneCopy', repo, other)[-1]
        got[v].append(x)
        print('COPY', b.d.name, repo, v, {k: round(y, 3) if isinstance(y, float) else y for k, y in x.items()}, flush=True)
    m = {v: statistics.median(x['copy_s'] for x in got[v]) for v in VERSIONS}
    if not got['with'][-1]['rows'] >= got['without'][-1]['rows'] + (repo == 'zap') > 1000:
        raise Fail(f"{b.d.name}, copy of {repo}: the copies have {got['with'][-1]['rows']} and {got['without'][-1]['rows']} rows")
    allowed = max(m['without'] * .1, 1)
    row = lambda k: f"{got['with'][-1][k]:,.0f} against {got['without'][-1][k]:,.0f}"
    result(m['with'] - m['without'] <= allowed, f"{b.d.name}, copy of {repo}: {m['with']:.2f} s against {m['without']:.2f} s without the outside symbols (median of {times} each, all: "
           f"{[round(x['copy_s'], 2) for x in got['with']]} / {[round(x['copy_s'], 2) for x in got['without']]}), allowed {allowed:.2f} s more; rows {row('rows')}, log MiB {row('log_mib')}, written MiB {row('written_mib')}")
    steps = [cost(b, 'with', 'TestCostOfTheSteps', repo, other)[-1] for _ in range(2)]
    for s in steps:
        print('STEPS', b.d.name, repo, {k: round(y, 3) if isinstance(y, float) else y for k, y in s.items()}, flush=True)
    return m, steps[-1]


def compare_waits(b, repo, other, m, s):
    """a write of the other repository at the same moments of both copies; four of them while the outside symbols are copied"""
    begin = s['nodes_s'] + s['edges_s']
    added = s['unresolved_edges_s'] + s['shared_nodes_s'] + s['shared_edges_s']
    least = min(m.values())
    moments = sorted([least * x for x in (.03, .12, .25, .4, .55, .7, .85, .95)] + [begin + added * x for x in (.1, .35, .6, .85)])
    got = {}
    for v in ('without', 'with'):
        lines = cost(b, v, 'TestCostOfASaveMeanwhile', repo, other, moments)
        got[v] = lines[1:]
        print('WAITS', b.d.name, repo, v, 'alone', [round(x, 3) for x in lines[0]['alone_s']], 'meanwhile', [(round(x['moment_s'], 2), round(x['waited_s'], 3), x['gave_way']) for x in lines[1:]], flush=True)
    top = {v: max(x['waited_s'] for x in got[v]) for v in VERSIONS}
    result(top['with'] - top['without'] <= .5, f"{b.d.name}: a write of {other} during the copy of {repo} waits at most {top['with']:.3f} s against {top['without']:.3f} s "
           f"({sum(x['gave_way'] for x in got['with'])} and {sum(x['gave_way'] for x in got['without'])} of {len(moments)} copies gave way)")


class Saver(threading.Thread):
    """saves a file of zap every few seconds and measures until the new name can be found"""

    def __init__(self, b, every):
        super().__init__(daemon=True)
        self.b, self.every, self.rows, self.quit, self.f, self.said = b, every, [], False, b.path('zap') / SAVED['zap'][0], ''
        self.heard = ''
        self.m = Mcp(b, 'copy-check', b.path('zap'))
        self.start()

    def misses(self):
        return sum(s is None for _, s in self.rows)

    def run(self):
        i = 0
        try:
            while not self.quit:
                t = time.time()
                self.f.write_text(self.f.read_text().replace(f'copychk{i}x', f'copychk{i + 1}x'))
                i, seen = i + 1, None
                while time.time() - t < 120 and not self.quit:
                    wrong, text = self.m.tool('search', {'operation': 'symbols', 'query': f'copychk{i}x', 'options': {'limit': 5}, 'output': {'format': 'json'}})
                    if wrong:
                        self.said = text[:300]
                    else:
                        self.heard = text[:200]
                    if not wrong and f'::copychk{i}x' in text:
                        seen = time.time() - t
                        break
                    time.sleep(.02)
                if not self.quit:
                    self.rows.append((t, seen))
                time.sleep(max(0, self.every - (time.time() - t)))
        except Exception as e:
            self.rows.append((time.time(), None))
            print('the saver stopped:', repr(e), flush=True)


def trial(b, version, repo, every, limit, finish):
    """a linked worktree appears while zap is saved steadily: is the base copied, how often does the copy give way, how long do saves wait?"""
    b.use('filled')
    b.install(version)
    tree = b.repos / f'{repo}-tree'
    d = Daemon(b, f'{b.d.name}-{version}-{every}')
    if d.r.rc:
        raise Fail('the daemon did not start: ' + short(d.r, 600))
    d.settle('before', limit=300, hold=5)
    saver = Saver(b, every) if every else None
    time.sleep(max(15, 3 * (every or 0)))
    before = [s for _, s in saver.rows] if saver else []
    t0, at0 = time.time(), d.at()
    b.git(b.path(repo), 'worktree', 'add', '-q', '-b', 'tree', str(tree))
    out, end = {}, time.time() + limit

    def ask():
        while not out.get('end') and time.time() < end:
            r = b.call('search_symbols', {'query': WANT[repo]}, tree, 60)
            if r.rc == 0 and f"::{WANT[repo]}" in r.out:
                out.setdefault('answer_s', round(time.time() - t0, 1))
                return
            time.sleep(1)
    asking = threading.Thread(target=ask, daemon=True)
    asking.start()
    while time.time() < end and 'end' not in out:
        time.sleep(1)
        ev = [(s, m, j) for s, m, j in d.events() if s >= at0]
        plans = [(s, j.get('route')) for s, m, j in ev if m == 'claimed dedicated base source plan']
        gave_way = [s for s, m, j in ev if 'initial committed base copy yielded' in m]
        done = [s for s, m, j in ev if m == 'daemon: committed base published' and j.get('repo') == repo]
        other = [s for s, r in plans if r != 'copy_generation_zero']
        if other:
            out['outcome'] = 'read from Git instead' + (', finished' if done else '')
        elif done:
            out['outcome'] = 'copied'
        if done or other and not finish:
            out['end'] = done[0] if done else other[0]
    if 'end' not in out:
        d.log('base', 12)
    during = [s for t, s in (saver.rows if saver else []) if t0 - 1 <= t and t - d.t0 <= out.get('end', 1e9)]
    if saver:
        saver.quit = True
        saver.join(130)
        saver.m.close()
    x = {'version': version, 'every_s': every, 'outcome': out.get('outcome', 'not finished'), 'took_s': round(out.get('end', d.at()) - at0, 1), 'gave_way': len(gave_way), 'routes': [r for _, r in plans],
         'last_copy_s': round(out['end'] - plans[-1][0], 2) if plans and out.get('outcome') == 'copied' else None, 'first_answer_s': out.get('answer_s'),
         'saves_before': before, 'saves_during': during}
    print('TRIAL', b.d.name, repo, json.dumps({k: [round(y, 2) if y else y for y in v] if k.startswith('saves') else v for k, v in x.items()}), flush=True)
    d.stop()
    b.git(b.path(repo), 'worktree', 'remove', '--force', str(tree))
    b.git(b.path(repo), 'branch', '-q', '-D', 'tree')
    b.git(b.path('zap'), 'checkout', '-q', '--', '.')
    return x


def steady(b, repo, rates, times, limit, reserve, finish):
    for every in rates:
        got = collections.defaultdict(list)
        for v in order(times):
            if left() < reserve + limit:
                skipped.append(f'{b.d.name} {repo} every {every} s, {v}')
                continue
            got[v].append(trial(b, v, repo, every, limit, finish))
        if not all(got[v] for v in VERSIONS):
            continue
        for v in VERSIONS:
            x = got[v]
            print(f"STEADY {b.d.name}, {repo} copied while zap is saved every {every} s, {v}: {collections.Counter(y['outcome'] for y in x)}, gave way {[y['gave_way'] for y in x]}, took {[y['took_s'] for y in x]} s", flush=True)
        if every:
            lost = {v: sum(s is None for y in got[v] for s in y['saves_during']) for v in VERSIONS}
            result(all(len(y['saves_during']) > 0 for v in VERSIONS for y in got[v]) and not sum(lost.values()), f"{b.d.name}: saves of zap every {every} s while {repo} is copied: {[[len(y['saves_during']) for y in got[v]] for v in VERSIONS]}, not found within 120 s: {lost}")
            seen = {v: sorted(s if s is not None else 120 for y in got[v] for s in y['saves_during']) or [0] for v in VERSIONS}
            top, mid = {v: seen[v][-1] for v in VERSIONS}, {v: statistics.median(seen[v]) for v in VERSIONS}
            result(top['with'] - top['without'] <= .5, f"{b.d.name}: while {repo} is copied, a save of zap every {every} s is found after at most {top['with']:.2f} s against {top['without']:.2f} s "
                   f"(median {mid['with']:.2f} / {mid['without']:.2f} s, {len(seen['with'])} / {len(seen['without'])} saves)")
        copied = {v: sum(y['outcome'] == 'copied' for y in got[v]) for v in VERSIONS}
        finished = all(y['outcome'] != 'not finished' for v in VERSIONS for y in got[v])
        result(finished, f"{b.d.name}: {repo} with a save every {every} s: copied {copied['with']} of {len(got['with'])} against {copied['without']} of {len(got['without'])}; gave way "
               f"{sum(y['gave_way'] for y in got['with'])} against {sum(y['gave_way'] for y in got['without'])} times")


def both(name, repos, pairs, times):
    b = filled(name, repos)
    for repo, other in pairs:
        m, s = compare_copies(b, repo, other, times)
        compare_waits(b, repo, other, m, s)
    return b


try:
    filled('look', ['zap'], look=True)
    if os.environ['PART'] == '1':
        n = both('normal', ['zap', 'hono'], [('zap', 'hono'), ('hono', 'zap')], 5)
        steady(n, 'hono', (0, 2, 5, 15), 3, 240, 60, True)
    else:
        big = both('large', ['vscode', 'zap'], [('vscode', 'zap'), ('zap', 'vscode')], 4)
        steady(big, 'vscode', (30, 8), 2, 540, 60, False)
except Exception as e:
    import traceback
    traceback.print_exc()
    result(False, f'stopped: {e!r}')
quit_all()
if skipped:
    print('RESULT note: no time for', skipped)
sys.exit(bad > 0)
END_OF_TRIAL
python3 $U/t/trial.py 2>&1 || failed=1
say "end after $(clock), failed=$failed"
exit $failed
