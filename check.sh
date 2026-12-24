#!/usr/bin/env bash
# Pull request 2802 stores the edges with whole numbers instead of texts. This checks its merge with the next version.
# Parts 1 and 2 (the same on two machines, in opposite order): the reads that the merge had to port. v0.64.14 indexes this
# repository and three of its dependencies; main, the next version and the merge each open a copy of that store and run the same
# reads, with four kinds of index statistics: as they are after opening, measured again, none, and those of a store of 120 edges.
# Limits, written down before the run: both coupling reads at most 0.45 of main's time (whole store, sum over 210 files, 50 files at
# once), every other read at most 1.10 of main's time, and the same rows everywhere. With the statistics of 120 edges the times are
# shown without a limit.
# Parts 3 and 4: the same questions to the daemons of the next version and of the merge, every answer compared in full; the next
# version is asked twice, on two copies, to see which answers differ by themselves. Part 3: a store that v0.64.14 wrote, opened by
# both. Part 4: a new store of each. Before the questions the same files are changed, committed, and changed in a worktree.
# Limit: no answer may differ that doesn't differ between the two runs of the next version.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
release=9c9e5c224a63a3d6104ede376fc38ddbf76a17e2
main=137d7a34c55fbf0129f9d00a1cfa6cd587e1294d
following=1ebdfd9cabaef6fab1b1de1d1efa5659866be953
merged=$(git rev-parse HEAD^)
for c in $release $main $following; do git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }; done
git log -1 --format='tested commit %H %s' "$merged"
work=${RUNNER_TEMP:-/tmp}/reads
store=internal/graph/store_sqlite
mkdir -p "$work/repos"
bad=0
go mod download
git clone -q --no-hardlinks . "$work/repos/project" && git -C "$work/repos/project" checkout -q -B work $main || exit 1
for m in github.com/mark3labs/mcp-go go.uber.org/zap github.com/spf13/cobra; do # dependencies as repositories of their own
	d=$(go list -m -f '{{.Dir}}' "$m") && [ -d "$d" ] || { echo "no folder for $m"; continue; }
	cp -r "$d" "$work/repos/${m##*/}" && chmod -R u+w "$work/repos/${m##*/}"
	(cd "$work/repos/${m##*/}" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -q -m "$m") || exit 1
done
ls "$work/repos"
build() { # <side>
	git worktree add -q --detach "$work/src-$1" "${!1}" && (cd "$work/src-$1" && go build -o "$work/$1" ./cmd/gortex) || { echo "RESULT BAD  $1 does not build"; exit 1; }
}

if [ "$PART" -le 2 ]; then
	run() { # <side> <command>: with folders of its own
		local side=$1; shift
		env -i PATH="$PATH" HOME="$work/$side.home" XDG_CONFIG_HOME="$work/$side.home" XDG_CACHE_HOME="$work/$side.home" XDG_DATA_HOME="$work/$side.home" XDG_RUNTIME_DIR="$work/$side.home" TMPDIR="$work/$side.tmp" \
			GOCACHE="$(go env GOCACHE)" GOMODCACHE="$(go env GOMODCACHE)" GOPATH="$(go env GOPATH)" GORTEX_DAEMON_SOCKET="$work/$side.sock" GORTEX_DAEMON_PIDFILE="$work/$side.pid" GORTEX_DAEMON_LOGFILE="$work/$side.daemon.log" GORTEX_POTION_DOWNLOAD=0 "$@"
	}
	index() { # <side>: the side's own build indexes the repositories
		local side=$1 start=$SECONDS quiet=0 last=0 now pid r
		mkdir -p "$work/$side.home" "$work/$side.tmp"
		run "$side" "$work/$side" daemon start --backend-path "$work/$side.sqlite" --http-addr 127.0.0.1:7701 > "$work/$side.out" 2>&1 &
		for _ in $(seq 120); do curl -fsS -m 3 -o /dev/null http://127.0.0.1:7701/v1/health 2>/dev/null && break; sleep 1; done
		pid=$(pgrep -f "daemon start --backend-path $work/$side.sqlite" | tail -1)
		for r in mcp-go zap cobra project; do
			[ ! -d "$work/repos/$r" ] || (cd "$work/repos/$r" && run "$side" "$work/$side" track --loading-wait 40m "$work/repos/$r") > "$work/$side.track" 2>&1 || { tail -n 30 "$work/$side.track" "$work/$side.out"; return 1; }
		done
		while [ $quiet -lt 20 ] && [ $((SECONDS - start)) -lt 2700 ]; do # until the daemon uses less than a fifth of a processor for 20 s
			sleep 1
			now=$(awk '{print $14 + $15}' "/proc/$pid/stat" 2>/dev/null) || break
			if [ $((now - last)) -gt 20 ] || pgrep -P "$pid" > /dev/null; then quiet=0; else quiet=$((quiet + 1)); fi
			last=$now
		done
		(cd "$work/repos/project" && run "$side" "$work/$side" daemon stop) > /dev/null 2>&1
		for _ in $(seq 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
		echo "$side: index built in $((SECONDS - start)) s, $(stat -c %s "$work/$side.sqlite") bytes"
	}
	cat > "$work/reads_time_test.go" <<'GO'
package store_sqlite

import (
	"context"
	"encoding/json"
	"fmt"
	"hash/fnv"
	"iter"
	"math"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

var fixedRows = func(*Store) error { return nil }

// digest is the same for the same rows in any order; chain also depends on the order.
type digest struct {
	Rows       int
	Sum, Chain uint64
}

func (d *digest) add(values ...any) {
	h := fnv.New64a()
	for _, value := range values {
		_, _ = fmt.Fprint(h, value, "\x00")
	}
	d.Rows++
	d.Sum += h.Sum64()
	d.Chain = d.Chain*1099511628211 ^ h.Sum64()
}

func (d *digest) edge(e *graph.Edge) {
	d.add(e.From, e.To, e.Kind, e.FilePath, e.Line, e.Confidence, e.Origin)
}

func TestReadTimes(t *testing.T) {
	file := os.Getenv("READS_STORE")
	if file == "" {
		t.Skip("no store")
	}
	side, state := os.Getenv("READS_SIDE"), os.Getenv("READS_STATE")
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	start := time.Now()
	s, err := Open(file)
	must(err)
	s.stopCheckpointLoop()
	s.stopMaintenanceLane()
	fmt.Printf("  opened after %.0f s\n", time.Since(start).Seconds())
	defer func() { must(s.Close()) }()
	exec := func(query string, args ...any) {
		_, err := s.writerDB.Exec(query, args...)
		must(err)
	}
	switch state {
	case "measured": // what the daemon does by itself once a store has grown
		s.writeMu.Lock()
		err := s.refreshPlannerStatsLocked(context.Background())
		s.writeMu.Unlock()
		must(err)
	case "none":
		exec(`DELETE FROM sqlite_stat1`)
		must(fixedRows(s))
	case "small": // what a refresh wrote while the store held 120 edges
		rows := map[string]string{"edges_by_generation": "120 120 1", "edges_by_kind": "120 120", "edges_by_from_line_kind": "120 120 50 5 4", "edges_by_from_line": "120 120 50 5", "edges_by_kind_generation": "120 120 120"}
		if side == "merged" { // its keys have other columns
			rows = map[string]string{"edges_by_generation": "120 120", "edges_by_kind": "120 120 120", "edges_by_from_line_kind": "120 120 50 5 4 1 1"}
		}
		for index, stat := range rows {
			exec(`UPDATE sqlite_stat1 SET stat = ? WHERE idx = ?`, stat, index)
		}
	}
	exec(`ANALYZE sqlite_schema`)
	recycleStatsReadPool(s.db, s.writerDB)
	recycleStatsReadPool(s.WithReadContext(graph.WithBackgroundReadPool(context.Background())).readPool(), s.writerDB)
	texts := func(query string, args ...any) (out []string) {
		rows, err := s.db.Query(query, args...)
		must(err)
		defer rows.Close()
		for rows.Next() {
			var text string
			must(rows.Scan(&text))
			out = append(out, text)
		}
		must(rows.Err())
		return out
	}
	fmt.Println("  statistics", strings.Join(texts(`SELECT idx || ' ' || stat FROM sqlite_stat1 WHERE tbl = 'edges' ORDER BY idx`), "; "))
	repo := texts(`SELECT repo_prefix FROM nodes WHERE view_gen = 0 GROUP BY repo_prefix ORDER BY count(*) DESC LIMIT 1`)[0]
	var files []string
	data, err := os.ReadFile(os.Getenv("READS_FILES"))
	must(err)
	must(json.Unmarshal(data, &files))

	ctx, answers := context.Background(), map[string]digest{}
	show := func(name string, ms float64) { fmt.Printf("  TIME|%s|%s|%s|%.3f\n", side, state, name, ms) }
	since := func(start time.Time) float64 { return float64(time.Since(start).Microseconds()) / 1000 }
	// whole runs a read once for its answer and pages, then twice for the time.
	whole := func(name string, run func(d *digest) int) {
		var d digest
		run(&d)
		answers[name] = d
		best := math.MaxFloat64
		for range 2 {
			start := time.Now()
			if n := run(nil); n != d.Rows {
				t.Errorf("%s: %d rows, then %d", name, d.Rows, n)
			}
			best = min(best, since(start))
		}
		show(name, best)
	}
	seq := func(edges iter.Seq[*graph.Edge]) func(d *digest) int {
		return func(d *digest) int {
			n := 0
			for e := range edges {
				n++
				if d != nil {
					d.edge(e)
				}
			}
			return n
		}
	}
	pairs := func(d *digest, list [][2]string, err error) int {
		must(err)
		if d != nil {
			slices.SortFunc(list, func(a, b [2]string) int { return strings.Compare(a[0]+"\x00"+a[1], b[0]+"\x00"+b[1]) })
			for _, pair := range list {
				d.add(pair[0], pair[1])
			}
		}
		return len(list)
	}
	whole("coupling of the whole store", func(d *digest) int { list, err := s.RepoCouplingPairs(ctx); return pairs(d, list, err) })
	whole("coupling after a save of 50 files", func(d *digest) int {
		list, err := s.RepoCouplingPairsForFiles(ctx, files[:50])
		return pairs(d, list, err)
	})
	// each runs a read once per file for its answer, then up to three times for the time.
	each := func(name string, run func(d *digest, file string)) {
		var d digest
		times := make([]float64, len(files))
		for i, file := range files {
			run(&d, file)
			times[i] = math.MaxFloat64
			for range 3 {
				start := time.Now()
				run(nil, file)
				ms := since(start)
				times[i] = min(times[i], ms)
				if ms > 1500 {
					break
				}
			}
		}
		answers[name] = d
		sum := 0.0
		for _, ms := range times {
			sum += ms
		}
		slices.Sort(times)
		show(name+", sum", sum)
		show(name+", median", times[len(times)/2])
		show(name+", p95", times[len(times)*95/100])
		show(name+", max", times[len(times)-1])
	}
	each("coupling after a save of one file", func(d *digest, file string) {
		list, err := s.RepoCouplingPairsForFiles(ctx, []string{file})
		pairs(d, list, err)
	})
	scoped := func(rows iter.Seq[graph.ScopedEdgeRow]) func(d *digest) int {
		return func(d *digest) int {
			n := 0
			for row := range rows {
				n++
				if d != nil {
					d.edge(row.Edge)
				}
			}
			return n
		}
	}
	each("calls and imports of one file", func(d *digest, file string) {
		scoped(s.EdgesInScopeSeq(nil, []string{file}, graph.EdgeCalls, graph.EdgeImports))(d)
	})
	whole("calls of a repository", scoped(s.EdgesInScopeSeq([]string{repo}, nil, graph.EdgeCalls)))
	whole("members and implementations of a repository", scoped(s.EdgesInScopeSeq([]string{repo}, nil, graph.EdgeMemberOf, graph.EdgeImplements)))
	unresolved := func(change func(scan *graph.UnresolvedEdgeScan)) func(d *digest) int {
		return func(d *digest) int {
			scan, err := s.BeginUnresolvedEdgeScan(ctx)
			must(err)
			change(&scan)
			n := 0
			for after, done := int64(0), scan.HighWaterID == 0; !done; {
				page, err := s.ReadUnresolvedEdgePage(ctx, scan, after, 16*1024, 16<<20)
				must(err)
				for _, e := range page.Edges {
					n++
					if d != nil {
						d.edge(e)
					}
				}
				after, done = page.NextID, page.Exhausted
			}
			return n
		}
	}
	whole("unresolved links, all", unresolved(func(*graph.UnresolvedEdgeScan) {}))
	whole("unresolved links, one repository", unresolved(func(scan *graph.UnresolvedEdgeScan) {
		scan.ScopeAnchors, scan.ScopeFilter, scan.SkipTerminal = []string{repo}, true, true
	}))
	whole("unresolved links, imports of one repository", unresolved(func(scan *graph.UnresolvedEdgeScan) {
		scan.ScopeAnchors, scan.SourceOnly, scan.Kinds = []string{repo}, true, []graph.EdgeKind{graph.EdgeImports}
	}))
	whole("calls and references in pages", seq(graph.EdgesLightSeq(s.BindAnalysisPages(), graph.EdgeCalls, graph.EdgeReferences)))
	whole("imports in pages", seq(graph.EdgesLightSeq(s.BindAnalysisPages(), graph.EdgeImports)))
	whole("argument links in batches", func(d *digest) int {
		n := 0
		s.ScanEdgesByKindsBatched([]graph.EdgeKind{graph.EdgeArgOf, graph.EdgeValueFlow}, 2000, func(edges []*graph.Edge) bool {
			n += len(edges)
			if d != nil {
				for _, e := range edges {
					d.edge(e)
				}
			}
			return true
		})
		return n
	})
	if os.Getenv("READS_WRITE") != "" { // last, because it changes the store
		to := reservedGeneration(t, s, "copied")
		start := time.Now()
		counts, err := s.CopyPayloadGeneration(ctx, 0, to, repo)
		must(err)
		show("copy of a repository into a layer", since(start))
		answers["copy of a repository into a layer"] = digest{Rows: int(counts.Edges), Sum: uint64(counts.Nodes), Chain: uint64(counts.Rows)}
		for i, count := range []int{1, 1, 1, 20} {
			start := time.Now()
			nodes, edges := s.EvictFiles(files[i*20 : i*20+count])
			name := fmt.Sprintf("removal of %d files, no. %d", count, i+1)
			show(name, since(start))
			answers[name] = digest{Rows: edges, Sum: uint64(nodes)}
		}
	}
	data, err = json.Marshal(answers)
	must(err)
	must(os.WriteFile(os.Getenv("READS_OUT"), data, 0o644))
}
GO
	cat > "$work/fixed_rows_test.go" <<'GO'
package store_sqlite

import "context"

func init() {
	fixedRows = func(s *Store) error { return pinGenerationKeyStats(context.Background(), s.writerDB) }
}
GO
	cat > "$work/limit.py" <<'PY'
import collections, glob, json, sys
work = sys.argv[1]
runs, order = collections.defaultdict(list), []
for line in open(f'{work}/times.txt'):
    _, side, state, name, ms = line.strip().split('|')
    runs[state, name, side].append(float(ms))
    if (state, name) not in order:
        order.append((state, name))
mean = lambda *key: sum(runs[key]) / len(runs[key]) if runs.get(key) else None
bad = []
for state, name in order:
    main, following, merged = (mean(state, name, side) for side in ('main', 'following', 'merged'))
    if None in (main, following, merged):
        bad.append(f'{state}, {name}: a side is missing'); continue
    limit = .45 if name.startswith('coupling') and not name.endswith(('median', 'p95', 'max')) else 1.10
    small = main < 5 and merged < 5   # below 5 ms the clock decides
    over = merged > limit * main and not (small and limit > 1)
    counted = state != 'small'
    if over and counted:
        bad.append(f'{state}, {name}: {merged / main:.2f} of main')
    print(f"{'OVER ' if over else '     '} {state:9} {name:52} main {main:9.1f}  following {following:9.1f}  merged {merged:9.1f} ms | merged/main {merged / main:5.2f} (limit {limit if counted else 'none'}) | merged/following {merged / following if following else 0:5.2f}")
print('RESULT ok   every time within its limit' if not bad else 'RESULT BAD  ' + '; '.join(bad))
answers = {f.rsplit('/', 1)[1][8:-5]: json.load(open(f)) for f in sorted(glob.glob(f'{work}/answers-*.json'))}
first = None
wrong = 0
for run, got in answers.items():
    if first is None:
        first, base = run, got
    for name, a in got.items():
        b = base.setdefault(name, a)
        if (a['Rows'], a['Sum']) != (b['Rows'], b['Sum']):
            wrong += 1; print(f'RESULT BAD  {name}: {run} has {a["Rows"]} rows, {first} {b["Rows"]}; the rows differ')
        elif a['Chain'] != b['Chain']:
            print(f'  another order: {name}, {run} against {first}')
print(f'RESULT ok   the same rows in all {len(answers)} runs: ' + ', '.join(f'{n} {a["Rows"]}' for n, a in base.items()) if answers and not wrong else 'RESULT BAD  other rows')
sys.exit(bool(bad or wrong or not answers))
PY
	for side in merged main following; do # the merge first: it is the one that may not compile
		git worktree add -q --detach "$work/src-$side" "${!side}" || exit 1
		cp "$work/reads_time_test.go" "$work/src-$side/$store/"
		[ $side != merged ] || cp "$work/fixed_rows_test.go" "$work/src-$side/$store/"
		(cd "$work/src-$side" && go vet ./$store/ && go test -c -o reads.test ./$store/) || { echo "RESULT BAD  $side does not build"; exit 1; }
	done
	build release
	index release || { echo "RESULT BAD  no index"; exit 1; }
	python3 - "$work/release.sqlite" "$work/files.json" <<'PY'
import json, random, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
print('nodes, edges:', *c.execute('SELECT (SELECT count(*) FROM nodes), (SELECT count(*) FROM edges)').fetchone(), '| repositories:', c.execute('SELECT repo_prefix, count(*) FROM nodes WHERE view_gen = 0 GROUP BY 1 ORDER BY 2 DESC').fetchall())
most = [r[0] for r in c.execute("SELECT file_path FROM edges WHERE view_gen = 0 AND file_path <> '' GROUP BY 1 ORDER BY count(*) DESC, 1 LIMIT 10")]
files = [r[0] for r in c.execute("SELECT DISTINCT file_path FROM nodes WHERE view_gen = 0 AND file_path LIKE '%.go' ORDER BY 1") if r[0] not in most]
random.Random(7).shuffle(files)
json.dump(files[:200] + most, open(sys.argv[2], 'w'))
c.close()
PY
	df -BG --output=avail "$work" | tail -1
	sides='main following merged'; back='merged following main'
	[ "$PART" = 1 ] || { sides='merged following main'; back='main following merged'; }
	for side in $sides; do
		cp "$work/release.sqlite" "$work/copy-$side.sqlite"; [ ! -s "$work/release.sqlite-wal" ] || cp "$work/release.sqlite-wal" "$work/copy-$side.sqlite-wal"
	done
	measure() { # <side> <state> <run>
		echo "=== $1, statistics $2, run $3"
		(cd "$work/src-$1/$store" && READS_WRITE=${4:-} READS_SIDE=$1 READS_STATE=$2 READS_STORE="$work/copy-$1.sqlite" READS_FILES="$work/files.json" READS_OUT="$work/answers-$2-$3-$1.json" timeout 30m "$work/src-$1/reads.test" -test.timeout 29m -test.count=1 -test.v -test.run '^TestReadTimes$' > "$work/one.txt" 2>&1) || { echo "RESULT BAD  $1, $2"; grep -vE '^  TIME' "$work/one.txt" | tail -20 | cut -c1-600; bad=1; }
		grep -E '^  (opened|statistics)' "$work/one.txt" | cut -c1-900
		grep '^  TIME' "$work/one.txt" >> "$work/times.txt"
	}
	for side in $sides; do measure "$side" left 1; done
	for side in $back; do measure "$side" left 2; done
	for state in measured small none; do for side in $sides; do measure "$side" "$state" 1; done; done # the store keeps the rows that a state sets
	for side in $back; do measure "$side" measured 2 1; done
	sed -i 's/^  TIME/TIME/' "$work/times.txt"
	[ $bad = 0 ] && { python3 "$work/limit.py" "$work" || bad=1; }
	ls -l "$work"/copy-* | awk '{print $5, $9}'
	exit $bad
fi

cat > "$work/answers.py" <<'PY'
import collections, json, os, pathlib, queue, socket, subprocess, sys, threading, time

P, WINDOWS = pathlib.Path, os.name == 'nt'
QUIET = 6 if os.environ.get("MINI") else 30
MINI = bool(os.environ.get("MINI"))


def say(*a, **kw):
    print(*a, flush=True, **kw)


def percentile(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, len(xs) * p // 100)] if xs else float('nan')


def line(name, xs):
    return f'{name}: {len(xs)} calls, p50 {percentile(xs, 50):.3f} s, p95 {percentile(xs, 95):.3f} s, p99 {percentile(xs, 99):.3f} s, longest {max(xs, default=float("nan")):.3f} s'


class Session:
    """One agent: its own `gortex mcp` process, started in its worktree."""

    def __init__(self, daemon, cwd, name):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.errors = open(daemon.root / f'{name}.err', 'a')
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=self.errors, text=True, encoding='utf-8', bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        _, m = self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'load-check', 'version': '1'}}, 180)
        if 'result' not in m:
            sys.exit(f'{name}: no session: {m}')
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        for text in self.p.stdout:
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                self.replies.put(m)

    def send(self, m):
        self.p.stdin.write(json.dumps(m) + '\n')
        self.p.stdin.flush()

    def rpc(self, method, params, limit):
        self.n += 1
        start = time.perf_counter()
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, limit - (time.perf_counter() - start)))
            except queue.Empty:
                return time.perf_counter() - start, {'error': {'code': 0, 'message': f'no answer in {limit} s'}}
            if m['id'] == self.n:
                return time.perf_counter() - start, m

    def tool(self, name, **arguments):
        """(seconds, outcome, body): outcome is ok, given up, busy or error."""
        # The folder is named in every call: this program is the parent of all sessions and sits in none of the worktrees.
        seconds, m = self.rpc('tools/call', {'name': name, 'arguments': arguments, '_meta': {'cwd': self.cwd}}, 90)
        if 'error' in m:
            e = m['error']
            return seconds, 'busy' if e.get('code') == -32002 else 'given up' if e.get('code') in (0, -32001) or 'abandoned' in str(e) else 'error', e
        r = m['result']
        text = '\n'.join(c.get('text', '') for c in r.get('content', []))
        if r.get('isError'):
            return seconds, 'given up' if 'was abandoned' in text else 'error', text[:600]
        try:
            return seconds, 'ok', json.loads(text)
        except ValueError:
            return seconds, 'ok', text

    def changes(self):
        return self.tool('change', operation='detect', source={'scope': 'all'}, output={'format': 'json', 'max_bytes': 0})

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary, **extra):
        self.root, self.binary = root, binary
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for name in ('GOCACHE', 'GOMODCACHE', 'GOPATH'):
            self.env[name] = subprocess.run(['go', 'env', name], capture_output=True, text=True, check=True).stdout.strip()
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        home, tmp = str(root / 'home'), str(root / 'tmp')
        self.env.update({k: home for k in ('HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update({k: tmp for k in ('TMPDIR', 'TMP', 'TEMP')})
        self.env.update(GORTEX_DAEMON_SOCKET=str(root / 'd.sock'), GORTEX_DAEMON_PIDFILE=str(root / 'd.pid'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'), **extra)
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[core]\n\tautocrlf = false\n\tlongpaths = true\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n')
        self.log = root / 'stdout.txt'
        self.out = open(self.log, 'a')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(root / 'store.sqlite')], cwd=root, env=self.env,
                                  stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        start = time.time()
        while self.status() is None:
            if time.time() - start > 2400 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(1)

    def fail(self, why):
        say(why, '\n'.join(self.log.read_text(errors='replace').split('\n')[-25:]))
        sys.exit(1)

    def control(self, kind):
        if WINDOWS:
            return None
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(60)
        try:
            s.connect(str(self.root / 'd.sock'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'load-check'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def status(self):
        if not WINDOWS:
            return self.control('status')
        r = subprocess.run([self.binary, 'daemon', 'status', '--format', 'json'], cwd=self.root, env=self.env, capture_output=True, text=True, encoding='utf-8')
        try:
            return json.loads(r.stdout)
        except ValueError:
            return None

    def busy(self):
        """(processor seconds used so far, whether a child process runs)"""
        pid = self.p.pid
        if WINDOWS:
            ask = f"(Get-Process -Id {pid}).CPU; @(Get-CimInstance Win32_Process -Filter 'ParentProcessId={pid}').Count"
            r = subprocess.run(['powershell', '-NoProfile', '-Command', ask], capture_output=True, text=True).stdout.split()
            return (float(r[0].replace(',', '.')), int(r[1]) > 0) if len(r) == 2 else (0, True)
        ticks, children = 0, False
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = open(f'/proc/{x}/stat').read().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(x) == pid:
                ticks = int(f[11]) + int(f[12])
            children = children or (int(f[1]) == pid and f[0] != 'Z')
        return ticks / os.sysconf('SC_CLK_TCK'), children

    def ready(self, limit=5400, quiet=QUIET):
        """Waits until everything is indexed and the daemon has rested for a while."""
        start = rested = time.time()
        used, _ = self.busy()
        while time.time() - start < limit and self.p.poll() is None:
            time.sleep(3)
            before, (used, children) = used, self.busy()
            probe = {'ready': True, 'enriched': True} if WINDOWS else self.control('probe') or {}
            if used - before > .6 or children or not (probe.get('ready') and probe.get('enriched')):
                rested = time.time()
            if time.time() - rested > quiet:
                return
        self.fail('not ready in time')

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(300)
        except subprocess.TimeoutExpired:
            self.p.kill()
        self.out.close()


def git(daemon, cwd, *a):
    return subprocess.run(['git', *a], cwd=cwd, env=daemon.env, check=True, capture_output=True, text=True, encoding='utf-8').stdout


import collections, hashlib, re, shutil, sqlite3

mode, work, repos = sys.argv[1], P(sys.argv[2]).resolve(), P(sys.argv[3]).resolve()
OLD, FOLLOWING, MERGED = (str(P(x).resolve()) for x in sys.argv[4:7])
root, PROJECT = work / 'root', work / 'root' / 'repos' / 'project'
STORE, TREE = root / 'store.sqlite', root / 'repos' / 'tree'
FULL = dict(GORTEX_TOOLS='full', GORTEX_TOOLS_MODE='defer')
C = lambda x: json.dumps(x, sort_keys=True, ensure_ascii=False)


def fresh():
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    shutil.copytree(repos, root / 'repos', symlinks=True)


def track(d):
    for r in sorted((root / 'repos').iterdir(), key=lambda r: (r.name == 'project', r.name)):
        p = subprocess.run([d.binary, 'track', '--loading-wait', '60m', str(r)], cwd=r, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out)
        if p.returncode:
            d.fail(f'RESULT BAD  {r.name} could not be tracked')
    d.ready()


def questions(store, seen):
    """The fixed list of questions, chosen from the graph of the next version before any side is asked."""
    c = sqlite3.connect(f'file:{store}?mode=ro', uri=True)
    q = lambda s, *a: c.execute(s, a).fetchall()
    key = lambda x: hashlib.sha256(('questions|' + x).encode()).hexdigest()
    nodes = {i: (k, n, f) for i, k, n, f in q('SELECT id, kind, name, file_path FROM nodes WHERE view_gen = 0')}
    count = lambda kinds: {t: n for t, n in q(f"SELECT to_id, count(*) FROM edges WHERE view_gen = 0 AND kind IN ({','.join('?' * len(kinds))}) GROUP BY to_id", *kinds) if t in nodes}
    calls, refs = count(['calls']), count(['references', 'typed_as', 'implements', 'instantiates', 'extends', 'uses_type'])
    c.close()
    outside = ('external', 'stdlib', 'dep::', 'ext::')
    own = lambda i: nodes[i][2] and not i.startswith(outside)
    fn = [i for i in nodes if nodes[i][0] in ('function', 'method') and own(i)]
    ty = [i for i in nodes if nodes[i][0] in ('type', 'interface', 'class', 'struct') and own(i)]
    top = lambda L, by, n: sorted(L, key=lambda i: (-by.get(i, 0), i))[:n]
    rnd = lambda L, n: sorted(L, key=key)[:n]
    S = dict(top_functions=top(fn, calls, 30), called=rnd([i for i in fn if 1 <= calls.get(i, 0) <= 50], 60), uncalled=rnd([i for i in fn if not calls.get(i)], 15),
             top_types=top(ty, refs, 15), types=rnd([i for i in ty if refs.get(i)], 20), outside=top([i for i in nodes if not own(i)], calls, 8),
             fields=rnd([i for i in nodes if nodes[i][0] == 'field' and refs.get(i)], 10))
    Q = []
    add = lambda tool, view='main', **a: Q.append(dict(n=len(Q), view=view, tool=tool, args=dict(a, format='json')))

    def symbol(i, view='main', deep=True):
        add('find_usages', view, id=i, limit=100000, max_bytes=0)
        add('get_callers', view, id=i, depth=2, limit=20000, max_bytes=0)
        add('explain_change_impact', view, ids=i, limit=20000, max_bytes=0)
        if not deep:
            return
        add('get_dependents', view, id=i, depth=1, limit=20000, max_bytes=0)
        add('get_dependencies', view, id=i, depth=1, limit=20000, max_bytes=0)
        if nodes[i][0] in ('function', 'method'):
            add('get_call_chain', view, id=i, depth=2, limit=20000, max_bytes=0)
        else:
            add('find_implementations', view, id=i, max_bytes=0)
            add('get_class_hierarchy', view, id=i, depth=3, max_bytes=0)
    for g in S.values():
        for i in g:
            symbol(i)
    words = [nodes[i][1] for i in S['top_functions'][:10] + S['called'][:15] + S['types'][:10]] + ['store open', 'resolve cross file calls', 'worktree view generation', 'parse typescript interface',
             'write contention retry', 'contract boundary', 'http route handler', 'edge kinds', 'sqlite checkpoint', 'git blame', 'AnswersTop', 'scanPageRenamed']
    search = lambda view, w: add('search_symbols', view, query=w, limit=50, assist='off', max_bytes=0)
    for w in words:
        search('main', w)
    for w in ('func StubRest', 'INSERT INTO edges', 'TODO', 'unresolved::', 'context.WithTimeout'):
        add('search_text', query=w, limit=200)
    for f in rnd(sorted({nodes[i][2] for i in fn}), 25) + [seen + f for f in CHANGED]:
        add('get_file_summary', path=f, max_bytes=0)

    def contracts(view):
        for a in (dict(action='list'), dict(action='list', type='http'), dict(action='list', type='env'), dict(action='list', include_deps=True), dict(action='check')):
            add('contracts', view, limit=5000, max_bytes=0, **a)
    contracts('main')
    for k in ('hotspots', 'dead_code', 'cycles', 'health_score', 'bottlenecks', 'connectivity_health', 'resolution_outcomes', 'synthesizers'):
        add('analyze', kind=k, limit=500, max_bytes=0)
    stub = [i for i in nodes if i.endswith('stub.go::StubRest')]
    for view in ('worktree', 'ref'):
        for i in stub + S['top_functions'][:12] + S['called'][:20] + S['types'][:8]:
            symbol(i, view, False)
        for w in words[:20] + (['AnswersProbe'] if view == 'worktree' else []):
            search(view, w)
        contracts(view)
    say(f'  {len(Q)} questions:', ', '.join(f'{k} {v}' for k, v in collections.Counter(x['tool'] for x in Q).items()), '| groups', {k: len(v) for k, v in S.items()})
    return Q


CHANGED = ['internal/graph/stub.go', 'internal/graph/store_sqlite/answers_new.go', 'internal/graph/store_sqlite/call_ancestors.go']


def edits(d):
    """The same changes for every side, one after the other: lines that move, a function that gets another name and gets it back, a file that goes, a new file, then a commit."""
    def after(path, change):
        f = PROJECT / path
        f.write_text(change(f.read_text()))
        time.sleep(2)
        d.ready(quiet=6)
    def top(t):
        head, tail = re.split(r'(?<=\n\))\n\n|(?<=\nimport "strings")\n\n', t, maxsplit=1)  # after the imports
        return f'{head}\n\nfunc AnswersTop(id string) string {{ return StubRest(id) }}\n\n{tail}'
    after(CHANGED[0], top)
    user = next(f for f in sorted((PROJECT / 'internal/graph/store_sqlite').glob('*.go')) if re.search(r'^func projectionJSON\(', f.read_text(), re.M)).relative_to(PROJECT)
    after(user, lambda t: t.replace('func projectionJSON(', 'func scanPageRenamed(', 1))
    (PROJECT / CHANGED[1]).write_text('package store_sqlite\n\n// AnswersReader reads.\ntype AnswersReader struct{ s *Store }\n\nfunc (r *AnswersReader) Read(files []string) (string, bool) { return projectionJSON(files) }\n\nfunc NewAnswersReader(s *Store) *AnswersReader { return &AnswersReader{s: s} }\n')
    time.sleep(2)
    d.ready(quiet=6)
    after(user, lambda t: t.replace('func scanPageRenamed(', 'func projectionJSON(', 1))
    (PROJECT / CHANGED[2]).unlink(missing_ok=True)
    time.sleep(2)
    d.ready(quiet=6)
    git(d, PROJECT, 'add', '-A')
    git(d, PROJECT, 'commit', '-q', '-m', 'change')
    time.sleep(5)
    d.ready()


def tree(d):
    git(d, PROJECT, 'worktree', 'add', '-q', '--detach', str(TREE), 'HEAD')
    s = Session(d, TREE, 'tree')
    s.tool('search_symbols', query='StubRest', limit=5)
    d.ready()
    f = TREE / 'internal/graph/stub.go'
    f.write_text(f.read_text() + '\nfunc AnswersProbe(id string) string { return StubRest(id) }\n')
    (TREE / 'internal/graph/answers_probe.go').write_text('package graph\n\ntype AnswersStore struct{ ids []string }\n\nfunc (s *AnswersStore) Add(id string) { s.ids = append(s.ids, AnswersProbe(id)) }\n\nfunc NewAnswersStore() *AnswersStore { s := &AnswersStore{}; s.Add("stub::x"); return s }\n')
    for gone in (TREE / 'internal/graph').glob('stub_test.go'):
        gone.unlink()
    for _ in range(300):
        time.sleep(2)
        _, outcome, body = s.tool('search_symbols', query='AnswersProbe', limit=5, format='json')
        if outcome == 'ok' and '::AnswersProbe' in json.dumps(body):
            break
    else:
        d.fail('RESULT BAD  the change in the worktree is not seen')
    s.close()
    d.ready()


def ask(d, Q, out):
    S = {view: Session(d, TREE if view == 'worktree' else PROJECT, view) for view in ('main', 'worktree', 'ref')}

    def call(q):
        a = dict(q['args'])
        if q['view'] == 'ref':
            a['view'] = {'kind': 'git_ref', 'value': 'refs/heads/older'}
        s = S[q['view']]
        for tries in range(200):
            _, m = s.rpc('tools/call', {'name': q['tool'], 'arguments': a, '_meta': {'cwd': s.cwd}}, 300)
            r = m.get('result') or {}
            error = 'error' in m or bool(r.get('isError'))
            text = '\n'.join(c.get('text', '') for c in r.get('content', [])) or json.dumps(m.get('error') or r)
            # an answer that says itself that it isn't final yet is asked for again
            later = re.search('retry after|building|incomplete|busy|please retry|retriable', text) if error else re.search('"graph_freshness": *"pending"|"analysis_pending"', text)
            if not later or tries >= (180 if '"analysis_pending"' in text or q['view'] == 'ref' else 20):
                return error, text, tries
            time.sleep(5 if tries > 3 else 1)
    start = time.time()
    call(next(q for q in Q if q['view'] == 'ref'))  # the view of another commit is built when it is first asked for
    d.ready()
    call(next(q for q in Q if q['tool'] == 'analyze'))  # so is the analysis of the whole graph
    d.ready()
    begin = time.time()
    with open(out, 'w') as f:
        for q in Q:
            error, text, tries = call(q)
            f.write(json.dumps(dict(q, error=error, tries=tries, text=text)) + '\n')
    for s in S.values():
        s.close()
    say(f'  first answers after {begin - start:.0f} s, all {len(Q)} after {time.time() - begin:.0f} s')


def rows(store):
    """Every node and edge row as text, all columns, by layer: a counter of digests for each."""
    c = sqlite3.connect(f'file:{store}?mode=ro', uri=True)
    columns = lambda t: [r[1] for r in c.execute(f'PRAGMA table_xinfo({t})')]
    edge = 'from_id,to_id,kind,file_path,line,confidence,confidence_label,origin,tier,cross_repo,is_unresolved,resolve_terminal,resolve_terminal_reason,semantic_source,meta'
    if 'from_key' in columns('edges'):
        edge = '(SELECT text FROM symbol_ids WHERE key = from_key),(SELECT text FROM symbol_ids WHERE key = to_key),kind,(SELECT text FROM edge_paths WHERE key = file_key),' + edge.split('file_path,')[1]
    node = ','.join(f'"{n}"' for n in sorted(r[1] for r in c.execute('PRAGMA table_info(nodes)')) if n != 'view_gen')
    out, text = {}, {}
    for table, what in (('nodes', node), ('edges', edge)):
        for i, (layer,) in enumerate(c.execute(f'SELECT DISTINCT view_gen FROM {table} ORDER BY 1').fetchall()):
            seen = collections.Counter()
            for r in c.execute(f'SELECT {what} FROM {table} WHERE view_gen = ?', (layer,)):
                seen[hashlib.blake2b(repr(r).encode('utf-8', 'surrogatepass'), digest_size=9).digest()] += 1
            out[table, i] = seen
    c.close()
    return out


def show_rows(store, table, wanted, side):
    c = sqlite3.connect(f'file:{store}?mode=ro', uri=True)
    keyed = any(r[1] == 'from_key' for r in c.execute('PRAGMA table_xinfo(edges)'))
    edge = 'from_id,to_id,kind,file_path,line,confidence,confidence_label,origin,tier,cross_repo,is_unresolved,resolve_terminal,resolve_terminal_reason,semantic_source,meta'
    if keyed:
        edge = '(SELECT text FROM symbol_ids WHERE key = from_key),(SELECT text FROM symbol_ids WHERE key = to_key),kind,(SELECT text FROM edge_paths WHERE key = file_key),' + edge.split('file_path,')[1]
    node = ','.join(f'"{n}"' for n in sorted(r[1] for r in c.execute('PRAGMA table_info(nodes)')) if n != 'view_gen')
    shown = 0
    for r in c.execute(f'SELECT {edge if table == "edges" else node} FROM {table}'):
        if hashlib.blake2b(repr(r).encode('utf-8', 'surrogatepass'), digest_size=9).digest() in wanted:
            say(f'     only in {side}:', repr(r)[:420])
            shown += 1
            if shown == 4:
                break
    c.close()


# --- the comparison of the answers
def parse(t):
    try:
        return json.loads(t)
    except ValueError:
        return t


def walk(x, p=()):
    if isinstance(x, dict):
        for k, v in x.items():
            yield from walk(v, p + (k,))
    elif isinstance(x, list):
        for v in x:
            yield from walk(v, p + ('[]',))
    else:
        yield '.'.join(p), x


def strip(x, V, p=()):
    if isinstance(x, dict):
        return {k: strip(v, V, p + (k,)) for k, v in x.items() if '.'.join(p + (k,)) not in V}
    return [strip(v, V, p + ('[]',)) for v in x] if isinstance(x, list) else x


def unordered(x):
    if isinstance(x, dict):
        return {k: unordered(v) for k, v in x.items()}
    return sorted((unordered(v) for v in x), key=C) if isinstance(x, list) else x


def first_difference(a, b, p=''):
    if type(a) is type(b) and isinstance(a, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a or k not in b:
                return f'{p}.{k}: only on the {"right" if k not in a else "left"}: {C((b if k not in a else a)[k])[:200]}'
            if a[k] != b[k]:
                return first_difference(a[k], b[k], f'{p}.{k}')
    if type(a) is type(b) and isinstance(a, list):
        x, y = collections.Counter(map(C, a)), collections.Counter(map(C, b))
        left, right = list((x - y).elements()), list((y - x).elements())
        if left or right:
            return f'{p}[] ({len(a)}|{len(b)}): only left {len(left)} {left[:1]} | only right {len(right)} {right[:1]}'[:700]
        for i, (u, v) in enumerate(zip(a, b)):
            if u != v:
                return f'{p}[{i}] order: {C(u)[:120]} | {C(v)[:120]}'
    return f'{p}: {C(a)[:160]} | {C(b)[:160]}'


# a field is only left out if it names nothing: ids, names, files, lines and counts always stay
KEEP = re.compile(r'(^|\.)(id|name|file|file_path|path|line|start_line|end_line|kind|count|total\w*|from|to|symbol\w*|origin|tier|confidence\w*|signature)$')


def volatile(a, b):
    """Fields whose values differ between two runs of the same version, by tool."""
    V = collections.defaultdict(set)
    for n in a:
        x, y = parse(a[n]['text']), parse(b[n]['text'])
        if x == y or isinstance(x, str) or isinstance(y, str):
            continue
        gx, gy = collections.defaultdict(list), collections.defaultdict(list)
        for p, v in walk(x):
            gx[p].append(C(v))
        for p, v in walk(y):
            gy[p].append(C(v))
        for p in set(gx) | set(gy):
            if sorted(gx[p]) != sorted(gy[p]) and not KEEP.search(p):
                V[a[n]['tool']].add(p)
    return V


def compare(a, b, c, V):
    """a and c: two runs of the next version, b: the merge."""
    def clean(q):
        x = strip(parse(q['text']), V.get(q['tool'], ()))
        tag = x.pop('etag', None) if isinstance(x, dict) else None
        return x, tag  # a checksum of the whole answer: it only counts by itself if everything else is the same
    R, out = collections.Counter(), []
    for n in sorted(a):
        (x, ex), (y, ey), (z, ez) = clean(a[n]), clean(b[n]), clean(c[n])
        if a[n]['error'] != b[n]['error']:
            w = 'error on one side only' if a[n]['error'] == c[n]['error'] else 'differs, and so do two runs of the next version'
        elif x == y and (ex == ey or ex != ez):
            w = 'same'
        elif x == y:
            w = 'DIFFERENT'
        elif unordered(x) == unordered(y):
            w = 'other order, as between two runs of the next version' if x != z and unordered(x) == unordered(z) else 'ORDER DIFFERS'
        elif unordered(y) == unordered(z):
            w = 'same as the second run of the next version'
        elif unordered(x) != unordered(z):
            w = 'differs, and so do two runs of the next version'
        else:
            w = 'DIFFERENT'
        R[w] += 1
        if w not in ('same',):
            out.append((w, n, a[n]['view'], a[n]['tool'], json.dumps(a[n]['args'])[:150], first_difference(unordered(x), unordered(y)) if unordered(x) != unordered(y) else first_difference(x, y)))
    shown = collections.Counter()
    for o in sorted(out, key=lambda o: (o[0] not in ('DIFFERENT', 'error on one side only'), o[0] != 'ORDER DIFFERS', o[1])):
        shown[o[0], o[3]] += 1
        if shown[o[0], o[3]] <= (4 if o[0] in ('DIFFERENT', 'error on one side only', 'ORDER DIFFERS') else 1):
            say('  ', *o)
    return R


def main():
    sides = [('following', FOLLOWING), ('merged', MERGED), ('following again', FOLLOWING)]
    kept, Q = work / 'kept', None
    if mode == 'converted':
        fresh()
        d = Daemon(root, OLD)
        start = time.time()
        track(d)
        d.stop()
        say(f'  store of v0.64.14 after {time.time() - start - QUIET:.0f} s, {STORE.stat().st_size >> 20} MiB')
        for x in root.glob('d.*'):
            x.unlink()
        shutil.rmtree(kept, ignore_errors=True)
        root.rename(kept)
    answers, kinds = {}, {}
    for name, binary in sides:
        say(f'=== {name}')
        if mode == 'converted':
            shutil.rmtree(root, ignore_errors=True)
            shutil.copytree(kept, root, symlinks=True)
        else:
            fresh()
        start = time.time()
        d = Daemon(root, binary, **FULL)
        say(f'  answers after {time.time() - start:.1f} s')
        d.ready() if mode == 'converted' else track(d)
        say(f'  at rest after {time.time() - start - QUIET:.0f} s; files: ' + ', '.join(f'{f.name} {f.stat().st_size >> 20} MiB' for f in sorted(root.glob('store.sqlite*'))))
        if Q is None:
            c = sqlite3.connect(f'file:{STORE}?mode=ro', uri=True)
            seen = next(i for i, in c.execute("SELECT file_path FROM nodes WHERE view_gen = 0 AND file_path LIKE '%internal/graph/stub.go'"))[:-len(CHANGED[0])]
            c.close()
            Q = questions(STORE, seen)
        edits(d)
        tree(d)
        ask(d, Q, work / f'{name}.jsonl')
        d.ready()
        d.stop()
        lost = sum(len(re.findall('reindex writer gate contended|warmup resolve failed', f.read_text(errors='replace'))) for f in (d.log, root / 'daemon.log') if f.exists())
        if lost:
            say(f'RESULT BAD  {name}: the daemon gave up writing links ({lost} lines in its log)')
        answers[name] = {q['n']: q for q in map(json.loads, open(work / f'{name}.jsonl'))}
        kinds[name] = rows(STORE)
        for f in root.glob('store.sqlite*'):
            (work / name).mkdir(exist_ok=True)
            shutil.move(f, work / name / f.name)
    a, b, c = (answers[n] for n, _ in sides)
    say('=== errors: ' + ', '.join(f'{n} {sum(q["error"] for q in answers[n].values())}' for n, _ in sides) + ' of', len(a))
    V = volatile(a, c)
    say('left out, because they differ between two runs of the next version:', {k: sorted(v) for k, v in V.items()})
    R = compare(a, b, c, V)
    say('answers:', dict(R))
    wrong = R['DIFFERENT'] + R['error on one side only']
    say(f"RESULT {'BAD' if wrong else 'ok '}  {mode} store: {R['same']} of {len(a)} answers identical, {wrong} different, {R['ORDER DIFFERS']} with another order, the rest differs between two runs of the next version too")
    for key in sorted(set().union(*(set(k) for k in kinds.values())), key=str):
        x, y, z = (kinds[n].get(key, collections.Counter()) for n, _ in sides)
        n = lambda u, v: sum((u - v).values())
        say(f'  {key[0]}, layer {key[1]}: rows {sum(x.values())} | {sum(y.values())} | {sum(z.values())}; next against merge: only {n(x, y)} and {n(y, x)}; next against next: only {n(x, z)} and {n(z, x)}')
        if n(x, y) + n(y, x):
            show_rows(work / 'following' / 'store.sqlite', key[0], set(x - y) - set(x - z), 'the next version')
            show_rows(work / 'merged' / 'store.sqlite', key[0], set(y - x) - set(z - x), 'the merge')
    sys.exit(bool(wrong))


main()
PY
build merged # first: it is the one that may not compile
build following; build release
git -C "$work/repos/project" branch -f older HEAD~3
mode=converted; [ "$PART" = 3 ] || mode=fresh
mkdir -p "$work/small" # a small copy first, to find mistakes of the script early
cp -r "$work/repos/cobra" "$work/small/cobra" && git clone -q --no-hardlinks "$work/repos/project" "$work/small/project" && git -C "$work/small/project" checkout -q -B work $main || exit 1
(cd "$work/small/project" && git rm -q -r -- . ':!go.mod' ':!internal/graph' && git -c user.name=t -c user.email=t@example.invalid commit -q -m small && echo '// more' >> internal/graph/ids_small.go; echo 'package graph' > internal/graph/ids_small.go; for i in 1 2 3; do echo "// $i" >> internal/graph/ids_small.go; git add -A; git -c user.name=t -c user.email=t@example.invalid commit -q -m "$i"; done; git branch -f older HEAD~3)
MINI=1 timeout 40m python3 "$work/answers.py" $mode "$work/s" "$work/small" "$work/release" "$work/following" "$work/merged" > "$work/small.txt" 2>&1; code=$?
grep -E '^(RESULT|answers:|=== )|questions:|DIFFERENT|DIFFERS|only in|layer' "$work/small.txt" | sed 's/^/small project: /' | cut -c1-700 | head -60
grep -q '^answers:' "$work/small.txt" || { echo "RESULT BAD  the small project, code $code"; tail -40 "$work/small.txt" | cut -c1-600; exit 1; }
rm -rf "$work/s" "$work/small"
df -BG --output=avail "$work" | tail -1
python3 "$work/answers.py" $mode "$work/a" "$work/repos" "$work/release" "$work/following" "$work/merged" 2>&1 | cut -c1-900
exit "${PIPESTATUS[0]}"
