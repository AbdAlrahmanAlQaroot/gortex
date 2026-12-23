#!/bin/bash
# Checks how a daemon start gets over writes that its store refused: a refused
# startup pass is repeated at once, also when only its dataflow step or a derived
# step lost a write, and a later retry derives the links after a second refusal.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
BASE=746e96d19785d982e2910d4c55bfa7d06675ab7d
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
new='^(TestRefusedStartupWriteLeavesTheSameGraph|TestIncompleteStartupWaitsForTheDerivedLinks|TestWarmupCompletionAfterResolveFailure)$'
red() { local what=$1 tests=$2; breaks "$what" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$tests" ./cmd/gortex; undo; }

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
// start has to repeat the pass once, end complete and have the same graph.
func TestEveryRefusalForCheck(t *testing.T) {
	t.Setenv("GORTEX_PARSER_ISOLATION", "0")
	t.Setenv("GORTEX_RESOLVE_CHUNK_SIZE", "16")
	repo := writeShelfRepository(t)
	normal := runColdStart(t, repo, refuseNone)
	require.NoError(t, normal.warmup.resolveErr)
	want := normal.graph()
	fmt.Printf("REFUSAL none: %d lines, %d batches, %d of them before the references were queryable\n", len(want), normal.batches, normal.readyBatches)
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
			repeats := start.logs.FilterMessage("daemon: the store refused a write of a startup pass; repeating the pass").All()
			if len(repeats) > 0 {
				step = fmt.Sprint(repeats[0].ContextMap()["error"])
			}
			got := start.graph()
			missing, extra := onlyIn(want, got), onlyIn(got, want)
			fmt.Printf("REFUSAL %d: %d links, first to %s; reported by %q; repeated %d, missing %d, extra %d, error %v\n", refuse, size, first, step, len(repeats), len(missing), len(extra), start.warmup.resolveErr)
			for _, line := range missing {
				fmt.Printf("  only in the normal start: %s\n", line)
			}
			for _, line := range extra {
				fmt.Printf("  only in the refused start: %s\n", line)
			}
			if start.warmup.resolveErr != nil || len(repeats) != 1 || len(missing)+len(extra) > 0 {
				t.Errorf("batch %d: not one repeat, an error, or another graph", refuse)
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
GO
passes "every single batch refused once" go test "${RACE[@]}" -v -count=1 -timeout=40m -run '^TestEveryRefusalForCheck$' ./cmd/gortex
grep -E '^REFUSAL|^  only in' "$OUT/last.txt" | cut -c1-600 | head -n 300
passes "the evidence after a save (information only)" go test "${RACE[@]}" -v -count=1 -run '^TestEvidenceAfterASaveForCheck$' ./cmd/gortex
grep '^EVIDENCE' "$OUT/last.txt" | cut -c1-400
rm cmd/gortex/every_refusal_for_check_test.go

swap internal/indexer/multi.go $'\t\t\terr = liftErr\n' $'\t\t\t_ = liftErr\n'
red "the report of the dataflow step" "$same"
swap cmd/gortex/daemon_state.go 'state.multiIndexer.FailOnRefusedWrite("derive links at startup", func() {' 'func(steps func()) error { steps(); return nil }(func() {'
red "the report of the derived steps" "$same"
swap cmd/gortex/daemon_state.go $'\tif derivedErr != nil {\n' $'\tif derivedErr != nil && ctx.Err() != nil {\n'
red "the incomplete end after a second refusal of a derived step" "$late"
swap cmd/gortex/daemon_warmup_completion.go $'\treturn pass(ctx)\n' $'\treturn err\n'
red "the repeated pass" "$new"
swap cmd/gortex/daemon_warmup_completion.go 'warmup.globalWork.end()' '_ = warmup'
red "the end of the record" "$late"
swap internal/indexer/workspace_resolve.go 'if refusedRebinds(mi.graph) != refusedBefore {' 'if refusedBefore < 0 {'
red "the check for dropped writes in the retry" "$late"
swap internal/indexer/workspace_resolve.go 'mi.runGlobalGraphPassesTopologyHeld(ctx, nil, false)' '_ = mi'
red "the derived links in the retry" "$late"

passes "related daemon tests" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.timeout=40m -test.run 'Warmup|Startup|Refus|DaemonHealth|Readiness|Shutdown|Teardown|InitStore|IndexRepoForInit|BareRoot|GlobalWork'"
passes "go vet" go vet "${RACE[@]}" ./cmd/gortex
url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
(mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
  grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
GOFLAGS="${RACE[*]}" passes "golangci-lint of the changed packages" "$OUT/lint/golangci-lint" run --timeout=20m ./internal/indexer/ ./cmd/gortex/
for half in 1 2; do
  tags=(-tags "gortex_indexer_sharded,gortex_indexer_shard$half")
  passes "indexer half $half compiles" go test "${RACE[@]}" "${tags[@]}" -c -o "$OUT/indexer$half.test" ./internal/indexer/
  passes "go vet, indexer half $half" go vet "${RACE[@]}" "${tags[@]}" ./internal/indexer/
  passes "related indexer tests, half $half" bash -c "cd internal/indexer && '$OUT/indexer$half.test' -test.v -test.timeout=30m -test.run 'Refus|RetryBacklog|PreEnrich|PendingRetry|StartupResolve|PointRetry|PerRepoIndexerResolver|IncrementalDerived|EndBatch|GlobalPass|MasterResolve|Dataflow|DeferredReceipt|FallbackWhole|TeardownBatch'"
done
say "end of part $PART after $(clock), failed=$failed"
exit $failed
