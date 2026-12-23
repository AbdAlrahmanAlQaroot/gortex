#!/bin/bash
# Two log tests, v0.64.14 against main.
# Part 1: how large the log gets in a cold index and a generation build (five runs each).
# Part 2: how often a log cleanup during a write storm gives way instead of completing.
set -uo pipefail
new=$(git rev-parse HEAD^)
W=$RUNNER_TEMP/w; mkdir -p "$W"
export GOFLAGS=-p=4
for v in v0.64.14 "$new"; do
  git worktree add -q --detach "$W/src-$v" "$v" || exit 1
done
if [ "$PART" = 1 ]; then
  for v in v0.64.14 "$new"; do
    (cd "$W/src-$v" && go test -c -tags 'gortex_indexer_sharded gortex_indexer_shard1' -o "$W/indexer-$v.exe" ./internal/indexer) || { echo "RESULT BAD build $v"; exit 1; }
  done
  for i in 1 2 3 4 5; do
    for v in v0.64.14 "$new"; do
      (cd "$W/src-$v/internal/indexer" && "$W/indexer-$v.exe" -test.v -test.count=1 -test.timeout 10m -test.run '^TestColdIndexAndResolveKeepWALUnderBound$') > "$W/log" 2>&1; rc=$?
      echo "RESULT run $i $v exit code $rc"
      grep -E 'phase=|reclaim resets=|^--- |missed|still' "$W/log" | sed -E 's/^ +[a-z_]+\.go:[0-9]+: //' | cut -c1-700
    done
  done
  exit 0
fi
for v in v0.64.14 "$new"; do
  (cd "$W/src-$v" && go test -c -o "$W/store-$v.exe" ./internal/graph/store_sqlite) || { echo "RESULT BAD build $v"; exit 1; }
done
for i in 1 2 3 4 5 6; do
  for v in v0.64.14 "$new"; do
    (cd "$W/src-$v/internal/graph/store_sqlite" && "$W/store-$v.exe" -test.v -test.count=60 -test.timeout 15m -test.run '^TestWALBulkPressureResetsDuringWriteStorm$') > "$W/log" 2>&1; rc=$?
    echo "RESULT write storm $i $v: $(grep -c '^--- PASS' "$W/log") passed, $(grep -c '^--- FAIL' "$W/log") failed, exit code $rc"
    grep -E 'Messages|no pressure reset|panic' "$W/log" | sort | uniq -c | sort -rn | head -4
  done
done
