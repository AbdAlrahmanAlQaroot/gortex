#!/bin/bash
# Two calls of one name on one line can end in one row of the store, when the inner one is guessed to be the function
# that the outer one names. Taking the guess back must leave the link of the outer call. Part 1: the build and the tests
# of the fix. Part 2: every test of the resolver, and lint. Part 3: the tests of the indexer about saves, starts and
# links. Part 4: the new tests twenty times. Part 5: the new tests without the fix and without parts of it.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/rows
mkdir -p "$work"
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
failed=() plain=ok

step() { # <name> <command...>: runs it, shows the end of its output, or the failures
  local name=$1 from=$SECONDS
  shift
  echo "===== $name"
  if "$@" > "$work/step.log" 2>&1; then
    tail -n 25 "$work/step.log"
    plain=ok
    echo "RESULT ok: $name ($((SECONDS - from)) s)"
  else
    plain=bad
    failed+=("$name")
    grep -nE -- '--- FAIL|^FAIL|^panic|DATA RACE|\.go:[0-9]+:[0-9]+: ' "$work/step.log" | head -80
    grep -v 'store_sqlite: ' "$work/step.log" > "$work/step.txt"
    grep -A40 'Error Trace' "$work/step.txt" | head -160
    tail -n 60 "$work/step.txt"
    echo "RESULT FAILED: $name ($((SECONDS - from)) s)"
  fi
}

without() { # <file> <text> <replacement> <package> <tests>: the tests must fail when this part of the change is gone
  local from=$SECONDS
  [ $plain = ok ] || { echo "RESULT skipped, the tests fail without it: $1: \"$2\""; return; }
  cp "$1" "$work/kept"
  python3 - "$1" "$2" "$3" <<'PY' || { failed+=("change $1"); return; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, (path, old, text.count(old))
open(path, 'w').write(text.replace(old, new))
PY
  if go test -count=1 -run "$5" "$4" > "$work/without.log" 2>&1; then
    [ -n "${MAYBE:-}" ] || failed+=("without: $2")
    echo "RESULT NOT NOTICED: $1: \"$2\" -> \"$3\" ($((SECONDS - from)) s)"
  elif grep -q -- '--- FAIL' "$work/without.log"; then
    echo "RESULT noticed: $1: \"$2\" -> \"$3\" ($((SECONDS - from)) s)"
    grep -- '--- FAIL' "$work/without.log" | head -12
    grep -A12 'Error Trace' "$work/without.log" | head -14
  else
    failed+=("without: $2")
    echo "RESULT did not run: $1: \"$2\" -> \"$3\""
    tail -n 30 "$work/without.log"
  fi
  cp "$work/kept" "$1"
}


vet() { # with each half's tag
  go build ./... || return 1
  for n in 1 2; do
    go vet -tags "gortex_indexer_sharded gortex_indexer_shard$n" ./internal/indexer/... || return 1
  done
}

lint() {
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 || return 1
  "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./internal/indexer/... ./internal/resolver/...
}

only() { # <patches...>: the published state with only these changes
  git reset -q --hard && git clean -fdq internal
  for p in "$@"; do
    git apply --index "$work/$p.patch" || { failed+=("patch $p"); return 1; }
  done
  echo "===== only: $*"
  git diff --cached --stat | tail -n 12
}

cat > "$work/fix.patch" <<'PATCH_END'
diff --git a/internal/indexer/shared_call_rows_test.go b/internal/indexer/shared_call_rows_test.go
new file mode 100644
index 000000000..641812a44
--- /dev/null
+++ b/internal/indexer/shared_call_rows_test.go
@@ -0,0 +1,97 @@
+//go:build !gortex_indexer_sharded || gortex_indexer_shard1
+
+package indexer
+
+import (
+	"maps"
+	"path/filepath"
+	"slices"
+	"strings"
+	"testing"
+
+	"github.com/stretchr/testify/require"
+)
+
+// A call by name only can be guessed to be the function that another call of the
+// same line names. Both links are one row then. The guess gets taken back, and
+// the other call keeps its link and its place as an argument: in a new index,
+// after a start and after a save.
+func TestTakingAGuessBackKeepsTheOtherCallOfTheLine(t *testing.T) {
+	const (
+		field = "package fields\n\ntype Field struct{}\n\nfunc Bool(key string, yes bool) Field { return Field{} }\n"
+		use   = `package sub
+
+import (
+	"log/slog"
+
+	"example.org/fields"
+)
+
+func Outer(attr slog.Attr) fields.Field {
+	return fields.Bool(attr.Key, attr.Value.Bool())
+}
+
+func Second(attr slog.Attr) bool {
+	return both(attr.Value.Bool(), fields.Bool(attr.Key, true))
+}
+
+func Alone(attr slog.Attr) bool {
+	return attr.Value.Bool()
+}
+
+func Passed(attr slog.Attr) {
+	take(fields.Bool(attr.Key, attr.Value.Bool()))
+}
+
+func take(field fields.Field) {}
+
+func both(yes bool, field fields.Field) bool { return yes }
+`
+		other = "package other\n\ntype Bool bool\n"
+		more  = "\nfunc more() {}\n"
+	)
+	files := map[string]string{
+		"app/go.mod":   "module example.org/fields\n\ngo 1.24\n",
+		"app/field.go": field, "app/sub/use.go": use, "app/other/other.go": other,
+	}
+	save := func(w *startWorkspace, name, content string) {
+		path := filepath.Join(w.repos[0].Path, filepath.FromSlash(name))
+		bumpMtime(t, path, content)
+		_, err := w.mi.IncrementalReindexRepo("app", []string{path})
+		require.NoError(t, err)
+	}
+	calls := func(w *startWorkspace) []string {
+		return slices.DeleteFunc(w.links(), func(link string) bool {
+			return !strings.Contains(link, " -calls-> ") && !strings.Contains(link, "::take#param:field ")
+		})
+	}
+	for name, tc := range map[string]struct {
+		edited string
+		again  func(w *startWorkspace, content string)
+	}{
+		"upgrade":              {"", func(w *startWorkspace, _ string) { w.upgrade() }},
+		"start":                {"app/sub/use.go", func(w *startWorkspace, content string) { w.restart("app/sub/use.go", content, nil) }},
+		"save of the calls":    {"app/sub/use.go", func(w *startWorkspace, content string) { save(w, "sub/use.go", content) }},
+		"save of the function": {"app/field.go", func(w *startWorkspace, content string) { save(w, "field.go", content) }},
+		"save of the name":     {"app/other/other.go", func(w *startWorkspace, content string) { save(w, "other/other.go", content) }},
+	} {
+		t.Run(name, func(t *testing.T) {
+			changed := maps.Clone(files)
+			if tc.edited != "" {
+				changed[tc.edited] += more
+			}
+			fresh := calls(newStartWorkspace(t, changed))
+			requireCall := func(want string) {
+				require.True(t, slices.Contains(fresh, want), "no %q in:\n%s", want, strings.Join(fresh, "\n"))
+			}
+			requireCall("app/sub/use.go::Outer -calls-> app/field.go::Bool @app/sub/use.go:10")
+			requireCall("app/sub/use.go::Second -calls-> app/field.go::Bool @app/sub/use.go:14")
+			requireCall("app/sub/use.go::Alone -calls-> unresolved::*.Bool @app/sub/use.go:18")
+			requireCall("app/sub/use.go::Passed -calls-> app/field.go::Bool @app/sub/use.go:22")
+			require.Contains(t, strings.Join(fresh, "\n"), " -arg_of-> app/sub/use.go::take#param:field @app/sub/use.go:22")
+			w := newStartWorkspace(t, files)
+			tc.again(w, changed[tc.edited])
+			require.Equal(t, fresh, calls(w))
+		})
+	}
+}
diff --git a/internal/indexer/start_argument_links_test.go b/internal/indexer/start_argument_links_test.go
index 2825b18cf..82a63d904 100644
--- a/internal/indexer/start_argument_links_test.go
+++ b/internal/indexer/start_argument_links_test.go
@@ -78,17 +78,46 @@ func (w *startWorkspace) open() {
 // restart stops, writes one file and starts again, which parses and resolves
 // that file only. ready runs when the first answers are possible.
 func (w *startWorkspace) restart(name, content string, ready func()) {
+	w.t.Helper()
+	changed, rel, _ := strings.Cut(name, "/")
+	at := slices.IndexFunc(w.repos, func(repo config.RepoEntry) bool { return repo.Name == changed })
+	plans := w.startAgain(func() {
+		bumpMtime(w.t, filepath.Join(w.repos[at].Path, filepath.FromSlash(rel)), content)
+	}, ready)
+	require.Equal(w.t, []string{changed}, slices.Collect(maps.Keys(plans)))
+	require.Equal(w.t, []string{name}, plans[changed].Files)
+}
+
+// upgrade stops and starts again as if an older version had parsed the Go files,
+// so the start parses all of them.
+func (w *startWorkspace) upgrade() {
+	w.t.Helper()
+	plans := w.startAgain(func() {
+		store := w.store.(*store_sqlite.Store)
+		for _, repo := range w.repos {
+			state, found, err := store.GetRepoIndexState(repo.Name)
+			require.NoError(w.t, err)
+			require.True(w.t, found)
+			state.ExtractorVersions = snapshotJSON(w.t, map[string]int{"go": 1})
+			require.NoError(w.t, store.SetRepoIndexState(state))
+		}
+	}, nil)
+	require.Len(w.t, plans, len(w.repos))
+}
+
+// startAgain stops, calls between and starts again. It returns what the start
+// parsed in each repository.
+func (w *startWorkspace) startAgain(between, ready func()) map[string]DerivedInvalidationPlan {
 	w.t.Helper()
 	mtimes := make(map[string]map[string]int64)
 	for _, repo := range w.repos {
 		mtimes[repo.Name] = w.mi.FileMtimes(repo.Name)
 	}
 	require.NoError(w.t, w.mi.Close(context.Background()))
-	changed, rel, _ := strings.Cut(name, "/")
-	at := slices.IndexFunc(w.repos, func(repo config.RepoEntry) bool { return repo.Name == changed })
-	bumpMtime(w.t, filepath.Join(w.repos[at].Path, filepath.FromSlash(rel)), content)
+	between()
 	w.open()
 	w.mi.BeginParallelBatch()
+	var files []string
 	plans := make(map[string]DerivedInvalidationPlan)
 	require.NoError(w.t, w.mi.RunRepositoryTopologyBatch(w.t.Context(), func(ctx context.Context) error {
 		for _, repo := range w.repos {
@@ -99,21 +128,21 @@ func (w *startWorkspace) restart(name, content string, ready func()) {
 			if result != nil && result.StaleFileCount > 0 {
 				require.False(w.t, result.FullRetrack)
 				plans[repo.Name] = result.DerivedInvalidation
+				files = append(files, result.DerivedInvalidation.Files...)
 			}
 		}
 		return nil
 	}))
-	require.Equal(w.t, []string{changed}, slices.Collect(maps.Keys(plans)))
-	require.Equal(w.t, []string{name}, plans[changed].Files)
-	err := w.mi.RunPreEnrichResolveFiles(w.t.Context(), plans[changed].Files, ready)
+	err := w.mi.RunPreEnrichResolveFiles(w.t.Context(), files, ready)
 	if errors.Is(err, resolver.ErrReindexWriteRefused) {
 		w.repeats++
-		err = w.mi.RunPreEnrichResolveFiles(w.t.Context(), plans[changed].Files, ready)
+		err = w.mi.RunPreEnrichResolveFiles(w.t.Context(), files, ready)
 	}
 	require.NoError(w.t, err)
 	require.True(w.t, w.mi.RunDeferredPassesAllResult(w.t.Context()).CrossRepoComplete)
 	w.mi.ResetBatch()
 	w.mi.RunIncrementalDerivedPasses(w.t.Context(), plans)
+	return plans
 }
 
 // links are the calls with the ways their arguments and results take.
diff --git a/internal/resolver/resolve_guard_spool.go b/internal/resolver/resolve_guard_spool.go
index eebffd82c..d8d7b0ab5 100644
--- a/internal/resolver/resolve_guard_spool.go
+++ b/internal/resolver/resolve_guard_spool.go
@@ -7,6 +7,7 @@ import (
 	"fmt"
 	"io"
 	"os"
+	"slices"
 	"sort"
 
 	"github.com/zzet/gortex/internal/graph"
@@ -69,10 +70,11 @@ func (s *resolveGuardSpool) close() {
 }
 
 func (s *resolveGuardSpool) appendJobs(groups [][]reindexJob) error {
+	claimed := claimedRows(groups...)
 	for i := range groups {
 		for j := range groups[i] {
 			job := &groups[i][j]
-			if job.edge == nil || !guardCandidateJob(job) {
+			if job.edge == nil || !guardCandidateJob(job) || claimed[graph.EdgeIdentityFor(job.edge)] {
 				continue
 			}
 			payload := spoolSnapshotPersistedEdge(job.edge)
@@ -147,6 +149,71 @@ func guardCandidateJob(job *reindexJob) bool {
 	return origin == graph.OriginTextMatched || origin == graph.OriginASTInferred
 }
 
+// Two calls of one name on one line share a row when the guess for the inner one
+// is the function that the outer one names:
+//
+//	return zap.Bool(attr.Key, attr.Value.Bool())
+//
+// Taking that guess back would take the link of the outer call with it. So the
+// guard judges a guess only if no other link holds its row. And the outer call is
+// written first: the store keeps the first link of a row, with its origin.
+
+// claimedRows are the rows of the calls in groups that the guard does not judge.
+func claimedRows(groups ...[]reindexJob) map[graph.EdgeIdentity]bool {
+	rows := make(map[graph.EdgeIdentity]bool)
+	for _, jobs := range groups {
+		for i := range jobs {
+			job := &jobs[i]
+			if job.edge != nil && isCallLikeEdge(job.kind) && (job.restubRoundTrip || !guardCandidateJob(job)) {
+				rows[graph.EdgeIdentityFor(job.edge)] = true
+			}
+		}
+	}
+	return rows
+}
+
+// withoutSharedRows drops the guesses from jobs whose row is another link's: one
+// of jobs, or one that is stored already. It runs before jobs are written.
+func withoutSharedRows(store graph.Store, jobs []reindexJob) []reindexJob {
+	var guesses []*graph.Edge
+	for i := range jobs {
+		if guardCandidateJob(&jobs[i]) {
+			guesses = append(guesses, jobs[i].edge)
+		}
+	}
+	if len(guesses) == 0 {
+		return jobs
+	}
+	claimed, stored := claimedRows(jobs), loadEdgeLiveness(store, guesses)
+	return slices.DeleteFunc(jobs, func(job reindexJob) bool {
+		return guardCandidateJob(&job) && (claimed[graph.EdgeIdentityFor(job.edge)] || stored.holdsRow(job.edge))
+	})
+}
+
+// namedCallsFirst lets a call that is bound by more than its name trade places with
+// a guess for the same row that would be written before it. All other moves keep
+// their places: the store ends a transaction only where no row is needed on both
+// sides, and moves in the order of their callers touch fewer pages of its indexes.
+func namedCallsFirst(batch []graph.EdgeReindex) {
+	guesses := make(map[graph.EdgeIdentity]int) // the place of a guess for the row
+	for i, move := range batch {
+		if move.Edge == nil || !isCallLikeEdge(move.Edge.Kind) {
+			continue
+		}
+		row := graph.EdgeIdentityFor(move.Edge)
+		at, held := guesses[row]
+		guess := guardCandidateJob(&reindexJob{
+			kind: move.Edge.Kind, oldTo: move.OldTo, confidence: move.Edge.Confidence, origin: move.Edge.Origin,
+		})
+		if guess && !held {
+			guesses[row] = i
+		} else if !guess && held {
+			batch[at], batch[i] = batch[i], batch[at]
+			guesses[row] = i
+		}
+	}
+}
+
 func (s *resolveGuardSpool) beginRead() error {
 	if s.file == nil {
 		return nil
diff --git a/internal/resolver/resolve_job_liveness.go b/internal/resolver/resolve_job_liveness.go
index 0f6530020..de7c25fbb 100644
--- a/internal/resolver/resolve_job_liveness.go
+++ b/internal/resolver/resolve_job_liveness.go
@@ -6,6 +6,7 @@ import (
 	"encoding/json"
 	"math"
 	"reflect"
+	"slices"
 	"sort"
 
 	"github.com/zzet/gortex/internal/graph"
@@ -355,6 +356,17 @@ func (l resolveJobLiveness) containsEdge(edge *graph.Edge) bool {
 	return false
 }
 
+// holdsRow reports whether a link is stored in the row that edge resolved to.
+func (l resolveJobLiveness) holdsRow(edge *graph.Edge) bool {
+	row := graph.EdgeIdentityFor(edge)
+	if l.exact != nil {
+		return l.exact[row] != nil
+	}
+	return slices.ContainsFunc(l.candidates.Site(edge.From, edge.Line, edge.Kind), func(stored *graph.Edge) bool {
+		return stored != nil && graph.EdgeIdentityFor(stored) == row
+	})
+}
+
 func (l resolveJobLiveness) contains(job reindexJob) bool {
 	snapshot := job.preResolution
 	if !snapshot.valid {
diff --git a/internal/resolver/resolver.go b/internal/resolver/resolver.go
index cc77eabca..c70a6ca24 100644
--- a/internal/resolver/resolver.go
+++ b/internal/resolver/resolver.go
@@ -2394,6 +2394,7 @@ func (r *Resolver) ResolveAllContext(ctx context.Context) (retStats *ResolveStat
 				perWorkerJobs[i] = kept
 			}
 			if len(reindexBatch) > 0 {
+				namedCallsFirst(reindexBatch)
 				storeStart := time.Now()
 				applied := total.applyReindexesWithWindow(r.graph, reindexBatch, r.passReindexMaxWait)
 				applyStoreElapsed += time.Since(storeStart)
@@ -4931,6 +4932,8 @@ func (r *Resolver) applyIncrementalReindexesLocked(
 ) {
 	legs := r.applyLegs
 	if len(reindexBatch) > 0 {
+		jobs = withoutSharedRows(r.graph, jobs)
+		namedCallsFirst(reindexBatch)
 		applied := stats.applyReindexesWithWindow(r.graph, reindexBatch, r.passReindexMaxWait)
 		legs.lap("reindex")
 		recordRefusedRebindFiles := func() {
diff --git a/internal/resolver/shared_call_rows_test.go b/internal/resolver/shared_call_rows_test.go
new file mode 100644
index 000000000..01ff42ab0
--- /dev/null
+++ b/internal/resolver/shared_call_rows_test.go
@@ -0,0 +1,183 @@
+package resolver
+
+import (
+	"maps"
+	"testing"
+
+	"github.com/stretchr/testify/assert"
+	"github.com/stretchr/testify/require"
+
+	"github.com/zzet/gortex/internal/graph"
+)
+
+// Two calls of one line share a row when the guess for one is the function that
+// the other names. The guard takes such a guess back only from a row of its own,
+// whichever of the two is written first. The row keeps the origin of the other
+// call: answers hide a link that rests on a name only.
+func TestGuardLeavesARowThatAnotherCallHolds(t *testing.T) {
+	const (
+		caller = "pkg/a/a.go::Caller"
+		target = "pkg/b/b.go::Target"
+	)
+	call := func(to string, line int) *graph.Edge {
+		return &graph.Edge{From: caller, To: to, Kind: graph.EdgeCalls, FilePath: "pkg/a/a.go", Line: line}
+	}
+	guess := func() *graph.Edge { return call("unresolved::Target", 5) }
+	member := func() *graph.Edge { return call("unresolved::*.Target", 5) }
+	named := func() *graph.Edge { return call("unresolved::extern::example.org/pkg/b::Target", 5) }
+	checked := func() *graph.Edge {
+		edge := call(target, 5)
+		edge.Origin, edge.Confidence = graph.OriginASTResolved, 0.9
+		return edge
+	}
+	own := func(edge *graph.Edge) *graph.Edge {
+		copied := *edge
+		copied.Meta = maps.Clone(edge.Meta)
+		return &copied
+	}
+	all := func(r *Resolver) { r.ResolveAll() }
+	save := func(file string) func(r *Resolver) {
+		return func(r *Resolver) { r.ResolveFilesAndIncoming([]string{file}) }
+	}
+	for backend, open := range map[string]func(*testing.T) graph.Store{
+		"memory": func(*testing.T) graph.Store { return graph.New() },
+		"sqlite": openIdentitySQLite,
+	} {
+		for order, edges := range map[string][]*graph.Edge{
+			"named call first":           {named(), guess()},
+			"guess first":                {guess(), named()},
+			"guess of a member first":    {member(), named()},
+			"linked before":              {checked(), guess()},
+			"linked before, no origin":   {call(target, 5), member()},
+			"came back, then the guess":  {restubbedCall(caller, "pkg/a/a.go", 5, "Target", target, "", 0), member()},
+			"the guess, then came back":  {member(), restubbedCall(caller, "pkg/a/a.go", 5, "Target", target, "", 0)},
+			"two guesses":                {guess(), member()},
+			"guess in its row":           {guess()},
+			"guess of a member, its row": {member()},
+			"named in its row":           {named()},
+			"named on the next line":     {guess(), call("unresolved::extern::example.org/pkg/b::Target", 6)},
+		} {
+			for scope, resolve := range map[string]func(r *Resolver){
+				"whole": all, "caller saved": save("pkg/a/a.go"), "function saved": save("pkg/b/b.go"), "name declared elsewhere": save("pkg/d/d.go"),
+			} {
+				t.Run(backend+"/"+order+"/"+scope, func(t *testing.T) {
+					g := open(t)
+					guardFixture(t, g, own(edges[0]))
+					g.AddBatch([]*graph.Node{
+						{ID: "pkg/d/d.go", Kind: graph.KindFile, Name: "d.go", FilePath: "pkg/d/d.go", Language: "go"},
+						{ID: "pkg/d/d.go::Target", Kind: graph.KindType, Name: "Target", FilePath: "pkg/d/d.go", Language: "go"},
+					}, nil)
+					for _, edge := range edges[1:] {
+						g.AddBatch(nil, []*graph.Edge{own(edge)})
+					}
+					resolve(scopedResolver(t, g))
+					linked := map[int]*graph.Edge{}
+					for _, edge := range g.GetOutEdges(caller) {
+						if edge.Kind == graph.EdgeCalls && edge.To == target {
+							linked[edge.Line] = edge
+						}
+					}
+					switch order {
+					case "two guesses", "guess in its row", "guess of a member, its row":
+						assert.Empty(t, linked)
+					case "named in its row", "named call first", "guess first", "guess of a member first":
+						if scope != "whole" && scope != "caller saved" {
+							return // Such a save does not resolve the named call.
+						}
+						fallthrough
+					case "linked before", "linked before, no origin":
+						require.Contains(t, linked, 5)
+						assert.NotEqual(t, graph.OriginTextMatched, linked[5].Origin)
+					case "came back, then the guess", "the guess, then came back":
+						if scope == "function saved" {
+							require.Contains(t, linked, 5)
+						}
+					case "named on the next line":
+						assert.NotContains(t, linked, 5)
+					}
+				})
+			}
+		}
+	}
+}
+
+// Only the links of one row trade places. The rest of a write keeps its order.
+func TestNamedCallsFirstMovesOnlyTheLinksOfOneRow(t *testing.T) {
+	const (
+		guess  = "unresolved::Target"
+		member = "unresolved::*.Target"
+		named  = "unresolved::extern::example.org/pkg/b::Target"
+	)
+	move := func(oldTo string, line int) graph.EdgeReindex {
+		return graph.EdgeReindex{OldTo: oldTo, Edge: &graph.Edge{
+			From: "pkg/a/a.go::Caller", To: "pkg/b/b.go::Target", Kind: graph.EdgeCalls, FilePath: "pkg/a/a.go", Line: line,
+		}}
+	}
+	argument := move(guess, 5)
+	argument.Edge.Kind = graph.EdgeArgOf
+	many := make([]graph.EdgeReindex, 40)
+	swapped := make([]int, len(many))
+	for i := range many {
+		many[i], swapped[i] = move(guess, i+1), i
+	}
+	many[30] = move(named, many[11].Edge.Line)
+	swapped[11], swapped[30] = 30, 11
+	for name, c := range map[string]struct {
+		batch []graph.EdgeReindex
+		want  []int // the earlier places, in the new order
+	}{
+		"guess, named":                {[]graph.EdgeReindex{move(guess, 5), move(named, 5)}, []int{1, 0}},
+		"named, guess":                {[]graph.EdgeReindex{move(named, 5), move(guess, 5)}, []int{0, 1}},
+		"two guesses, named":          {[]graph.EdgeReindex{move(guess, 5), move(member, 5), move(named, 5)}, []int{2, 1, 0}},
+		"guess, named, named":         {[]graph.EdgeReindex{move(guess, 5), move(named, 5), move(named, 5)}, []int{1, 2, 0}},
+		"named, guess, named":         {[]graph.EdgeReindex{move(named, 5), move(guess, 5), move(named, 5)}, []int{0, 2, 1}},
+		"another line, kind, nothing": {[]graph.EdgeReindex{argument, move(guess, 6), {}, move(named, 5)}, []int{0, 1, 2, 3}},
+		"many guesses, one row":       {many, swapped},
+	} {
+		t.Run(name, func(t *testing.T) {
+			var want []graph.EdgeReindex
+			for _, place := range c.want {
+				want = append(want, c.batch[place])
+			}
+			namedCallsFirst(c.batch)
+			require.Len(t, c.batch, len(want))
+			for i := range want {
+				assert.Same(t, want[i].Edge, c.batch[i].Edge, "place %d", i)
+			}
+		})
+	}
+}
+
+// A write of the guard that is refused is repeated by the next pass. It takes
+// back the same guesses then, and no others.
+func TestRepeatedGuardWriteLeavesARowThatAnotherCallHolds(t *testing.T) {
+	const (
+		caller = "pkg/a/a.go::Caller"
+		target = "pkg/b/b.go::Target"
+	)
+	for scope, resolve := range map[string]func(r *Resolver){
+		"whole":        func(r *Resolver) { r.ResolveAll() },
+		"caller saved": func(r *Resolver) { r.ResolveFilesAndIncoming([]string{"pkg/a/a.go"}) },
+	} {
+		t.Run(scope, func(t *testing.T) {
+			store := openRefusingReindexStore(t)
+			store.refuseFunc = refuseOnceMatching(batchHasGuardRevert(caller))
+			guardFixture(t, store, &graph.Edge{From: caller, To: "unresolved::Target", Kind: graph.EdgeCalls, FilePath: "pkg/a/a.go", Line: 5})
+			store.AddBatch(nil, []*graph.Edge{
+				{From: caller, To: "unresolved::extern::example.org/pkg/b::Target", Kind: graph.EdgeCalls, FilePath: "pkg/a/a.go", Line: 5},
+				{From: caller, To: "unresolved::Target", Kind: graph.EdgeCalls, FilePath: "pkg/a/a.go", Line: 7},
+			})
+			r := scopedResolver(t, store)
+			resolve(r)
+			require.Equal(t, 1, store.refused)
+			resolve(r)
+			var lines []int
+			for _, edge := range store.GetOutEdges(caller) {
+				if edge.Kind == graph.EdgeCalls && edge.To == target {
+					lines = append(lines, edge.Line)
+				}
+			}
+			assert.Equal(t, []int{5}, lines, "the guess on line 7 is taken back, the call on line 5 stays")
+		})
+	}
+}
diff --git a/internal/resolver/version.go b/internal/resolver/version.go
index 9432a8106..71bdbf711 100644
--- a/internal/resolver/version.go
+++ b/internal/resolver/version.go
@@ -94,6 +94,7 @@ import (
 // to a function of another package but through a dot import.
 // A Go link to one of several functions with the same name in the caller's
 // folder carries no origin, so answers show it instead of hiding it.
+// Taking a guessed call back keeps another call's link in the same row.
 const ResolutionSemanticsVersion = 27
 
 // resolverVersionDomain versions the ENCODING below, not the contract. Two
PATCH_END
i=internal/indexer r=internal/resolver
one=TestTakingAGuessBackKeepsTheOtherCallOfTheLine two='TestGuardLeavesARowThat|TestNamedCallsFirst|TestRepeatedGuardWrite'
golist() { # every package with its tests can be loaded
  go list -test ./... > "$work/list.txt" 2> "$work/list.err" || { cat "$work/list.err"; return 1; }
  ! grep -v '^go: downloading ' "$work/list.err" || return 1
  echo "$(wc -l < "$work/list.txt") packages"
}
git apply --index "$work/fix.patch" || exit 1
git diff --cached --stat | tail -n 12
case "${PART:?}" in
  1)
    step "go list with tests" golist
    step "build, and vet with each half's tag" vet
    step "go vet of the resolver" go vet ./$r/
    step "the tests of the resolver" go test "${race[@]}" -count=1 -v -run "$two" ./$r/
    step "the test of the indexer" go test "${race[@]}" -count=1 -v -run $one ./$i/
    ;;
  5)
    echo "===== without the fix: which of the tests fail"
    for f in resolver resolve_guard_spool resolve_job_liveness; do cp "$r/$f.go" "$work/$f.fixed"; git show "HEAD:$r/$f.go" > "$r/$f.go"; done
    printf 'package resolver\n\nimport "github.com/zzet/gortex/internal/graph"\n\nfunc namedCallsFirst([]graph.EdgeReindex) {}\n' > $r/unfixed.go
    go test -count=1 -v -run "$two" ./$r/ > "$work/unfixed1.log" 2>&1
    grep -E '^ *--- |^(ok|FAIL|panic)' "$work/unfixed1.log" | sed 's/ (.*//' | sort | head -120
    go test -count=1 -v -run $one ./$i/ > "$work/unfixed2.log" 2>&1
    grep -E '^ *--- |^(ok|FAIL|panic)' "$work/unfixed2.log"
    grep -A70 'Error Trace' "$work/unfixed2.log" | grep -E '^ *[-+] |Error Trace' | cut -c1-240 | head -90
    for f in resolver resolve_guard_spool resolve_job_liveness; do cp "$work/$f.fixed" "$r/$f.go"; done
    rm $r/unfixed.go
    git diff --stat
    claims='claimed[graph.EdgeIdentityFor(job.edge)] || stored.holdsRow(job.edge)'
    without $r/resolve_guard_spool.go "$claims" 'claimed == nil || stored.holdsRow(job.edge)' ./$r/ "$two"
    without $r/resolve_guard_spool.go "$claims" 'claimed[graph.EdgeIdentityFor(job.edge)] || stored.holdsRow(&graph.Edge{})' ./$r/ "$two"
    without $r/resolve_guard_spool.go ' || claimed[graph.EdgeIdentityFor(job.edge)] {' ' || len(claimed) < 0 {' ./$r/ "$two"
    without $r/resolve_guard_spool.go 'job.restubRoundTrip || !guardCandidateJob(job)' '!guardCandidateJob(job)' ./$r/ "$two"
    without $r/resolver.go $'				namedCallsFirst(reindexBatch)\n				storeStart' '				storeStart' ./$r/ "$two"
    without $r/resolver.go $'		namedCallsFirst(reindexBatch)\n		applied' '		applied' ./$r/ "$two"
    without $r/resolve_guard_spool.go 'if guess && !held {' 'if guess {' ./$r/ "$two"
    without $r/resolve_guard_spool.go $'batch[i], batch[at]\n			guesses[row] = i' 'batch[i], batch[at]' ./$r/ "$two"
    MAYBE=1 without $r/resolver.go $'		jobs = withoutSharedRows(r.graph, jobs)\n' '' ./$i/ $one
    MAYBE=1 without $r/resolve_guard_spool.go "$claims" 'claimed == nil || stored.holdsRow(job.edge)' ./$i/ $one
    MAYBE=1 without $r/resolve_guard_spool.go "$claims" 'claimed[graph.EdgeIdentityFor(job.edge)] || stored.holdsRow(&graph.Edge{})' ./$i/ $one
    ;;
  2)
    step "every test of the resolver" go test "${race[@]}" -count=1 -timeout 40m ./$r/
    step "lint" lint
    ;;
  3)
    step "tests of saves, starts and links" go test "${race[@]}" -count=1 -timeout 70m -run 'Save|Start|Argument|Link|Fresh|Parity|GoMod|Guard|Restub|Incoming|Dataflow|External|PreEnrich|Whole|Upgrade|Incremental' ./$i/
    ;;
  4)
    step "twenty times: the tests of the resolver" go test "${race[@]}" -count=20 -run "$two" ./$r/
    step "twenty times: the test of the indexer" go test "${race[@]}" -count=20 -timeout 60m -run $one ./$i/
    ;;
  *) exit 2 ;;
esac
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
