#!/usr/bin/env bash
# The edges of a file are read through its nodes instead of edges_by_file.
# Part 1: tests, vet, lint, and the new test without the change.
# Part 2: both ways over every file of an index of this repository, then the times.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
before=df24332044fa30cf214e8c787493a41ec8e32d1e
code=internal/graph/store_sqlite/scoped_projection.go
work=${RUNNER_TEMP:-/tmp}/edges
mkdir -p "$work"
bad=0
step() {
	local name=$1 log start=$SECONDS rc
	shift
	log=$(mktemp)
	"$@" > "$log" 2>&1
	rc=$?
	if [ $rc = 0 ]; then echo "RESULT ok   $name ($((SECONDS - start)) s)"; else echo "RESULT BAD  $name: exit $rc ($((SECONDS - start)) s)"; bad=1; fi
	grep -E '^(--- FAIL|FAIL|ok|panic)' "$log" | head -n 40
	[ $rc = 0 ] || tail -n 150 "$log"
}
uncounted=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')

if [ "${PART:?}" = 1 ]; then
	step 'format' bash -c "test -z \"\$(gofmt -l internal/graph/store_sqlite | tee /dev/stderr)\""
	step 'vet' go vet ./internal/graph/store_sqlite/ ./internal/resolver/ ./internal/indexer/
	step 'scoped reads with the race detector' go test "${uncounted[@]}" -count=1 -run 'Scoped|EdgesInScope|FileLocation|Frontier' ./internal/graph/store_sqlite/ ./internal/graph/ ./internal/resolver/
	cp $code "$work/new.go"
	git show $before:$code > $code
	log=$(go test -count=1 -run 'TestScopedFileEdgesVisitNoOtherLayer|TestScopedFileEdgesFollowTheirSourceNode|TestScopedEdgeProjectionPlanStaysInsideRequestedFiles' -v ./internal/graph/store_sqlite/ 2>&1)
	echo "$log" | grep -E '^--- |steps with|undefined|^FAIL|^ok'
	if echo "$log" | grep -q '^--- FAIL: TestScopedFileEdgesVisitNoOtherLayer'; then echo 'RESULT ok   the new test fails without the change'; else echo 'RESULT BAD  the new test does not fail without the change'; bad=1; fi
	cp "$work/new.go" $code
	step 'store package' go test -count=1 -timeout 40m ./internal/graph/...
	step 'resolver package' go test -count=1 -timeout 40m ./internal/resolver/
	step 'derived step, saves and worktree builds' go test -count=1 -timeout 40m -run 'Derived|Framework|External|Capability|EditDelta|WorkingTree|Incremental' ./internal/indexer/
	lint() { go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./internal/graph/...; }
	step 'lint' lint
	exit $bad
fi

cat > internal/graph/store_sqlite/file_edges_compare_test.go <<'GO'
package store_sqlite

import (
	"database/sql"
	"fmt"
	"iter"
	"math/rand"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

// The way before the change, copied from it.
func byFileIndexQuery(repoPrefixes, filePaths []string, kind string, viewGen int64) (string, []any) {
	filesJSON, _ := projectionJSON(filePaths)
	reposJSON, _ := projectionJSON(repoPrefixes)
	return `WITH requested_files(file_path) AS (SELECT CAST(value AS TEXT) FROM json_each(?)), requested_repos(repo_prefix) AS (SELECT CAST(value AS TEXT) FROM json_each(?))` +
		` SELECT e.id, ` + lookupQualifiedEdgeCols +
		` FROM requested_files AS f CROSS JOIN edges AS e INDEXED BY edges_by_file CROSS JOIN nodes AS n` +
		` WHERE e.file_path = f.file_path AND e.kind = ? AND n.id = e.from_id AND n.file_path = e.file_path` +
		` AND n.repo_prefix IN (SELECT repo_prefix FROM requested_repos)` +
		` AND e.view_gen = ? AND n.view_gen = e.view_gen AND e.id > ? AND e.id <= ? ORDER BY e.id LIMIT ?`, []any{filesJSON, reposJSON, kind, viewGen}
}

func namesOwnFile(t testing.TB, s *Store, repoPrefixes, filePaths, kinds []string, maxID int64) bool {
	filesJSON, _ := projectionJSON(filePaths)
	kindsJSON, _ := projectionJSON(kinds)
	reposJSON, _ := projectionJSON(repoPrefixes)
	var own bool
	if err := s.db.QueryRow(`WITH requested_files(file_path) AS (SELECT CAST(value AS TEXT) FROM json_each(?)), requested_kinds(kind) AS (SELECT CAST(value AS TEXT) FROM json_each(?)), requested_repos(repo_prefix) AS (SELECT CAST(value AS TEXT) FROM json_each(?))`+
		` SELECT NOT EXISTS (SELECT 1 FROM requested_files AS f CROSS JOIN nodes AS n INDEXED BY nodes_by_file CROSS JOIN edges AS e INDEXED BY edges_by_from`+
		` WHERE n.file_path = f.file_path AND e.from_id = n.id AND e.kind IN (SELECT kind FROM requested_kinds) AND n.repo_prefix IN (SELECT repo_prefix FROM requested_repos)`+
		` AND n.view_gen = ? AND e.view_gen = n.view_gen AND e.id <= ? AND e.file_path <> n.file_path LIMIT 1)`, filesJSON, kindsJSON, reposJSON, s.viewGen, maxID).Scan(&own); err != nil {
		t.Fatal(err)
	}
	return own
}

func edgesBefore(t testing.TB, s *Store, repos, files []string, kinds ...graph.EdgeKind) iter.Seq[graph.ScopedEdgeRow] {
	return func(yield func(graph.ScopedEdgeRow) bool) {
		values, _ := scopedKindValues(kinds)
		maxID, err := s.edgeGenerationHighWater()
		if err != nil {
			t.Fatal(err)
		}
		own := namesOwnFile(t, s, repos, files, values, maxID)
		for _, kind := range values {
			query, args := byFileIndexQuery(repos, files, kind, s.viewGen)
			if !own {
				query, args, _ = scopedEdgeSourceProjectionQuery(repos, files, kind, s.viewGen, "")
			}
			if !s.streamScopedFileEdges(query, args, maxID, yield) {
				return
			}
		}
	}
}

func strs(t testing.TB, db *sql.DB, query string, args ...any) (out []string) {
	rows, err := db.Query(query, args...)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	for rows.Next() {
		var v string
		if err := rows.Scan(&v); err != nil {
			t.Fatal(err)
		}
		out = append(out, v)
	}
	if err := rows.Err(); err != nil {
		t.Fatal(err)
	}
	return out
}

func openIndex(t *testing.T) (*Store, []string, []string) {
	path := os.Getenv("FILE_EDGES_STORE")
	if path == "" {
		t.Skip("no store")
	}
	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	s.stopCheckpointLoop()
	s.stopMaintenanceLane()
	repos := strs(t, s.db, `SELECT DISTINCT repo_prefix FROM nodes WHERE view_gen = 0`)
	files := strs(t, s.db, `SELECT DISTINCT file_path FROM nodes WHERE view_gen = 0 AND file_path <> ''`)
	return s, repos, files
}

func TestCompareWaysOverAllFiles(t *testing.T) {
	s, repos, files := openIndex(t)
	kinds := strs(t, s.db, `SELECT DISTINCT kind FROM edges WHERE view_gen = 0 ORDER BY kind`)
	fmt.Printf("%d files, %d kinds, repositories %q\n", len(files), len(kinds), repos)

	fmt.Println("\nedges by kind: all | without a source node | name no file | name another file than their source node's")
	rows, err := s.db.Query(`SELECT e.kind, count(*), sum(n.id IS NULL), sum(n.id IS NOT NULL AND e.file_path = '' AND n.file_path <> ''), sum(n.id IS NOT NULL AND e.file_path <> '' AND e.file_path <> n.file_path)
		FROM edges AS e LEFT JOIN nodes AS n ON n.id = e.from_id AND n.view_gen = e.view_gen WHERE e.view_gen = 0 GROUP BY e.kind ORDER BY e.kind`)
	if err != nil {
		t.Fatal(err)
	}
	var odd []string
	for rows.Next() {
		var kind string
		var all, orphan, none, other int
		if err := rows.Scan(&kind, &all, &orphan, &none, &other); err != nil {
			t.Fatal(err)
		}
		fmt.Printf("  %-24s %9d %9d %9d %9d\n", kind, all, orphan, none, other)
		if none+other > 0 {
			odd = append(odd, kind)
		}
	}
	_ = rows.Close()
	for _, kind := range odd {
		for _, x := range strs(t, s.db, `SELECT e.from_id || ' (' || n.file_path || ') -> ' || e.to_id || ' names ' || e.file_path FROM edges AS e JOIN nodes AS n ON n.id = e.from_id AND n.view_gen = e.view_gen WHERE e.view_gen = 0 AND e.kind = ? AND e.file_path <> n.file_path LIMIT 3`, kind) {
			fmt.Println("    ", kind, "|", x)
		}
	}

	maxID, err := s.edgeGenerationHighWater()
	if err != nil {
		t.Fatal(err)
	}
	ids := func(query string, args []any) []string {
		query = strings.TrimSuffix(strings.Replace(query, "SELECT e.id, "+lookupQualifiedEdgeCols, "SELECT e.id", 1), " LIMIT ?")
		return strs(t, s.db, query, append(args, int64(0), maxID)...)
	}
	fmt.Println("\nboth queries over all files: edges | only by the file index | only by the nodes | same order")
	bad := 0
	for _, kind := range kinds {
		index := ids(byFileIndexQuery(repos, files, kind, 0))
		q, a, _ := scopedEdgeSourceProjectionQuery(repos, files, kind, 0, "")
		nodes := ids(q, a)
		in := func(list []string) map[string]bool {
			m := make(map[string]bool, len(list))
			for _, id := range list {
				m[id] = true
			}
			return m
		}
		inIndex, inNodes, onlyIndex, onlyNodes := in(index), in(nodes), 0, 0
		for id := range inIndex {
			if !inNodes[id] {
				onlyIndex++
			}
		}
		for id := range inNodes {
			if !inIndex[id] {
				onlyNodes++
			}
		}
		bad += onlyIndex
		fmt.Printf("  %-24s %9d %6d %6d %v\n", kind, len(nodes), onlyIndex, onlyNodes, slices.Equal(index, nodes))
	}
	// Before the change the file index answered only if every edge of the files' nodes names its file.
	fallback := 0
	for _, file := range files {
		if !namesOwnFile(t, s, repos, []string{file}, kinds, maxID) {
			fallback++
		}
	}
	fmt.Printf("\n%d of %d files were read through the nodes before, because one of their edges names another file or none\n", fallback, len(files))
	// Whole rows with both endpoints, in order, for groups of files and several kinds at once.
	all := make([]graph.EdgeKind, len(kinds))
	for i, k := range kinds {
		all[i] = graph.EdgeKind(k)
	}
	n, differ := 0, 0
	for part := range slices.Chunk(files, 200) {
		before, after := slices.Collect(edgesBefore(t, s, repos, part, all...)), slices.Collect(s.EdgesInScopeSeq(repos, part, all...))
		n += len(after)
		if !reflect.DeepEqual(before, after) {
			differ++
		}
	}
	fmt.Printf("\nwhole rows in groups of 200 files, all kinds: %d rows, %d groups differ\n", n, differ)
	if bad+differ > 0 {
		t.Fatal("the two ways differ")
	}
}

func TestTimeWays(t *testing.T) {
	s, repos, files := openIndex(t)
	const edited = "internal/graph/stub.go"
	i := slices.IndexFunc(files, func(f string) bool { return strings.HasSuffix(f, edited) })
	if i < 0 {
		t.Fatal("the edited file is not in the index")
	}
	files[0], files[i] = files[i], files[0]
	rand.New(rand.NewSource(1)).Shuffle(len(files)-1, func(a, b int) { files[a+1], files[b+1] = files[b+1], files[a+1] })
	columns := func(table string) string {
		return strings.Join(strs(t, s.db, `SELECT name FROM pragma_table_xinfo(?) WHERE hidden = 0 AND name NOT IN ('view_gen') AND NOT (name = 'id' AND ? = 'edges')`, table, table), ", ")
	}
	exec := func(query string, args ...any) {
		if _, err := s.writerDB.Exec(query, args...); err != nil {
			t.Fatal(err)
		}
	}
	nodeCols, edgeCols, layer := columns("nodes"), columns("edges"), int64(1000)
	addLayers := func(to int) {
		for ; layer < 1000+int64(to)-1; layer++ {
			exec(`INSERT INTO nodes (`+nodeCols+`, view_gen) SELECT `+nodeCols+`, ? FROM nodes WHERE file_path = ? AND view_gen = 0`, layer, files[0])
			exec(`INSERT INTO edges (`+edgeCols+`, view_gen) SELECT `+edgeCols+`, ? FROM edges WHERE file_path = ? AND view_gen = 0 ORDER BY id`, layer, files[0])
		}
	}
	saveBase := func() { // the main checkout saves the file: its rows get new numbers above those of every layer
		exec(`UPDATE edges SET id = id + (SELECT max(id) FROM edges) WHERE file_path = ? AND view_gen = 0`, files[0])
	}
	write := func(n int) { // another commit, after which every connection reads its pages again
		exec(`INSERT INTO nodes (`+nodeCols+`, view_gen) SELECT `+nodeCols+`, ? FROM nodes WHERE file_path = ? AND view_gen = 0 LIMIT 1`, 500000+n, files[0])
	}
	median := func(v []float64) float64 { slices.Sort(v); return v[len(v)/2] }
	sets := [][]graph.EdgeKind{{graph.EdgeCalls}, {graph.EdgeReferences, graph.EdgeImports}, {graph.EdgeCalls, graph.EdgeReferences}}
	writes := 0
	fmt.Println("milliseconds, median: before | after | after / before. Each layer more holds a copy of one file, which every scope contains; the main checkout saved it last.")
	for _, layers := range []int{1, 50, 250} {
		addLayers(layers)
		saveBase()
		var busy, log, moved int // without this the log holds all the copies, and every page read has to search it
		if err := s.writerDB.QueryRow(`PRAGMA wal_checkpoint(TRUNCATE)`).Scan(&busy, &log, &moved); err != nil || busy != 0 {
			t.Fatalf("checkpoint: busy %d, %v", busy, err)
		}
		fmt.Printf("  %d layers: %s rows of the file in all layers\n", layers, strs(t, s.db, `SELECT count(*) FROM edges WHERE file_path = ?`, files[0])[0])
		for _, size := range []int{1, 1000} {
			for _, kinds := range sets {
				before, after := slices.Collect(edgesBefore(t, s, repos, files[:size], kinds...)), slices.Collect(s.EdgesInScopeSeq(repos, files[:size], kinds...))
				if len(after) == 0 || !reflect.DeepEqual(before, after) {
					t.Fatalf("%d layers, %d files, %v: the two ways differ (%d rows before, %d after)", layers, size, kinds, len(before), len(after))
				}
			}
		}
		for _, size := range []int{1, 10, 100, 1000, len(files)} {
			scope, reps := files[:size], map[int]int{1: 41, 10: 31, 100: 21, 1000: 9}[size]
			if reps == 0 {
				reps = 3
			}
			for _, kinds := range sets {
				for _, afterWrite := range []bool{false, true} {
					if afterWrite && size > 100 {
						continue
					}
					var old, now []float64
					rows := [2]int{}
					for rep := range reps {
						for turn := range 2 {
							way := (rep + turn) % 2
							if afterWrite {
								writes++
								write(writes)
							}
							seq := edgesBefore(t, s, repos, scope, kinds...)
							if way == 1 {
								seq = s.EdgesInScopeSeq(repos, scope, kinds...)
							}
							start, n := time.Now(), 0
							for range seq {
								n++
							}
							ms := float64(time.Since(start).Microseconds()) / 1000
							rows[way] = n
							if way == 0 {
								old = append(old, ms)
							} else {
								now = append(now, ms)
							}
						}
					}
					if rows[0] != rows[1] {
						t.Fatalf("%d rows before, %d after", rows[0], rows[1])
					}
					a, b := median(old), median(now)
					fmt.Printf("  layers %3d | files %5d | %-18v | another write between: %-5v | rows %7d | %9.2f | %9.2f | %5.2f\n", layers, size, kinds, afterWrite, rows[0], a, b, b/a)
				}
			}
		}
	}
}
GO
gofmt -l internal/graph/store_sqlite
step 'compile the comparison' go vet ./internal/graph/store_sqlite/
[ $bad = 0 ] || exit 1
go build -o "$work/gortex" ./cmd/gortex || exit 1
git clone -q . "$work/repo" && git -C "$work/repo" checkout -q --detach HEAD^ || exit 1
mkdir -p "$work/home" "$work/tmp"
run() { env -i PATH="$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/home" XDG_CACHE_HOME="$work/home" XDG_DATA_HOME="$work/home" XDG_RUNTIME_DIR="$work/home" TMPDIR="$work/tmp" \
	GOCACHE="$(go env GOCACHE)" GOMODCACHE="$(go env GOMODCACHE)" GOPATH="$(go env GOPATH)" GORTEX_DAEMON_SOCKET="$work/d.sock" GORTEX_DAEMON_PIDFILE="$work/d.pid" GORTEX_DAEMON_LOGFILE="$work/daemon.log" GORTEX_POTION_DOWNLOAD=0 "$@"; }
start=$SECONDS
run "$work/gortex" daemon start --backend-path "$work/store.sqlite" --http-addr 127.0.0.1:7701 > "$work/out.txt" 2>&1 &
for _ in $(seq 120); do curl -fsS -m 3 -o /dev/null http://127.0.0.1:7701/v1/health 2>/dev/null && break; sleep 1; done
pid=$(pgrep -f 'daemon start --backend-path' | tail -1)
(cd "$work/repo" && run "$work/gortex" track --loading-wait 40m "$work/repo") > "$work/track.txt" 2>&1 || { echo 'RESULT BAD  not tracked'; tail -n 30 "$work/track.txt" "$work/out.txt"; exit 1; }
quiet=0; last=0
while [ $quiet -lt 20 ] && [ $((SECONDS - start)) -lt 4500 ]; do # until the daemon uses less than a fifth of a processor for 20 s
	sleep 1
	now=$(awk '{print $14 + $15}' "/proc/$pid/stat" 2>/dev/null) || break
	if [ $((now - last)) -gt 20 ] || pgrep -P "$pid" > /dev/null; then quiet=0; else quiet=$((quiet + 1)); fi
	last=$now
done
(cd "$work/repo" && run "$work/gortex" daemon stop) > /dev/null 2>&1
for _ in $(seq 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
echo "index built in $((SECONDS - start)) s"; ls -la "$work"/store.sqlite* | awk '{print $5, $9}' | sed "s#$work/##"
for t in TestCompareWaysOverAllFiles TestTimeWays; do
	start=$SECONDS
	FILE_EDGES_STORE="$work/store.sqlite" go test -count=1 -timeout 80m -v -run "^$t\$" ./internal/graph/store_sqlite/ 2>&1 | grep -vE '^(=== |[0-9]{4}/)'
	if [ "${PIPESTATUS[0]}" = 0 ]; then echo "RESULT ok   $t ($((SECONDS - start)) s)"; else echo "RESULT BAD  $t"; bad=1; fi
done
exit $bad
