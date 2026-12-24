#!/bin/bash
# A batch start with several new repositories has to link the modules of every package file, not only those of a go.mod.
# Part 1: the new test ten times, the same test without the change, a start that was stopped before the links, half of
# the package's tests. Part 2: vet, lint, the other half, and related tests of two other packages.
set -uo pipefail
T=TestBatchStartLinksModulesOfEveryPackageFile
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false '-gcflags=modernc.org/libc/...=-race=false')
W=$RUNNER_TEMP/w; mkdir -p "$W/tmp"; export TMPDIR=$W/tmp
NEW=$(git rev-parse HEAD^); OLD=$(git rev-parse HEAD^^)
git worktree add -q --detach "$W/src" "$NEW" || exit 1
cd "$W/src" || exit 1

run() { # words, program, times, test
  local out="$W/$2-$4.txt"
  (cd internal/indexer && "$W/$2" -test.v -test.count="$3" -test.timeout 20m -test.run "^$4\$") > "$out" 2>&1
  echo "RESULT $1 | $(grep -c "^--- PASS: $4" "$out") passed, $(grep -c "^--- FAIL: $4" "$out") failed"
  grep -E '^STOPPED|panic|DATA RACE' "$out" | sort | uniq -c
}
suite() { # partition: the package's tests as in CI, without the race detector
  TEST_RACE=false go run ./scripts/ci-test --partition "$1" > "$W/suite.txt" 2>&1; local rc=$?
  echo "RESULT $([ $rc = 0 ] && echo 'ok  ' || echo 'BAD ') tests $1, exit $rc"
  grep -E '^ *--- FAIL|^FAIL|panic:' "$W/suite.txt" | sort | uniq -c | head -30
  [ $rc = 0 ] && tail -5 "$W/suite.txt" || { grep -E -B30 '^ *--- FAIL' "$W/suite.txt" | head -150; tail -20 "$W/suite.txt"; }
}

if [ "$PART" = 1 ]; then
  go test -c -o "$W/new" "${RACE[@]}" ./internal/indexer || { echo "RESULT BAD build"; exit 1; }
  run "with the change" new 10 $T
  grep -E -A25 'Error Trace' "$W/new-$T.txt" | head -80

  git checkout -q "$OLD" -- internal/indexer/indexer.go
  go test -c -o "$W/old" "${RACE[@]}" ./internal/indexer || { echo "RESULT BAD build without the change"; exit 1; }
  run "without the change (has to fail)" old 10 $T
  grep -E -A32 'Error Trace' "$W/old-$T.txt" | head -80
  git checkout -q "$NEW" -- internal/indexer/indexer.go

  # Not part of the change: is a pass that a normal stop left open done at the next start?
  cat > internal/indexer/batch_stopped_links_test.go <<'GO'
//go:build !gortex_indexer_sharded || gortex_indexer_shard1

package indexer

import (
	"fmt"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/config"
)

func TestStoppedBatchStartLinks(t *testing.T) {
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "package.json"), `{"name": "node", "dependencies": {"express": "4.18.0"}}`)
	writeFile(t, filepath.Join(root, "app.ts"), "import express from \"express\"\n\nexport const app = express()\n")
	entry := config.RepoEntry{Path: root, Name: "node"}
	store := openTestSqlite(t)
	start := func(stop bool) *IndexResult {
		mi := batchModuleIndexer(t, store, entry)
		mi.BeginParallelBatch()
		result, err := mi.ReconcileRepoCtx(t.Context(), entry, store.LoadFileMtimes("node"))
		require.NoError(t, err)
		if stop {
			fmt.Println("STOPPED passes marked as done by the stop:", mi.SettleContractBitsOnGracefulStop())
			return result
		}
		mi.SeedPendingEnrichAll()
		require.NoError(t, mi.RunPreEnrichResolve(t.Context(), nil, nil))
		mi.RunDeferredPassesAllResult(t.Context())
		mi.EndBatch()
		return result
	}
	start(true)
	fmt.Println("STOPPED links after the stop:", len(batchModuleLinks(store, "node")))
	result := start(false)
	fmt.Println("STOPPED files read by the next start:", result.StaleFileCount, "links after it:", len(batchModuleLinks(store, "node")))
	require.NoError(t, store.Close())
}
GO
  go test -c -o "$W/stopped" "${RACE[@]}" ./internal/indexer || echo "RESULT BAD build of the stopped start"
  run "a stopped start (only information)" stopped 1 TestStoppedBatchStartLinks
  grep -E -A15 'Error Trace' "$W/stopped-TestStoppedBatchStartLinks.txt" | head -30
  rm internal/indexer/batch_stopped_links_test.go
  suite indexer:1/2
else
  go vet ./internal/indexer/ ./internal/mcp/ ./cmd/gortex/ && echo "RESULT ok   go vet" || echo "RESULT BAD go vet"
  GOBIN=$W go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 || echo "RESULT BAD no lint program"
  GOMEMLIMIT=9GiB "$W/golangci-lint" run --timeout=20m --new-from-rev "$OLD" ./internal/indexer/ && echo "RESULT ok   lint" || echo "RESULT BAD lint"
  suite indexer:2/2
  for p in ./internal/mcp ./cmd/gortex; do
    names=$(grep -lE 'RunDeferredPassesAllResult|KindModule|EdgeDependsOnModule|registerMCPFixtureRepos' $p/*_test.go | xargs grep -hoE '^func Test\w+' | sed 's/func //' | sort -u | paste -sd'|' -)
    go test -count=1 -timeout 20m -run "^($names)\$" -v $p > "$W/other.txt" 2>&1; rc=$?
    echo "RESULT $([ $rc = 0 ] && echo 'ok  ' || echo 'BAD ') related tests of $p: $(grep -c '^--- PASS' "$W/other.txt") passed, $(grep -c '^--- FAIL' "$W/other.txt") failed, exit $rc"
    [ $rc = 0 ] || { grep -E -B30 '^ *--- FAIL' "$W/other.txt" | head -80; tail -5 "$W/other.txt"; }
  done
fi
exit 0
