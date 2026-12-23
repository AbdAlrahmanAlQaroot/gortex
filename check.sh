#!/bin/bash
# Checks how a daemon start gets over writes that its store refused: a rebind
# waits out the store's own index build (but not while the daemon stops), a
# refused startup pass is repeated at once, and a later retry derives its links.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
BASE=746e96d19785d982e2910d4c55bfa7d06675ab7d
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
STORE=internal/graph/store_sqlite
OUT=$RUNNER_TEMP/out; mkdir -p "$OUT"
failed=0
say() { echo "RESULT $*"; }
clock() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }
# passes <what> <command...>: the command has to succeed.
passes() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "ok   $what ($(clock)): $(grep -c '^ *--- PASS' "$OUT/last.txt") passed, $(tail -n 1 "$OUT/last.txt" | cut -c1-120)"
  else say "BAD  $what ($(clock))"; failed=1; grep -nE '^ *--- FAIL|^panic|DATA RACE|_test.go:[0-9]+:|\.go:[0-9]+:[0-9]+:' "$OUT/last.txt" | cut -c1-600 | head -n 60; echo ...; tail -n 80 "$OUT/last.txt" | cut -c1-900; fi
}
# breaks <what> <command...>: the command has to fail in a test, not in the build.
breaks() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "BAD  without $what ($(clock)): still passes"; failed=1
  elif grep -q '^ *--- FAIL' "$OUT/last.txt"; then say "ok   without $what ($(clock)): fails"
  else say "BAD  without $what ($(clock)): no test failed"; failed=1; tail -n 40 "$OUT/last.txt"; fi
  grep -E '^ *--- (FAIL|PASS)' "$OUT/last.txt" | sort | uniq -c | head -n 30
  grep -A8 'Error Trace:' "$OUT/last.txt" | cut -c1-500 | head -n 30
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

store_and_indexer() {
  local files; mapfile -t files < <(git diff --name-only --diff-filter=d "$BASE" HEAD -- '*.go')
  printf 'changed: %s\n' "${files[@]}"
  local unformatted; unformatted=$(gofmt -s -l "${files[@]}")
  if [ -z "$unformatted" ]; then say "ok   gofmt"; else say "BAD  gofmt $unformatted"; gofmt -s -d "${files[@]}"; failed=1; fi

  passes "a rebind waits out the store's index build, 30 times" go test "${RACE[@]}" -v -count=30 -timeout=20m -run '^TestRebindOutlastsTheStoresOwnIndexBuild$' ./$STORE
  swap $STORE/write_gate.go 'g.indexBuildUntil.Load() < started {' 'started > 0 {'
  breaks "the longer wait" go test "${RACE[@]}" -v -count=1 -run '^TestRebindOutlastsTheStoresOwnIndexBuild$' ./$STORE; undo
  swap $STORE/store.go 's.refusedRebinds.Add(1)' '_ = s'
  swap $STORE/unresolved_edge_identity_batches.go 's.refusedRebinds.Add(1)' '_ = s'
  breaks "the count of dropped rebinds" go test "${RACE[@]}" -v -count=1 -run '^TestRebindOutlastsTheStoresOwnIndexBuild$' ./$STORE; undo
  passes "related store tests" go test "${RACE[@]}" -v -count=1 -timeout=40m -run 'Reindex|LazyIndex|LazyGraph|KindGeneration|FileGeneration|DenseIndex|Bulk|WriteGate|WriterGate|Busy|Planner|Maintenance|Checkpoint|GoModule|Close' ./$STORE
  for half in 1 2; do
    passes "indexer half $half compiles" go test "${RACE[@]}" -tags "gortex_indexer_sharded,gortex_indexer_shard$half" -c -o "$OUT/indexer$half.test" ./internal/indexer/
  done
  for half in 1 2; do
    passes "go vet, indexer half $half" go vet "${RACE[@]}" -tags "gortex_indexer_sharded,gortex_indexer_shard$half" ./internal/indexer/
  done
  for half in 1 2; do
    passes "related indexer tests, half $half" bash -c "cd internal/indexer && '$OUT/indexer$half.test' -test.v -test.timeout=30m -test.run 'Refus|RetryBacklog|PreEnrich|PendingRetry|StartupResolve|PointRetry|PerRepoIndexerResolver|LazyIndex|IndexBuild|IncrementalDerived|EndBatch|GlobalPass|TeardownBatch'"
  done
  passes "related resolver tests" go test "${RACE[@]}" -v -count=1 -timeout=30m -run 'Refus|Retry|Guard|Placeholder|Reindex' ./internal/resolver
}

daemon() {
  local new='^(TestRefusedStartupWriteLeavesTheSameGraph|TestIncompleteStartupWaitsForTheDerivedLinks|TestWarmupCompletionAfterResolveFailure)$'
  local late='^TestIncompleteStartupWaitsForTheDerivedLinks$' stop='^TestShutdownDoesNotSitOutAnIndexBuild$'
  passes "the daemon's tests compile" go test "${RACE[@]}" -c -o "$OUT/daemon.test" ./cmd/gortex
  passes "the new daemon tests, 5 times" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.count=5 -test.timeout=20m -test.run '$new'"
  passes "a stop during an index build, 30 times" go test "${RACE[@]}" -v -count=30 -timeout=20m -run "$stop" ./internal/serverstack
  passes "go vet" go vet "${RACE[@]}" ./$STORE ./internal/serverstack ./cmd/gortex
  local url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
  (mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
    grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
  GOFLAGS="${RACE[*]}" passes "golangci-lint" "$OUT/lint/golangci-lint" run --timeout=20m ./$STORE/ ./internal/serverstack/ ./internal/indexer/ ./cmd/gortex/

  swap internal/serverstack/shared_server.go 'store.BeginClose()' '_ = store'
  breaks "the announcement of the close" go test "${RACE[@]}" -v -count=1 -run "$stop" ./internal/serverstack; undo
  swap $STORE/write_gate.go 'g.closing.Load() || ' ''
  breaks "the store's answer to it" go test "${RACE[@]}" -v -count=1 -run "$stop" ./internal/serverstack; undo
  swap cmd/gortex/daemon_warmup_completion.go $'\treturn pass(ctx)\n' $'\treturn err\n'
  breaks "the repeated pass" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$new" ./cmd/gortex; undo
  swap cmd/gortex/daemon_warmup_completion.go 'warmup.globalWork.end()' '_ = warmup'
  breaks "the end of the record" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$late" ./cmd/gortex; undo
  swap internal/indexer/workspace_resolve.go 'if refusedRebinds(mi.graph) != refusedBefore {' 'if refusedBefore < 0 {'
  breaks "the check for dropped writes" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$late" ./cmd/gortex; undo
  swap internal/indexer/workspace_resolve.go 'mi.runGlobalGraphPassesTopologyHeld(ctx, nil, false)' '_ = mi'
  breaks "the derived links in the retry" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$late" ./cmd/gortex; undo

  cp "$WORK"/every_refusal_test.go cmd/gortex/every_refusal_for_check_test.go
  passes "every single batch refused once" go test "${RACE[@]}" -v -count=1 -timeout=40m -run '^TestEveryRefusalForCheck$' ./cmd/gortex
  grep -E 'REFUSAL|only in' "$OUT/last.txt" | cut -c1-400 | head -n 400
  rm cmd/gortex/every_refusal_for_check_test.go
  passes "related daemon tests" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.timeout=40m -test.run 'Warmup|Startup|Refus|DaemonHealth|Readiness|Shutdown|Teardown|InitStore|IndexRepoForInit|BareRoot|GlobalWork'"
  passes "related server stack tests" go test "${RACE[@]}" -v -count=1 -timeout=30m -run 'Close|Background|Cleanup|Lifecycle|Telemetry|Shutdown|Lease' ./internal/serverstack
}

WORK=$RUNNER_TEMP/work; mkdir -p "$WORK"
cat >"$WORK/every_refusal_test.go" <<'GO'
package main

import (
	"fmt"
	"testing"

	"github.com/stretchr/testify/require"
)

// Refuses every batch of a small start once, one start per batch.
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
			start := runColdStart(t, repo, refuseBatch(refuse))
			repeats := start.logs.FilterMessage("daemon: the store refused a write of a startup resolve pass; repeating the pass").Len()
			got := start.graph()
			missing, extra := onlyIn(want, got), onlyIn(got, want)
			fmt.Printf("REFUSAL %d: repeated %d, missing %d, extra %d, error %v\n", refuse, repeats, len(missing), len(extra), start.warmup.resolveErr)
			for i, line := range missing {
				if i < 6 {
					fmt.Printf("  only in the normal start: %s\n", line)
				}
			}
			for i, line := range extra {
				if i < 6 {
					fmt.Printf("  only in the refused start: %s\n", line)
				}
			}
			if start.warmup.resolveErr != nil || (repeats > 0 && len(missing)+len(extra) > 0) {
				t.Errorf("batch %d: the graph differs", refuse)
			}
		})
	}
}
GO

case $PART in
1) store_and_indexer ;;
2) daemon ;;
esac
say "end of part $PART after $(clock), failed=$failed"
exit $failed
