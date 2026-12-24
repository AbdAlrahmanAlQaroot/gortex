#!/bin/bash
# Benchmark check for the row-id window change of the paged edge reads.
# Runs in a full clone at the branch head (HEAD is the check commit on top of
# it). It copies the main versions of the two paged reads into the package
# under new names, so the old and the new path run in one test binary on the
# same store, alternating, and must return the same rows in the same order.
#
# Run it with one part: the normal size first, then the 10x size, each with
# its own time limit (about 40 minutes in all on 4 CPUs and 16 GB).
set -euo pipefail
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g -fno-strict-aliasing}" CGO_CXXFLAGS="${CGO_CXXFLAGS:--O2 -g -fno-strict-aliasing}"
[ "${PART:-1}" = 1 ] || { echo "one part only; part ${PART} has nothing to do"; exit 0; }
head=$(git rev-parse HEAD^)
git fetch -q origin main 2>/dev/null || true
base=$(git merge-base "$head" origin/main)
echo "branch head $head, main base $base"
pkg=internal/graph/store_sqlite

extract() { # <commit> <file> <first line prefix>
	git show "$1:$2" | awk -v start="$3" 'index($0, start) == 1 { p = 1 } p { print } p && /^}$/ { exit }'
}
old_seq=$(extract "$base" $pkg/analysis_projection.go 'func (s *Store) edgesLightSeqPages(')
old_page=$(extract "$base" $pkg/unresolved_pages.go 'func (s *Store) ReadUnresolvedEdgePage(')
new_seq=$(extract "$head" $pkg/analysis_projection.go 'func (s *Store) edgesLightSeqPages(')
new_page=$(extract "$head" $pkg/unresolved_pages.go 'func (s *Store) ReadUnresolvedEdgePage(')
[ -n "$old_seq" ] && [ -n "$old_page" ] || { echo "the main versions were not found"; exit 1; }
[ "$old_seq" != "$new_seq" ] && [ "$old_page" != "$new_page" ] || { echo "the branch does not change the two reads; nothing to compare"; exit 1; }
{
	printf 'package store_sqlite\n\nimport (\n\t"context"\n\t"iter"\n\n\t"github.com/zzet/gortex/internal/graph"\n)\n\n'
	printf '// Copied from %s by the check script.\n\n' "$base"
	printf '%s\n\n' "${old_seq/func (s \*Store) edgesLightSeqPages(/func (s *Store) checkOldEdgesLightSeqPages(}"
	printf '%s\n' "${old_page/func (s \*Store) ReadUnresolvedEdgePage(/func (s *Store) checkOldReadUnresolvedEdgePage(}"
} > $pkg/zz_check_old_paths_test.go
cat > $pkg/zz_check_edge_windows_test.go <<'GO_EOF'
package store_sqlite

import (
	"context"
	"fmt"
	"hash/fnv"
	"math/rand"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

// TestCheckEdgeRowIDWindows compares the paged edge reads of this branch with
// the ones of its main base (checkOld*, copied from main by check.sh) on one
// store size. It is a benchmark check, not a unit test: it runs only when
// CHECK_SIZE is set.
func TestCheckEdgeRowIDWindows(t *testing.T) {
	size := os.Getenv("CHECK_SIZE")
	if size == "" {
		t.Skip("CHECK_SIZE is not set")
	}
	t.Setenv("GORTEX_SQLITE_LAZY_INDEXES", "off")
	nodes := checkEnvInt("CHECK_NODES", 150_000)
	edges := checkEnvInt("CHECK_EDGES", 800_000)
	rounds := checkEnvInt("CHECK_ROUNDS", 8)
	budget := time.Duration(checkEnvInt("CHECK_BUDGET_SEC", 600)) * time.Second
	dir := os.Getenv("CHECK_DIR")
	if dir == "" {
		dir = t.TempDir()
	}
	path := filepath.Join(dir, "edges-"+size+".sqlite")
	_ = os.Remove(path)

	built := time.Now()
	checkBuildEdgeStore(t, path, nodes, edges)
	fmt.Printf("INFO %s: built %d nodes, %d edges in %s\n", size, nodes, edges, time.Since(built).Round(time.Second))

	type scenario struct {
		name string
		run  func(s *Store, old bool) checkRun
	}
	lightSeq := func(kinds ...graph.EdgeKind) func(*Store, bool) checkRun {
		return func(s *Store, old bool) checkRun {
			paged := s.BindAnalysisPages().(*Store)
			if old {
				return checkMeasureSeq(s, paged.checkOldEdgesLightSeqPages(kinds...))
			}
			return checkMeasureSeq(s, paged.EdgesLightSeq(kinds...))
		}
	}
	unresolvedWalk := func(anchors []string) func(*Store, bool) checkRun {
		return func(s *Store, old bool) checkRun {
			return checkMeasureUnresolvedWalk(t, s, anchors, old)
		}
	}
	scenarios := []scenario{
		{"common-kind", lightSeq(graph.EdgeCalls)},
		{"rare-kind", lightSeq(graph.EdgeImplements)},
		{"all-kinds", lightSeq(graph.EdgeCalls, graph.EdgeReferences, graph.EdgeImports, graph.EdgeImplements)},
		{"unresolved-walk", unresolvedWalk(nil)},
		{"unresolved-walk-one-repo", unresolvedWalk([]string{checkSmallRepo})},
	}

	type samples struct{ warmOld, warmNew, openOld, openNew []checkRun }
	results := make([]samples, len(scenarios))
	reference := make([]*checkRun, len(scenarios))
	equal := func(i int, mode string, run checkRun) {
		if reference[i] == nil {
			r := run
			reference[i] = &r
			return
		}
		ref := reference[i]
		if run.rows != ref.rows || run.hash != ref.hash || run.pages != ref.pages {
			fmt.Printf("RESULT %s %s: rows equal no (%s: %d rows hash %x pages %d, first run %d rows hash %x pages %d)\n",
				size, scenarios[i].name, mode, run.rows, run.hash, run.pages, ref.rows, ref.hash, ref.pages)
			t.Fatalf("%s %s: the two paths returned different rows", size, scenarios[i].name)
		}
	}

	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	// One untimed pass of each scenario warms the page cache and checks equality.
	for i, sc := range scenarios {
		equal(i, "warm-up old", sc.run(s, true))
		equal(i, "warm-up new", sc.run(s, false))
	}

	measured := time.Now()
	done := 0
	var last time.Duration
	for r := 0; r < rounds; r++ {
		if r >= 2 && time.Since(measured)+last > budget {
			break
		}
		roundStart := time.Now()
		// Alternate the order per round (old, new, new, old, ...).
		order := []bool{true, false}
		if r%4 == 1 || r%4 == 2 {
			order = []bool{false, true}
		}
		for i, sc := range scenarios {
			for _, old := range order {
				run := sc.run(s, old)
				equal(i, "warm", run)
				if old {
					results[i].warmOld = append(results[i].warmOld, run)
				} else {
					results[i].warmNew = append(results[i].warmNew, run)
				}
			}
		}
		for i, sc := range scenarios {
			for _, old := range order {
				if err := s.Close(); err != nil {
					t.Fatal(err)
				}
				if s, err = Open(path); err != nil {
					t.Fatal(err)
				}
				run := sc.run(s, old)
				equal(i, "reopened", run)
				if old {
					results[i].openOld = append(results[i].openOld, run)
				} else {
					results[i].openNew = append(results[i].openNew, run)
				}
			}
		}
		done++
		last = time.Since(roundStart)
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	note := ""
	if done < rounds {
		note = fmt.Sprintf(", rounds %d of %d (time limit)", done, rounds)
	}
	for i, sc := range scenarios {
		r := results[i]
		fmt.Printf("RESULT %s %s: old %s ms, new %s ms (reopened: old %s ms, new %s ms), rows %d, rows equal yes%s\n",
			size, sc.name, checkMedianMS(r.warmOld), checkMedianMS(r.warmNew), checkMedianMS(r.openOld), checkMedianMS(r.openNew),
			reference[i].rows, note)
		fmt.Printf("DETAIL %s %s: longest read between rows old %s ms, new %s ms; read transactions old %d, new %d; pages %d\n",
			size, sc.name, checkMaxGapMS(r.warmOld), checkMaxGapMS(r.warmNew), checkMedianTxns(r.warmOld), checkMedianTxns(r.warmNew),
			reference[i].pages)
	}
}

const (
	checkRepos     = 20
	checkSmallRepo = "r19"
)

type checkRun struct {
	elapsed time.Duration
	maxGap  time.Duration // the longest wait for the next row or page
	rows    int
	pages   int
	hash    uint64
	txns    int64
}

func checkEnvInt(name string, fallback int) int {
	if v, err := strconv.Atoi(os.Getenv(name)); err == nil && v > 0 {
		return v
	}
	return fallback
}

// checkRepo spreads symbols over 19 even repositories and one small one that
// holds about half a percent of them.
func checkRepo(i int) string {
	if i%200 == 0 {
		return checkSmallRepo
	}
	return fmt.Sprintf("r%02d", i%(checkRepos-1))
}

func checkNodeID(i int) (id, file, repo string) {
	repo = checkRepo(i)
	file = fmt.Sprintf("%s/pkg%03d/file%04d.go", repo, (i/40)%500, i/40)
	return file + "::Sym" + strconv.Itoa(i), file, repo
}

// checkBuildEdgeStore writes the fixture in bulk windows: calls 55%,
// references 25%, imports 12%, unresolved calls 7.9% (one in fifty with a
// bare target), implements 0.1%. A jump
// of the edge id sequence between the two halves leaves a gap of many
// row-id windows, and deleted blocks leave smaller gaps, as churn does.
func checkBuildEdgeStore(t *testing.T, path string, nodeCount, edgeCount int) {
	t.Helper()
	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if err := s.Close(); err != nil {
			t.Fatal(err)
		}
	}()
	const batch = 50_000
	s.BeginBulkLoad()
	for start := 0; start < nodeCount; start += batch {
		var chunk []*graph.Node
		for i := start; i < min(nodeCount, start+batch); i++ {
			id, file, repo := checkNodeID(i)
			chunk = append(chunk, &graph.Node{ID: id, Kind: graph.KindFunction, Name: "Sym" + strconv.Itoa(i), FilePath: file, RepoPrefix: repo})
		}
		s.AddBatch(chunk, nil)
	}
	rng := rand.New(rand.NewSource(7))
	writeEdges := func(from, to int) {
		for start := from; start < to; start += batch {
			var chunk []*graph.Edge
			for i := start; i < min(to, start+batch); i++ {
				src, file, _ := checkNodeID(rng.Intn(nodeCount))
				dst, _, _ := checkNodeID(rng.Intn(nodeCount))
				e := &graph.Edge{From: src, To: dst, FilePath: file, Line: i + 1}
				switch p := rng.Intn(1000); {
				case p < 550:
					e.Kind = graph.EdgeCalls
				case p < 800:
					e.Kind = graph.EdgeReferences
				case p < 920:
					e.Kind = graph.EdgeImports
				case p < 999:
					e.Kind = graph.EdgeCalls
					// Mostly repository-qualified targets, so a scoped walk of
					// the small repository keeps few rows.
					if i%50 == 0 {
						e.To = "unresolved::Name" + strconv.Itoa(i%5000)
					} else {
						e.To = checkRepo(rng.Intn(nodeCount)) + "::unresolved::Name" + strconv.Itoa(i%5000)
					}
				default:
					e.Kind = graph.EdgeImplements
				}
				chunk = append(chunk, e)
			}
			s.AddBatch(nil, chunk)
		}
	}
	writeEdges(0, edgeCount/2)
	if err := s.FlushBulk(); err != nil {
		t.Fatal(err)
	}
	if _, err := s.writerDB.Exec(`UPDATE sqlite_sequence SET seq = seq + ? WHERE name = 'edges'`, 80*edgeRowIDScanWindow); err != nil {
		t.Fatal(err)
	}
	s.BeginBulkLoad()
	writeEdges(edgeCount/2, edgeCount)
	if err := s.FlushBulk(); err != nil {
		t.Fatal(err)
	}
	// About 5% churn: a 5,000-id block deleted every 100,000 ids.
	if _, err := s.writerDB.Exec(`DELETE FROM edges WHERE id % 100000 < 5000`); err != nil {
		t.Fatal(err)
	}
	// The lazy indexes a running daemon builds in the background, built here
	// up front so the plans match a live store (the builder is off).
	for _, ddl := range []string{edgesByFileGenerationIndexDDL, edgesByKindGenerationIndexDDL, `PRAGMA analysis_limit = 2000; ANALYZE`} {
		if _, err := s.writerDB.Exec(ddl); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.writerDB.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`); err != nil {
		t.Fatal(err)
	}
}

func checkEdgeHash(h interface{ Write([]byte) (int, error) }, e *graph.Edge) {
	_, _ = fmt.Fprintf(h, "%s\x00%s\x00%s\x00%s\x00%d\n", e.From, e.To, e.Kind, e.FilePath, e.Line)
}

func checkMeasureSeq(s *Store, seq func(func(*graph.Edge) bool)) checkRun {
	h := fnv.New64a()
	before := s.readGate.readTxns.Load()
	start := time.Now()
	prev := start
	var run checkRun
	for e := range seq {
		now := time.Now()
		if gap := now.Sub(prev); gap > run.maxGap {
			run.maxGap = gap
		}
		prev = now
		run.rows++
		checkEdgeHash(h, e)
	}
	run.elapsed = time.Since(start)
	run.hash = h.Sum64()
	run.txns = s.readGate.readTxns.Load() - before
	return run
}

// checkMeasureUnresolvedWalk reads the whole frontier the way the resolver
// does: pages of 2048 rows or 16 MiB. Page boundaries are part of the hash.
func checkMeasureUnresolvedWalk(t *testing.T, s *Store, anchors []string, old bool) checkRun {
	t.Helper()
	ctx := context.Background()
	h := fnv.New64a()
	before := s.readGate.readTxns.Load()
	start := time.Now()
	scan, err := s.BeginUnresolvedEdgeScan(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(anchors) > 0 {
		scan.ScopeFilter, scan.ScopeAnchors = true, anchors
	}
	var run checkRun
	var after int64
	for {
		pageStart := time.Now()
		var page graph.UnresolvedEdgePage
		if old {
			page, err = s.checkOldReadUnresolvedEdgePage(ctx, scan, after, 2048, 16<<20)
		} else {
			page, err = s.ReadUnresolvedEdgePage(ctx, scan, after, 2048, 16<<20)
		}
		if err != nil {
			t.Fatal(err)
		}
		if gap := time.Since(pageStart); gap > run.maxGap {
			run.maxGap = gap
		}
		run.pages++
		_, _ = fmt.Fprintf(h, "page %d %d %t\n", len(page.Edges), page.NextID, page.Exhausted)
		for _, e := range page.Edges {
			run.rows++
			checkEdgeHash(h, e)
		}
		if page.Exhausted || page.NextID <= after {
			break
		}
		after = page.NextID
	}
	run.elapsed = time.Since(start)
	run.hash = h.Sum64()
	run.txns = s.readGate.readTxns.Load() - before
	return run
}

func checkMedianMS(runs []checkRun) string {
	if len(runs) == 0 {
		return "n/a"
	}
	d := make([]time.Duration, len(runs))
	for i, r := range runs {
		d[i] = r.elapsed
	}
	sort.Slice(d, func(i, j int) bool { return d[i] < d[j] })
	m := d[len(d)/2]
	if len(d)%2 == 0 {
		m = (d[len(d)/2-1] + d[len(d)/2]) / 2
	}
	return strconv.FormatFloat(float64(m)/float64(time.Millisecond), 'f', 1, 64)
}

func checkMaxGapMS(runs []checkRun) string {
	var m time.Duration
	for _, r := range runs {
		m = max(m, r.maxGap)
	}
	return strconv.FormatFloat(float64(m)/float64(time.Millisecond), 'f', 1, 64)
}

func checkMedianTxns(runs []checkRun) int64 {
	if len(runs) == 0 {
		return 0
	}
	n := make([]int64, len(runs))
	for i, r := range runs {
		n[i] = r.txns
	}
	sort.Slice(n, func(i, j int) bool { return n[i] < n[j] })
	return n[len(n)/2]
}
GO_EOF
gofmt -w $pkg/zz_check_old_paths_test.go $pkg/zz_check_edge_windows_test.go
go version; nproc; (free -g 2>/dev/null || true) | head -2

work=${RUNNER_TEMP:-$(mktemp -d)}/edge-windows
mkdir -p "$work"
go test -c -o "$work/store.test" ./$pkg/
listed=$(cd "$pkg" && "$work/store.test" -test.list '^TestCheckEdgeRowIDWindows$')
echo "tests listed: ${listed:-none}"
[ "$listed" = TestCheckEdgeRowIDWindows ] || { echo "RESULT setup: the check test is not in the test binary"; exit 1; }

run_size() { # <name> <nodes> <edges> <measure seconds> <timeout>
	echo "== $1: $2 nodes, $3 edges"
	set +e
	CHECK_SIZE=$1 CHECK_NODES=$2 CHECK_EDGES=$3 CHECK_ROUNDS=8 CHECK_BUDGET_SEC=$4 CHECK_DIR="$work" \
		bash -c 'cd "$1" && shift && exec "$@"' _ "$pkg" "$work/store.test" -test.run '^TestCheckEdgeRowIDWindows$' -test.v -test.count=1 -test.timeout "$5" > "$work/$1.log" 2>&1
	status=$?
	set -e
	grep -E '^(RESULT|DETAIL|INFO) |^(=== RUN|--- (PASS|FAIL|SKIP)|ok |FAIL|PASS$|testing: )|^\s+zz_check' "$work/$1.log" || true
	grep -q '^RESULT ' "$work/$1.log" || { echo "no RESULT line; last 60 lines of the log:"; tail -n 60 "$work/$1.log"; [ $status -ne 0 ] || { echo "RESULT $1: no result although the test exited 0"; status=3; }; }
	rm -f "$work"/edges-"$1".sqlite*
	if [ $status -ne 0 ]; then
		tail -n 40 "$work/$1.log"
		grep -q '^RESULT .*rows equal no' "$work/$1.log" || echo "RESULT $1: failed before a result (exit $status)"
		return 1
	fi
}

fail=0
run_size normal 150000 800000 420 12m || fail=1
run_size large 1500000 8000000 1020 26m || fail=1
exit $fail
