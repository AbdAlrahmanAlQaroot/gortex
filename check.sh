#!/bin/bash
# Checks how a daemon start gets over writes that its store refused.
# Part 1: a refused resolve pass is repeated at once, a refused write of the
# dataflow step after it only for its files, and a later retry derives the links
# after a second refusal.
# Part 2: the same with one commit more, which repeats the derived steps as well.
# Part 3: the indexer's tests, what the second try of the dataflow step costs, and
# how long single writes hold the write lock.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
BASE=746e96d19785d982e2910d4c55bfa7d06675ab7d
FIRST=0da604ac65d9f3d6cd5614c8c65067517511936f
if [ "$PART" != 2 ]; then git worktree add -q --detach "$RUNNER_TEMP/first" $FIRST && cd "$RUNNER_TEMP/first" || exit 1; fi
echo "at $(git log -1 --format='%H %s')"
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

same='^TestRefusedStartupWriteLeavesTheSameGraph$'
late='^TestIncompleteStartupWaitsForTheDerivedLinks$'
once='^TestLostArgumentLinksAreReportedOncePerPass$'
exact='^TestStartupGraphComparisonSeesEveryOtherDifference$'
new='^(TestRefusedStartupWriteLeavesTheSameGraph|TestIncompleteStartupWaitsForTheDerivedLinks|TestLostArgumentLinksAreReportedOncePerPass|TestStartupGraphComparisonSeesEveryOtherDifference|TestWarmupCompletionAfterResolveFailure)$'
test=cmd/gortex/daemon_warmup_refused_write_test.go
red() { local what=$1 tests=$2; breaks "$what" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$tests" ./cmd/gortex; undo; }
lint() {
  local url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
  (mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
    grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
  GOFLAGS="${RACE[*]}" passes "golangci-lint of $*" "$OUT/lint/golangci-lint" run --timeout=20m "$@"
}
daemon() {
  mapfile -t files < <(git diff --name-only --diff-filter=d "$BASE" HEAD -- '*.go')
  printf 'changed: %s\n' "${files[@]}"
  unformatted=$(gofmt -s -l "${files[@]}")
  if [ -z "$unformatted" ]; then say "ok   gofmt"; else say "BAD  gofmt $unformatted"; gofmt -s -d $unformatted; failed=1; fi
  passes "the daemon's tests compile" go test "${RACE[@]}" -c -o "$OUT/daemon.test" ./cmd/gortex
  passes "the new daemon tests, 5 times" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.count=5 -test.timeout=20m -test.run '$new'"
  cat >cmd/gortex/every_refusal_for_check_test.go <<'GO'
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/graph"
)

// Refuses every batch of a small start once, one start per batch: each time the
// start has to repeat the pass once, or only the refused files if it was a write
// of the dataflow step, end complete and have the same graph. With
// DERIVED_REPEAT=no it is the commit that does not repeat the derived steps yet:
// a refused write of theirs has to show the known gap.
func TestEveryRefusalForCheck(t *testing.T) {
	t.Setenv("GORTEX_PARSER_ISOLATION", "0")
	t.Setenv("GORTEX_RESOLVE_CHUNK_SIZE", "16")
	repo := writeShelfRepository(t)
	normal := runColdStart(t, repo, refuseNone)
	require.NoError(t, normal.warmup.resolveErr)
	want := normal.graph()
	fmt.Printf("REFUSAL none: %d lines, %d batches, %d of them before the references were queryable; whole resolve passes %d, derived passes %d\n", len(want.lines), normal.batches, normal.readyBatches, normal.resolvePasses(), normal.derivedPasses())
	for refuse := int64(1); refuse <= normal.batches; refuse++ {
		t.Run(fmt.Sprint(refuse), func(t *testing.T) {
			first, size := "", 0
			start := runColdStart(t, repo, func(batch int64, targets []string) bool {
				if batch != refuse {
					return false
				}
				first, size = targets[0], len(targets)
				return true
			})
			step := "none"
			lifted := start.logs.FilterMessageSnippet("lifted the links of its files again").Len()
			repeats := start.logs.FilterMessageSnippet("repeating the pass").All()
			if len(repeats) > 0 {
				step = fmt.Sprint(repeats[0].ContextMap()["error"])
			}
			missing, extra := want.differences(start.graph())
			fmt.Printf("REFUSAL %d: %d links, first to %s; reported by %q; pass repeated %d, files lifted again %d, resolve passes %d, derived passes %d, reports %d, missing %d, extra %d, error %v\n", refuse, size, first, step, len(repeats), lifted, start.resolvePasses(), start.derivedPasses(), len(start.reports()), len(missing), len(extra), start.warmup.resolveErr)
			for _, line := range missing {
				fmt.Printf("  only in the normal start: %s\n", line)
			}
			for _, line := range extra {
				fmt.Printf("  only in the refused start: %s\n", line)
			}
			if os.Getenv("DERIVED_REPEAT") == "no" && toOutsideCall(first) {
				if len(repeats)+lifted != 0 || len(missing) != 1 || len(extra) != 1 {
					t.Errorf("batch %d: not the known gap", refuse)
				}
				return
			}
			if start.warmup.resolveErr != nil || len(repeats)+lifted != 1 || len(start.reports()) != 1 || len(missing)+len(extra) > 0 {
				t.Errorf("batch %d: not one repeat and one report, an error, or another graph", refuse)
			}
		})
	}
}

// Prints which evidence the store has for an argument that is the result of a
// call: after a first index, and after a save that adds such an argument.
func TestEvidenceAfterASaveForCheck(t *testing.T) {
	t.Setenv("GORTEX_PARSER_ISOLATION", "0")
	repo := writeShelfRepository(t)
	start := runColdStart(t, repo, refuseNone)
	show := func(when string) {
		called := map[string]bool{}
		for _, n := range start.store.AllNodes() {
			called[n.ID] = n.Kind == graph.KindFunction || n.Kind == graph.KindMethod
		}
		var lines []string
		for _, e := range start.store.AllEdges() {
			if e.Kind == graph.EdgeArgOf && called[e.From] && strings.HasSuffix(e.FilePath, "main.go") {
				lines = append(lines, fmt.Sprintf("EVIDENCE %s, line %d: %s -> %s: %s %.1f %v", when, e.Line, e.From, e.To, e.Origin, e.Confidence, e.Meta))
			}
		}
		slices.Sort(lines)
		fmt.Println(strings.Join(lines, "\n"))
	}
	show("after a first index")
	path := filepath.Join(repo, "main.go")
	body, err := os.ReadFile(path)
	require.NoError(t, err)
	body = append(body, "\nfunc again() { _ = shelf0.Fill(shelf0.NewCart(shelf0.NewDisk()), nil) }\n"...)
	require.NoError(t, os.WriteFile(path, body, 0o644))
	idx := start.state.multiIndexer.GetIndexer("shop")
	require.NotNil(t, idx)
	require.NoError(t, idx.IndexFile(path))
	show("after a save")
}

// Prints what a start does whose writes to parameters, to outside calls or of
// every kind are refused every time.
func TestConstantRefusalForCheck(t *testing.T) {
	t.Setenv("GORTEX_PARSER_ISOLATION", "0")
	repo := writeShelfRepository(t)
	for name, match := range map[string]func(string) bool{"to parameters": toParameter, "to outside calls": toOutsideCall, "all": func(string) bool { return true }} {
		links := 0
		start := runColdStart(t, repo, func(_ int64, targets []string) bool {
			if !slices.ContainsFunc(targets, match) {
				return false
			}
			links += len(targets)
			return true
		})
		fmt.Printf("CONSTANT %s: %d links lost, resolve passes %d, derived passes %d, error %v\n", name, links, start.resolvePasses(), start.derivedPasses(), start.warmup.resolveErr)
		for _, report := range start.reports() {
			fmt.Printf("CONSTANT %s:   %s\n", name, report)
		}
	}
}
GO
  passes "every single batch refused once" go test "${RACE[@]}" -v -count=1 -timeout=40m -run '^TestEveryRefusalForCheck$' ./cmd/gortex
  grep -E '^REFUSAL|^  only in' "$OUT/last.txt" | cut -c1-600 | head -n 300
  passes "refused every time (information only)" go test "${RACE[@]}" -v -count=1 -run '^TestConstantRefusalForCheck$' ./cmd/gortex
  grep '^CONSTANT' "$OUT/last.txt" | cut -c1-400
  passes "the evidence after a save (information only)" go test "${RACE[@]}" -v -count=1 -run '^TestEvidenceAfterASaveForCheck$' ./cmd/gortex
  grep '^EVIDENCE' "$OUT/last.txt" | cut -c1-400
  rm cmd/gortex/every_refusal_for_check_test.go
}
related() {
  passes "related daemon tests" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.timeout=40m -test.run 'Warmup|Startup|Refus|DaemonHealth|Readiness|Shutdown|Teardown|InitStore|IndexRepoForInit|BareRoot|GlobalWork'"
  passes "go vet" go vet "${RACE[@]}" ./cmd/gortex
}

case $PART in
1)
  export DERIVED_REPEAT=no
  daemon
  swap internal/indexer/dataflow.go 'if len(refusedFiles) > 0 {' 'if len(refusedFiles) < 0 {'
  red "the second try of the dataflow step" "$same"
  swap internal/indexer/dataflow.go 'complete = refusedRebinds(g) == refusedBefore' '_ = refusedBefore'
  red "the report of a refused second try" "$once"
  swap $test 'e.Kind == graph.EdgeArgOf && called[e.From]' 'e.Kind == graph.EdgeArgOf'
  red "the limit to results of calls in the comparison" "$exact"
  swap $test '"go_selector": "example.com/" + path.Dir(file) + "::" + name' '"go_selector": link.To'
  red "the exact import in the comparison" "$exact"
  swap cmd/gortex/daemon_warmup_completion.go $'\treturn pass(ctx)\n' $'\treturn err\n'
  red "the repeated pass" "$new"
  swap cmd/gortex/daemon_warmup_completion.go 'warmup.globalWork.end()' '_ = warmup'
  red "the end of the record" "$late"
  swap internal/indexer/workspace_resolve.go 'if refusedRebinds(mi.graph) != refusedBefore {' 'if refusedBefore < 0 {'
  red "the check for dropped writes in the retry" "$late"
  swap internal/indexer/workspace_resolve.go 'mi.runGlobalGraphPassesTopologyHeld(ctx, nil, false)' '_ = mi'
  red "the derived links in the retry" "$late"
  related
  lint ./internal/indexer/ ./cmd/gortex/
  ;;
2)
  daemon
  swap cmd/gortex/daemon_state.go 'state.multiIndexer.FailOnRefusedWrite("derive links at startup", func() {' 'func(steps func()) error { steps(); return nil }(func() {'
  red "the report of the derived steps" "$same"
  swap cmd/gortex/daemon_state.go $'\tif derivedErr != nil {\n' $'\tif derivedErr != nil && ctx.Err() != nil {\n'
  red "the incomplete end after a second refusal of a derived step" "$late"
  related
  lint ./cmd/gortex/
  ;;
3)
  cat >internal/graph/store_sqlite/holds_for_check_test.go <<'GO'
package store_sqlite

import (
	"fmt"
	"math/rand/v2"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/graph"
)

// Prints how long one write of a whole repository holds the write lock: the
// change history of its functions, and its removal.
func TestHoldsForCheck(t *testing.T) {
	s := openPurgeStore(t)
	rng := rand.New(rand.NewPCG(1, 2))
	repos := []struct {
		name  string
		files int
	}{{"small", 5000}, {"large", 20000}}
	for _, repo := range repos {
		const perFile, calls = 10, 10
		total := repo.files * perFile
		id := func(n int) string {
			return fmt.Sprintf("%s/pkg%d/file%d.go::Function%d", repo.name, n/1000, n/perFile, n)
		}
		history := make([]graph.ChurnEnrichment, total)
		var nodes []*graph.Node
		var edges []*graph.Edge
		started := time.Now()
		for n := range total {
			file, name, _ := strings.Cut(id(n), "::")
			nodes = append(nodes, &graph.Node{ID: id(n), Kind: graph.KindFunction, Name: name, FilePath: file, StartLine: n%perFile*20 + 1, EndLine: n%perFile*20 + 18, Language: "go", RepoPrefix: repo.name})
			history[n] = graph.ChurnEnrichment{NodeID: id(n), CommitCount: 3, AgeDays: 40, ChurnRate: 0.5, LastAuthor: "someone@example.com", LastCommitAt: "2026-01-02T03:04:05Z", HeadSHA: strings.Repeat("a", 40), Branch: "main", ComputedAt: "2026-01-02T03:04:05Z"}
			for c := range calls {
				edges = append(edges, &graph.Edge{From: id(n), To: id(rng.IntN(total)), Kind: graph.EdgeCalls, FilePath: file, Line: n%perFile*20 + c + 1, Origin: graph.OriginASTResolved, Confidence: 0.9})
			}
			if len(nodes) == 2000 || n == total-1 {
				s.AddBatch(nodes, edges)
				nodes, edges = nil, nil
			}
		}
		fmt.Printf("HOLD %s: %d functions, %d calls written in %s\n", repo.name, total, total*calls, time.Since(started).Round(time.Millisecond))
		started = time.Now()
		require.NoError(t, s.BulkSetChurn(repo.name, history))
		fmt.Printf("HOLD %s: the history of %d functions in one write: %s\n", repo.name, total, time.Since(started).Round(time.Millisecond))
	}
	for _, repo := range repos {
		started := time.Now()
		require.NoError(t, s.PurgeRepo(repo.name))
		fmt.Printf("HOLD %s: the removal in one write: %s\n", repo.name, time.Since(started).Round(time.Millisecond))
	}
}
GO
  passes "how long single writes hold the lock (information only)" go test -v -count=1 -timeout=40m -run '^TestHoldsForCheck$' ./internal/graph/store_sqlite
  grep '^HOLD' "$OUT/last.txt"
  rm internal/graph/store_sqlite/holds_for_check_test.go
  cat >internal/indexer/lift_cost_for_check_test.go <<'GO'
//go:build !gortex_indexer_sharded || gortex_indexer_shard1

package indexer

import (
	"context"
	"fmt"
	"math/rand/v2"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"go.uber.org/zap"
	"go.uber.org/zap/zaptest/observer"

	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/graph/store_sqlite"
)

// refuseOneWrite refuses the write with the number refuse.
type refuseOneWrite struct {
	*store_sqlite.Store
	writes, refuse, refused int64
}

func (s *refuseOneWrite) RefusedRebinds() int64 { return s.refused }

func (s *refuseOneWrite) ReindexEdges(batch []graph.EdgeReindex) {
	s.writes++
	if s.writes == s.refuse {
		s.refused++
		return
	}
	s.Store.ReindexEdges(batch)
}

// Prints how long the dataflow step takes on a store with 2.5 million links, how
// long its second try for one refused write, and how long the step again.
func TestCostOfTheSecondTryForCheck(t *testing.T) {
	backend, err := store_sqlite.Open(filepath.Join(t.TempDir(), "store.sqlite"))
	require.NoError(t, err)
	t.Cleanup(func() { _ = backend.Close() })
	const total, perFile, calls = 200000, 10, 10
	rng := rand.New(rand.NewPCG(1, 2))
	id := func(n int) string { return fmt.Sprintf("large/pkg%d/file%d.go::Function%d", n/1000, n/perFile, n) }
	var nodes []*graph.Node
	var edges []*graph.Edge
	started, args := time.Now(), 0
	for n := range total {
		file, name, _ := strings.Cut(id(n), "::")
		param := id(n) + "#param:value"
		nodes = append(nodes,
			&graph.Node{ID: id(n), Kind: graph.KindFunction, Name: name, FilePath: file, StartLine: n%perFile*20 + 1, Language: "go", RepoPrefix: "large"},
			&graph.Node{ID: param, Kind: graph.KindParam, Name: "value", FilePath: file, StartLine: n%perFile*20 + 1, Language: "go", RepoPrefix: "large", Meta: map[string]any{"position": 0}})
		edges = append(edges, &graph.Edge{From: param, To: id(n), Kind: graph.EdgeParamOf, FilePath: file, Line: n%perFile*20 + 1})
		for c := range calls {
			callee, line := id(rng.IntN(total)), n%perFile*20+c+1
			edges = append(edges, &graph.Edge{From: id(n), To: callee, Kind: graph.EdgeCalls, FilePath: file, Line: line, Origin: graph.OriginASTResolved, Confidence: 0.9})
			if c < 3 && n%2 == 0 {
				args++
				edges = append(edges, &graph.Edge{From: param, To: callee, Kind: graph.EdgeArgOf, FilePath: file, Line: line, Origin: graph.OriginASTInferred, Meta: map[string]any{"arg_position": 0}})
			}
		}
		if len(nodes) >= 4000 || n == total-1 {
			backend.AddBatch(nodes, edges)
			nodes, edges = nil, nil
		}
	}
	fmt.Printf("LIFT store: %d functions, %d calls, %d arguments written in %s\n", total, total*calls, args, time.Since(started).Round(time.Millisecond))

	store := &refuseOneWrite{Store: backend, refuse: 70}
	core, logs := observer.New(zap.InfoLevel)
	for _, run := range []string{"one write refused", "the whole step again"} {
		started = time.Now()
		complete, err := liftDataflowParams(context.Background(), store, zap.New(core))
		require.NoError(t, err)
		require.True(t, complete)
		fmt.Printf("LIFT %s: %s in all\n", run, time.Since(started).Round(time.Millisecond))
		for _, entry := range logs.TakeAll() {
			fmt.Printf("LIFT %s:   %s %v\n", run, entry.Message, entry.ContextMap())
		}
	}
	require.EqualValues(t, 1, store.refused)
	left := 0
	for edge := range backend.EdgesByKind(graph.EdgeArgOf) {
		if !strings.Contains(edge.To, "#param:") {
			left++
		}
	}
	require.Zero(t, left, "arguments without their parameter")
}
GO
  passes "what the second try of the dataflow step costs (information only)" go test -tags gortex_indexer_sharded,gortex_indexer_shard1 -v -count=1 -timeout=40m -run '^TestCostOfTheSecondTryForCheck$' ./internal/indexer
  grep '^LIFT' "$OUT/last.txt" | cut -c1-600
  rm internal/indexer/lift_cost_for_check_test.go
  for half in 1 2; do
    tags=(-tags "gortex_indexer_sharded,gortex_indexer_shard$half")
    passes "indexer half $half compiles" go test "${RACE[@]}" "${tags[@]}" -c -o "$OUT/indexer$half.test" ./internal/indexer/
    passes "go vet, indexer half $half" go vet "${RACE[@]}" "${tags[@]}" ./internal/indexer/
    passes "related indexer tests, half $half" bash -c "cd internal/indexer && '$OUT/indexer$half.test' -test.v -test.timeout=30m -test.run 'Refus|RetryBacklog|PreEnrich|PendingRetry|StartupResolve|PointRetry|PerRepoIndexerResolver|IncrementalDerived|EndBatch|GlobalPass|MasterResolve|Dataflow|DeferredReceipt|FallbackWhole|TeardownBatch'"
  done
  ;;
esac
say "end of part $PART after $(clock), failed=$failed"
exit $failed
