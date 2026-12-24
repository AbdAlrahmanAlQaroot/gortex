#!/usr/bin/env bash
# A file summary reads the edges of a file's symbols. "before" is main; "ours" is main merged with pull request 2802 and one more
# commit, which gives those edges a fixed order in Go and names the indexes of the read.
# Part 1: its tests pass, and each fails without what it guards: the order test without the sorting and on the file as it was, the
# plan test with the order in the statement instead (commit 0412b53dc), where SQLite picks the index. Then vet and lint.
# Part 2: the time per file on a large index with four kinds of index statistics: as an index run leaves them, measured by the
# program, none (only the fixed rows it writes), and measured while the store held 120 edges.
# Limit, written down before the run: for each kind the median, the 95th percentile and the sum over 200 files must be at most 1.10
# times those of main with the same statistics, and at most 1.10 times those of main with measured statistics.
# Part 3: which statements of the store read a whole table with the statistics of 120 edges but not with those of a large store. It
# collects every statement that the package's tests make the store run, with a hook in a copy of database/sql, and prints plans only.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
before=137d7a34c55fbf0129f9d00a1cfa6cd587e1294d
ours=75c686ded55d22fa82c110cbb2f5c618ddc31c04
head=6544ab72dcae368955387df61ddefd15f116f691
line=0412b53dc7a8ba4d2e419cdab56d5e1dc7365419
for c in $before $ours $head $line; do git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }; done
work=${RUNNER_TEMP:-/tmp}/order
mkdir -p "$work"
store=internal/graph/store_sqlite file=internal/graph/store_sqlite/file_editing_context_context.go
bad=0

if [ "${PART:-1}" = 1 ]; then
	order=TestEditingContextEdgesKeepTheirOrder plan=TestEditingContextFindsItsEdgesByNode
	git checkout -q --detach "$ours" || exit 1
	run() { go test -count=1 -v -run "$1" ./$store > "$work/out.txt" 2>&1; }
	if run "^($order|$plan|TestSave.*|TestMeasured.*|TestKeyListReads.*|TestHotspot.*|TestEditingContext.*|TestFileEditingContext.*)\$"; then echo "RESULT ok   the new tests pass, $(grep -c '^--- PASS' "$work/out.txt") in all"; else echo 'RESULT BAD  the new tests fail'; tail -100 "$work/out.txt"; bad=1; fi
	fails() { # <test> <what was changed>
		git diff --quiet && { echo "RESULT BAD  nothing was changed for: $2"; bad=1; }
		if run "^$1\$"; then echo "RESULT BAD  $1 passes $2"; bad=1
		elif grep -q "^--- FAIL: $1" "$work/out.txt"; then echo "RESULT ok   $1 fails $2"; grep -A14 -E 'Error:' "$work/out.txt" | cut -c1-700 | head -18
		else echo "RESULT BAD  $1 does not build $2"; head -20 "$work/out.txt"; bad=1; fi
		git checkout -q -- $store
	}
	sed -i 's/slices\.SortFunc(rows, order)/_ = order/; /^\t"slices"$/d' $file; fails $order 'without the sorting'
	git show "$head:$file" > $file; fails $order 'on the file as it was'
	git show "$line:$file" > $file; fails $plan 'with the order in the statement'
	go vet ./$store && echo 'RESULT ok   vet' || { echo 'RESULT BAD  vet'; bad=1; }
	go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./$store/... > "$work/lint.txt" 2>&1 && echo 'RESULT ok   lint' || { echo 'RESULT BAD  lint'; tail -30 "$work/lint.txt"; bad=1; }
	exit $bad
fi

if [ "${PART:-1}" = 3 ]; then
	cat > "$work/plans_test.go" <<'GO'
package store_sqlite

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
)

var (
	seenMu    sync.Mutex
	seen      = map[string]string{} // caller and shape, with the statement
	tempMakes []string
	manyArgs  = regexp.MustCompile(`\(\s*\?\s*(,\s*\?\s*)+\)`)
	manyRows  = regexp.MustCompile(`\(\.\.\.\)(\s*,\s*\(\.\.\.\))+`)
	helpers   = regexp.MustCompile(`^(readIndexed|queryEdgesOf|outlineRows|countEdgeWrite|countNodeWrite|func\d+)`)
)

func init() {
	sql.StatementHook = func(query string) {
		upper := strings.ToUpper(query)
		if strings.Contains(upper, "CREATE TEMP") {
			seenMu.Lock()
			if !slices.Contains(tempMakes, query) {
				tempMakes = append(tempMakes, query)
			}
			seenMu.Unlock()
			return
		}
		if !strings.Contains(query, "edges") && !strings.Contains(query, "nodes") || !strings.Contains(upper, "WHERE") && !strings.Contains(upper, " ON ") || strings.Contains(upper, "CREATE ") || strings.HasPrefix(strings.TrimSpace(upper), "EXPLAIN") {
			return
		}
		pcs := make([]uintptr, 48)
		frames := runtime.CallersFrames(pcs[:runtime.Callers(3, pcs)])
		var where []string
		for len(where) < 2 {
			f, more := frames.Next()
			if strings.Contains(f.File, "/store_sqlite/") {
				if strings.HasSuffix(f.File, "_test.go") {
					break
				}
				name := f.Function[strings.LastIndex(f.Function, "/")+1:]
				name = strings.TrimPrefix(strings.NewReplacer("(*Store).", "", "[...]", "").Replace(name), "store_sqlite.")
				if !helpers.MatchString(name) {
					where = append(where, filepath.Base(f.File)+" "+name)
				}
			}
			if !more {
				break
			}
		}
		if len(where) == 0 {
			return // a statement of a test
		}
		shape := strings.Join(where, " < ") + "\n" + manyRows.ReplaceAllString(manyArgs.ReplaceAllString(strings.Join(strings.Fields(query), " "), "(...)"), "(...)")
		seenMu.Lock()
		if _, ok := seen[shape]; !ok {
			seen[shape] = query
		}
		seenMu.Unlock()
	}
}

// listPlans plans every statement twice in an empty store of the same schema.
func listPlans() {
	sql.StatementHook = nil
	dir, err := os.MkdirTemp("", "plans")
	if err != nil {
		panic(err)
	}
	defer os.RemoveAll(dir)
	s, err := Open(filepath.Join(dir, "plans.sqlite"))
	if err != nil {
		panic(err)
	}
	defer s.Close()
	s.stopCheckpointLoop()
	s.stopMaintenanceLane()
	for _, q := range tempMakes {
		_, _ = s.writerDB.Exec(q)
	}
	set := func(rows string) {
		_, _ = s.writerDB.Exec(`ANALYZE sqlite_schema`)
		for _, row := range strings.Split(rows, ";") {
			index, stat, _ := strings.Cut(row, "=")
			table, _, _ := strings.Cut(index, "_")
			if _, err := s.writerDB.Exec(`DELETE FROM sqlite_stat1 WHERE idx = ?`, index); err != nil {
				panic(err)
			}
			if _, err := s.writerDB.Exec(`INSERT INTO sqlite_stat1 (tbl, idx, stat) VALUES (?, ?, ?)`, table, index, stat); err != nil {
				panic(err)
			}
		}
		if _, err := s.writerDB.Exec(`ANALYZE sqlite_schema`); err != nil {
			panic(err)
		}
	}
	plan := func(q string) ([]string, error) {
		rows, err := s.writerDB.Query(`EXPLAIN QUERY PLAN `+q, make([]any, sqlParamCount(q))...)
		if err != nil {
			return nil, err
		}
		defer rows.Close()
		var out []string
		for rows.Next() {
			var id, parent, unused int
			var detail string
			if err := rows.Scan(&id, &parent, &unused, &detail); err != nil {
				return nil, err
			}
			out = append(out, detail)
		}
		return out, rows.Err()
	}
	shapes := make([]string, 0, len(seen))
	for shape := range seen {
		shapes = append(shapes, shape)
	}
	slices.Sort(shapes)
	nodes := ";nodes_by_file=1466778 69 69;nodes_by_generation=1466778 1001 1;nodes_by_kind=1466778 1001 201;nodes_by_name=1466778 1001 3 2 1 1 1 1 1;nodes_by_repo=1466778 1001 1001;nodes_by_repo_language_name=1466776 1001 167 167 3"
	large := map[string][]string{}
	set(os.Getenv("PLAN_LARGE") + nodes)
	unplanned := 0
	for _, shape := range shapes {
		p, err := plan(seen[shape])
		if err != nil {
			unplanned++
			fmt.Printf("PLAN none: %s: %v\n", strings.ReplaceAll(shape[:min(len(shape), 260)], "\n", ": "), err)
			continue
		}
		large[shape] = p
	}
	set(os.Getenv("PLAN_SMALL") + nodes)
	whole := func(detail string) bool {
		if strings.HasPrefix(detail, "SCAN ") {
			return !strings.Contains(detail, "VIRTUAL TABLE") && !strings.Contains(detail, "CONSTANT ROW")
		}
		return strings.HasSuffix(detail, "(view_gen=?)")
	}
	found := 0
	for _, shape := range shapes {
		before, ok := large[shape]
		if !ok {
			continue
		}
		after, err := plan(seen[shape])
		if err != nil {
			panic(err)
		}
		var walks []string
		for _, detail := range after {
			if whole(detail) && !slices.Contains(before, detail) {
				walks = append(walks, detail)
			}
		}
		if len(walks) > 0 {
			found++
			where, text, _ := strings.Cut(shape, "\n")
			fmt.Printf("PLAN %d %s\n     walks: %s\n     large store: %s\n     statement: %s\n", found, where, strings.Join(walks, " | "), strings.Join(before, " | "), text[:min(len(text), 420)])
		}
	}
	fmt.Printf("PLAN %d statements, %d not planned, %d read a whole table with the statistics of 120 edges only\n", len(shapes), unplanned, found)
}
GO
	src="$(go env GOROOT)/src/database/sql/sql.go"
	awk '{ print } /^func \(db \*DB\) (prepareDC|execDC|queryDC)\(/ { print "\tif StatementHook != nil {\n\t\tStatementHook(query)\n\t}"; n++ } END { print "\n// StatementHook sees every statement.\nvar StatementHook func(query string)"; exit n != 3 }' "$src" > "$work/sql.go" || { echo 'RESULT BAD  no place for the hook'; exit 1; }
	printf '{"Replace": {"%s": "%s"}}\n' "$src" "$work/sql.go" > "$work/overlay.json"
	for side in ours before; do
		git worktree add -q --detach "$work/$side" "${!side}" || exit 1
		cp "$work/plans_test.go" "$work/$side/$store/plans_test.go"
		sed -i 's/^\tcode := m\.Run()$/\tcode := m.Run()\n\tlistPlans()/' "$work/$side/$store/pristine_store_test.go"
		grep -q listPlans "$work/$side/$store/pristine_store_test.go" || { echo "RESULT BAD  no place in TestMain, $side"; exit 1; }
		if [ $side = ours ]; then
			export PLAN_LARGE='edges_by_from_line_kind=2670445 1000000 50 5 4 1 1;edges_by_generation=2670445 1000000;edges_by_kind=2670445 1000000 50000'
			export PLAN_SMALL='edges_by_from_line_kind=120 120 50 5 4 1 1;edges_by_generation=120 120;edges_by_kind=120 120 120'
		else
			export PLAN_LARGE='edges_by_from_line=2670445 1001 19 4;edges_by_from_line_kind=2670445 1001 19 4 4;edges_by_generation=2670445 1001 1;edges_by_kind=2670445 501;edges_by_kind_generation=2670445 501 501'
			export PLAN_SMALL='edges_by_from_line=120 120 50 5;edges_by_from_line_kind=120 120 50 5 4;edges_by_generation=120 120 1;edges_by_kind=120 120;edges_by_kind_generation=120 120 120'
		fi
		echo "=== $side"
		(cd "$work/$side" && go test -overlay "$work/overlay.json" -count=1 -v -timeout 50m ./$store > "$work/$side.txt" 2>&1)
		grep -E '^--- FAIL|^panic:|^FAIL|^ok ' "$work/$side.txt" | head -20
		grep -A4 '^PLAN ' "$work/$side.txt" | grep -E '^PLAN |^     ' | cut -c1-900
		grep -q '^PLAN [0-9]* statements' "$work/$side.txt" || { echo "RESULT BAD  no list for $side"; tail -30 "$work/$side.txt" | cut -c1-300; bad=1; }
	done
	[ $bad = 0 ] && echo 'RESULT ok   both lists'
	exit $bad
fi

git clone -q . "$work/repo" && git -C "$work/repo" checkout -q --detach $before || exit 1
cat > "$work/summary_time_test.go" <<'GO'
package store_sqlite

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"os"
	"slices"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

var fixedRows = func(*Store) error { return nil }

func TestSummaryTime(t *testing.T) {
	file := os.Getenv("ORDER_STORE")
	if file == "" {
		t.Skip("no store")
	}
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	open := func() *Store {
		s, err := Open(file)
		must(err)
		s.stopCheckpointLoop()
		s.stopMaintenanceLane()
		return s
	}
	start := time.Now()
	s := open()
	fmt.Printf("  opened after %.0f s\n", time.Since(start).Seconds())
	defer func() { must(s.Close()) }()
	exec := func(query string, args ...any) {
		_, err := s.writerDB.Exec(query, args...)
		must(err)
	}
	switch os.Getenv("ORDER_STATE") {
	case "measured": // what the daemon does by itself once a store has grown
		s.writeMu.Lock()
		err := s.refreshPlannerStatsLocked(context.Background())
		s.writeMu.Unlock()
		must(err)
	case "none":
		exec(`DELETE FROM sqlite_stat1`)
		must(fixedRows(s))
	case "small": // what a refresh wrote while the store held 120 edges
		for index, stat := range map[string]string{"edges_by_generation": "120 120", "edges_by_kind": "120 120 120", "edges_by_from_line_kind": "120 120 50 5 4 1 1"} {
			if os.Getenv("ORDER_SIDE") == "before" { // its keys have other columns
				stat = map[string]string{"edges_by_generation": "120 120 1", "edges_by_kind": "120 120", "edges_by_from_line_kind": "120 120 50 5 4"}[index]
			}
			exec(`UPDATE sqlite_stat1 SET stat = ? WHERE idx = ?`, stat, index)
		}
		exec(`UPDATE sqlite_stat1 SET stat = '120 120 50 5' WHERE idx = 'edges_by_from_line'`)
		exec(`UPDATE sqlite_stat1 SET stat = '120 120 120' WHERE idx = 'edges_by_kind_generation'`)
	}
	exec(`ANALYZE sqlite_schema`)
	recycleStatsReadPool(s.db, s.writerDB)
	texts := func(query string) (out []string) {
		rows, err := s.db.Query(query)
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
	for _, row := range texts(`SELECT idx || ' ' || stat FROM sqlite_stat1 WHERE tbl = 'edges' ORDER BY idx`) {
		fmt.Println("  statistics", row)
	}
	fmt.Println("  edges in the store:", texts(`SELECT CAST(count(*) AS TEXT) FROM edges`))
	files := texts(`SELECT DISTINCT file_path FROM nodes WHERE view_gen = 0 AND file_path LIKE '%.go' ORDER BY file_path`)
	rand.New(rand.NewSource(5)).Shuffle(len(files), func(i, j int) { files[i], files[j] = files[j], files[i] })
	files = files[:min(len(files), 200)]
	type answer struct{ File string; Out, In []string }
	var answers []answer
	times := make([]float64, len(files))
	for round := range 4 {
		for i, name := range files {
			a := answer{File: name}
			start := time.Now()
			err := s.WithFileEditingContextReader(context.Background(), func(_ context.Context, rows graph.FileEditingContextRows) error {
				var ids []string
				for _, node := range rows.GetFileNodes(name) {
					ids = append(ids, node.ID)
				}
				out, in := rows.GetOutEdgesByNodeIDs(ids), rows.GetInEdgesByNodeIDs(ids)
				if round > 0 {
					return nil
				}
				slices.Sort(ids)
				show := func(e *graph.Edge) string { return fmt.Sprint(e.From, " ", e.To, " ", e.Kind, " ", e.FilePath, " ", e.Line) }
				for _, id := range ids {
					for _, e := range out[id] {
						a.Out = append(a.Out, show(e))
					}
					for _, e := range in[id] {
						a.In = append(a.In, show(e))
					}
				}
				return nil
			})
			if errors.Is(err, graph.ErrContractProjectionLimit) {
				a.Out = []string{"over the row limit of the summary"}
			} else {
				must(err)
			}
			if ms := float64(time.Since(start).Microseconds()) / 1000; round == 0 {
				answers = append(answers, a)
			} else if round == 1 || ms < times[i] {
				times[i] = ms
			}
		}
	}
	slices.Sort(times)
	sum := 0.0
	for _, ms := range times {
		sum += ms
	}
	fmt.Printf("  TIME %s %s %.3f %.3f %.1f\n", os.Getenv("ORDER_STATE"), os.Getenv("ORDER_SIDE"), times[len(times)/2], times[len(times)*95/100], sum)
	data, err := json.Marshal(answers)
	must(err)
	must(os.WriteFile(os.Getenv("ORDER_OUT"), data, 0o644))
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
import collections, json, sys
work = sys.argv[1]
runs = collections.defaultdict(list)
for line in open(f'{work}/times.txt'):
    _, state, side, *numbers = line.split()
    runs[state, side].append([float(n) for n in numbers])
mean = {key: [sum(run[i] for run in value) / len(value) for i in range(3)] for key, value in runs.items()}
bad = False
for state in ('left', 'measured', 'none', 'small'):
    ours, same, real = mean[state, 'ours'], mean[state, 'before'], mean['measured', 'before']
    ok = all(o <= 1.10 * s and o <= 1.10 * r for o, s, r in zip(ours, same, real))
    bad |= not ok
    print(f"RESULT {'ok ' if ok else 'BAD'}  statistics {state}: ms per file median / p95 / sum: main {' / '.join(f'{x:.2f}' for x in same)}, ours {' / '.join(f'{x:.2f}' for x in ours)}")
    a, b = (json.load(open(f'{work}/{side}-{state}.json')) for side in ('before', 'ours'))
    if a != b:
        bad = True
        print(f'RESULT BAD  statistics {state}: {sum(x != y for x, y in zip(a, b))} of {len(a)} files with other edges or another order')
print('other edges or another order in no file' if not bad else 'see above')
sys.exit(bad)
PY
run() { # <side> <command>: with folders of its own for each side
	local side=$1; shift
	env -i PATH="$PATH" HOME="$work/$side.home" XDG_CONFIG_HOME="$work/$side.home" XDG_CACHE_HOME="$work/$side.home" XDG_DATA_HOME="$work/$side.home" XDG_RUNTIME_DIR="$work/$side.home" TMPDIR="$work/$side.tmp" \
		GOCACHE="$(go env GOCACHE)" GOMODCACHE="$(go env GOMODCACHE)" GOPATH="$(go env GOPATH)" GORTEX_DAEMON_SOCKET="$work/$side.sock" GORTEX_DAEMON_PIDFILE="$work/$side.pid" GORTEX_DAEMON_LOGFILE="$work/$side.daemon.log" GORTEX_POTION_DOWNLOAD=0 "$@"
}
index() { # the side's own build indexes the same tree
	local side=$1 start=$SECONDS quiet=0 last=0 now pid
	mkdir -p "$work/$side.home" "$work/$side.tmp"
	run "$side" "$work/$side/gortex" daemon start --backend-path "$work/$side.sqlite" --http-addr 127.0.0.1:7701 > "$work/$side.out" 2>&1 &
	for _ in $(seq 120); do curl -fsS -m 3 -o /dev/null http://127.0.0.1:7701/v1/health 2>/dev/null && break; sleep 1; done
	pid=$(pgrep -f "daemon start --backend-path $work/$side.sqlite" | tail -1)
	(cd "$work/repo" && run "$side" "$work/$side/gortex" track --loading-wait 40m "$work/repo") > "$work/$side.track" 2>&1 || { tail -n 30 "$work/$side.track" "$work/$side.out"; return 1; }
	while [ $quiet -lt 20 ] && [ $((SECONDS - start)) -lt 2700 ]; do # until the daemon uses less than a fifth of a processor for 20 s
		sleep 1
		now=$(awk '{print $14 + $15}' "/proc/$pid/stat" 2>/dev/null) || break
		if [ $((now - last)) -gt 20 ] || pgrep -P "$pid" > /dev/null; then quiet=0; else quiet=$((quiet + 1)); fi
		last=$now
	done
	(cd "$work/repo" && run "$side" "$work/$side/gortex" daemon stop) > /dev/null 2>&1
	for _ in $(seq 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
	echo "$side: index built in $((SECONDS - start)) s, $(stat -c %s "$work/$side.sqlite") bytes"
}
for side in before ours; do
	git worktree add -q --detach "$work/$side" "${!side}" || exit 1
	cp "$work/summary_time_test.go" "$work/$side/$store/"
	[ $side = before ] || cp "$work/fixed_rows_test.go" "$work/$side/$store/"
	(cd "$work/$side" && go vet ./$store/ && go test -c -o order.test ./$store/) || { echo "RESULT BAD  $side does not build"; exit 1; }
done
(cd "$work/before" && go build -o gortex ./cmd/gortex) || exit 1
index before || { echo "RESULT BAD  no index"; exit 1; }
cp "$work/before.sqlite" "$work/ours.sqlite"
[ ! -s "$work/before.sqlite-wal" ] || cp "$work/before.sqlite-wal" "$work/ours.sqlite-wal"
measure() { # <state>: both sides, then both again in the other order
	local side
	for side in before ours ours before; do
		echo "=== $side, statistics $1"
		(cd "$work/$side/$store" && ORDER_STATE=$1 ORDER_SIDE=$side ORDER_STORE="$work/$side.sqlite" ORDER_OUT="$work/$side-$1.json" timeout 40m "$work/$side/order.test" -test.timeout 39m -test.count=1 -test.v -test.run '^TestSummaryTime$' > "$work/one.txt" 2>&1) || { echo "RESULT BAD  $side, $1"; tail -20 "$work/one.txt"; bad=1; }
		grep -E '^  (opened|statistics|edges|TIME)' "$work/one.txt"
		grep '^  TIME' "$work/one.txt" >> "$work/times.txt"
	done
}
for state in left measured small none; do measure $state; done # in this order, because the store keeps the rows that a state sets
[ $bad = 0 ] && { python3 "$work/limit.py" "$work" || bad=1; }
exit $bad
