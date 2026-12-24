#!/usr/bin/env bash
# A file summary reads the edges of a file's symbols. "before" is the version without the compact edges of pull request
# 2802, "after" the pull request, "fixed" the pull request with three small changes, the last of which gives those edges a
# fixed order, "alone" the pull request with only that last change.
# Part 1: the tests of the changes, which plans SQLite takes, vet and lint. Part 2: the order and the time per file on a
# large index. The store is written once by "before"; the pull request opens a copy of it and converts it.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
before=0a9b5970be5debdf7c5655038206b36eb132a5ae
after=02e29275bbd14174db88846918ee5b29c5513b46
fixed=2a927589593b95bbf80d83828a96f28b4884fc95
earlier=adb43672dbf66d916974d04393840d56d56d745d # an earlier form of the last change: ORDER BY in the statement
alone=$after
for c in $before $after $fixed $earlier; do git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }; done
work=${RUNNER_TEMP:-/tmp}/order
mkdir -p "$work"
store=internal/graph/store_sqlite
if [ "${PART:-1}" = 1 ]; then
	bad=0 seek=TestKeyListReadsAndNameLookupsSeekUnderEveryStatisticsState order=TestEditingContextEdgesKeepTheirOrder file=$store/file_editing_context_context.go
	git checkout -q --detach "$fixed" || exit 1
	run() { go test -count=1 -v -run "$1" ./$store > "$work/out.txt" 2>&1; }
	plans() { echo "== plans of the file summary: $1"; grep -E ' file summary ' "$work/out.txt" | grep -E 'edges|SEARCH e ' | sed -E 's/^.*_test.go:[0-9]+: //; s/ \| (CORRELATED|SCALAR).*//' | sort -u | cut -c1-260; }
	if run "^($seek|$order|TestMeasuredKeyStat|TestHotspot.*|TestEditingContext.*)\$"; then echo 'RESULT ok   the new tests pass'; else echo 'RESULT BAD  the new tests fail'; grep -vE '_test.go:[0-9]+: (live|no stat|fresh|starved|after)' "$work/out.txt" | head -100; bad=1; fi
	plans 'with the change'
	for side in "$after" "$earlier"; do
		git show "$side:$file" > $file
		for test in $order $seek; do
			if run "^$test\$"; then echo "RESULT note $test passes with the file of $side"
			elif grep -q "^--- FAIL: $test" "$work/out.txt"; then echo "RESULT ok   $test fails with the file of $side"; grep -E 'Error:|Messages:' "$work/out.txt" | cut -c1-300 | head -4
			else echo "RESULT BAD  $test does not build with the file of $side"; head -20 "$work/out.txt"; bad=1; fi
		done
		plans "with the file of $side"
		git checkout -q -- $store
	done
	go vet ./$store && echo 'RESULT ok   vet' || { echo 'RESULT BAD  vet'; bad=1; }
	go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./$store/... > "$work/lint.txt" 2>&1 && echo 'RESULT ok   lint' || { echo 'RESULT BAD  lint'; tail -30 "$work/lint.txt"; bad=1; }
	exit $bad
fi
git clone -q . "$work/repo" && git -C "$work/repo" checkout -q --detach $before || exit 1

cat > "$work/summary_order_test.go" <<'GO'
package store_sqlite

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

func TestSummaryOrder(t *testing.T) {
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
	start := time.Now()
	open := func() *Store {
		s, err := Open(file)
		must(err)
		s.stopCheckpointLoop()
		s.stopMaintenanceLane()
		return s
	}
	s := open()
	fmt.Printf("  opened after %.0f s\n", time.Since(start).Seconds())
	if os.Getenv("ORDER_STATE") == "measured" { // what the daemon does by itself once a store has grown
		s.writeMu.Lock()
		err := s.refreshPlannerStatsLocked(context.Background())
		s.writeMu.Unlock()
		must(err)
		must(s.Close())
		s = open()
	}
	defer s.Close()
	limit := 500
	if os.Getenv("ORDER_STATE") == "small" { // what a refresh wrote while the store held 120 edges
		limit = 12
		for index, stat := range map[string]string{"edges_by_from_line_kind": "120 120 50 5 4 1 1", "edges_by_generation": "120 120", "edges_by_kind": "120 120 120"} {
			_, err := s.writerDB.Exec(`UPDATE sqlite_stat1 SET stat = ? WHERE idx = ?`, stat, index)
			must(err)
		}
		_, err := s.writerDB.Exec(`ANALYZE sqlite_schema`)
		must(err)
		recycleStatsReadPool(s.db, s.writerDB)
	}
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
	files := texts(`SELECT DISTINCT file_path FROM nodes WHERE view_gen = 0 AND file_path LIKE '%.go' ORDER BY file_path`)
	rand.New(rand.NewSource(4)).Shuffle(len(files), func(i, j int) { files[i], files[j] = files[j], files[i] })
	files = files[:min(len(files), limit)]
	for _, row := range texts(`SELECT idx || ' ' || stat FROM sqlite_stat1 WHERE tbl = 'edges' ORDER BY idx`) {
		fmt.Println("  statistics", row)
	}
	type answer struct{ File string; Out, In []string }
	var answers []answer
	var times []float64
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
			if round == 0 {
				answers = append(answers, a)
			} else if ms := float64(time.Since(start).Microseconds()) / 1000; round == 1 {
				times = append(times, ms)
			} else {
				times[i] = min(times[i], ms)
			}
		}
	}
	slices.Sort(times)
	sum := 0.0
	for _, ms := range times {
		sum += ms
	}
	fmt.Printf("  %d files, ms per file: median %.2f p95 %.2f, all together %.0f\n", len(files), times[len(times)/2], times[len(times)*95/100], sum)
	data, err := json.Marshal(answers)
	must(err)
	must(os.WriteFile(os.Getenv("ORDER_OUT"), data, 0o644))
	query := os.Getenv("ORDER_QUERY")
	for _, column := range []string{"from", "to"} {
		if query == "" {
			break // the plan is only of interest without a change to the query
		}
		rows, err := s.db.Query("EXPLAIN QUERY PLAN "+strings.ReplaceAll(query, "COLUMN", column), "a", "b", "c", 0, 100)
		must(err)
		for rows.Next() {
			var id, parent, unused int
			var detail string
			must(rows.Scan(&id, &parent, &unused, &detail))
			if strings.Contains(detail, " e ") {
				fmt.Printf("  plan with ORDER BY kind, id over %s_key: %s\n", column, detail)
			}
		}
		must(rows.Err())
		must(rows.Close())
	}
}
GO
gofmt -w "$work/summary_order_test.go"
cat > "$work/compare.py" <<'PY'
import json, sys
work, sides = sys.argv[1], sys.argv[2:]
read = {s: {a['File']: (a['Out'] or [], a['In'] or []) for a in json.load(open(f'{work}/{s}.json'))} for s in sides}
main = read[sides[0]]
for s in sides[1:]:
    other = [f for f in main if f not in read[s] or any(sorted(a) != sorted(b) for a, b in zip(main[f], read[s][f]))]
    print(f'{s}: {len(main)} files; other edges in {len(other)}; other order of the outgoing edges in {sum(main[f][0] != read[s][f][0] for f in main if f in read[s])}, of the incoming in {sum(main[f][1] != read[s][f][1] for f in main if f in read[s])}')
    for f in main:
        a, b = main[f][0], read[s].get(f, ([], []))[0]
        if a != b:
            i = next(i for i, (x, y) in enumerate(zip(a, b)) if x != y)
            print('  for example', f, 'from place', i)
            print('    before', *('\n      ' + x for x in a[i:i + 4]), f'\n    {s}', *('\n      ' + x for x in b[i:i + 4]))
            break
    if other:
        sys.exit(f'RESULT BAD  {s} has other edges, for example in {other[0]}')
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
bad=0
for side in before after fixed alone; do
	git worktree add -q --detach "$work/$side" "${!side}" || exit 1
	cp "$work/summary_order_test.go" "$work/$side/internal/graph/store_sqlite/"
	[ $side != alone ] || git show "$fixed:$store/file_editing_context_context.go" > "$work/$side/$store/file_editing_context_context.go"
	(cd "$work/$side" && go vet ./internal/graph/store_sqlite/ && go test -c -o order.test ./internal/graph/store_sqlite/) || { echo "RESULT BAD  $side does not build"; exit 1; }
done
(cd "$work/before" && go build -o gortex ./cmd/gortex) || exit 1
index before || { echo "RESULT BAD  no index"; exit 1; }
cp "$work/before.sqlite" "$work/converted.sqlite"
[ ! -s "$work/before.sqlite-wal" ] || cp "$work/before.sqlite-wal" "$work/converted.sqlite-wal"
sorted="SELECT COALESCE(n.repo_prefix,''), e.id, e.confidence, e.meta FROM edges AS e LEFT JOIN nodes AS n ON n.id=(SELECT text FROM symbol_ids WHERE key=e.from_key) AND n.view_gen=e.view_gen WHERE e.COLUMN_key IN (SELECT key FROM symbol_ids WHERE text IN (?,?,?)) AND e.view_gen=? ORDER BY e.kind, e.id LIMIT ?"
measure() { # <state> <side>...; the plan it prints is that of the earlier form of the change, with ORDER BY
	local state=$1 side db query; shift
	for side in "$@"; do
		db=converted query=$sorted; [ $side = before ] && db=before query=
		echo "=== $side, statistics $state"
		(cd "$work/$side/$store" && ORDER_STATE=$state ORDER_STORE="$work/$db.sqlite" ORDER_OUT="$work/$side-$state.json" ORDER_QUERY="$query" timeout 20m "$work/$side/order.test" -test.timeout 19m -test.count=1 -test.v -test.run '^TestSummaryOrder$' 2>&1 | grep -vE '^(=== |[0-9]{4}/)' | head -40; exit "${PIPESTATUS[0]}") || { echo "RESULT BAD  $side"; bad=1; }
	done
}
measure left before after fixed alone # the index statistics as they are
measure measured alone fixed after before # measured by the program's own refresh
measure left before after fixed alone # once more
measure small after fixed alone
[ $bad = 0 ] && { python3 "$work/compare.py" "$work" {before,after,fixed,alone}-{left,measured} && echo "RESULT ok" || bad=1; }
exit $bad
