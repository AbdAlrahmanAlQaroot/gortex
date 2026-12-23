#!/bin/bash
# Repeats one concurrent test with the race detector on the change and on main, and runs the related tests once.
set -uo pipefail
main=675cab3b61f740716e7cb336709750b981d672b4
name='^TestReconcileContractEdges_ConcurrentNoRaceOrTear$'
race=(-race "-gcflags=modernc.org/sqlite/lib=-race=false" "-gcflags=modernc.org/libc/...=-race=false")
top=$PWD; work=${RUNNER_TEMP:-/tmp}/race; mkdir -p "$work"
go vet ./internal/indexer/ || exit 1
for half in 1 2; do go vet -tags "gortex_indexer_sharded gortex_indexer_shard$half" ./internal/indexer/ || exit 1; done
echo "vet ok"
go test "${race[@]}" -c -o "$work/changed.test" ./internal/indexer || exit 1
git worktree add -q --detach "$work/main" "$main"
(cd "$work/main" && go test "${race[@]}" -c -o "$work/main.test" ./internal/indexer) || exit 1
echo "::group::related tests on the change"
(cd internal/indexer && "$work/changed.test" -test.timeout 20m -test.run 'Restub|Park|ReplacedRepo|Untrack|ReconcileContractEdges|Rebuil') > "$work/related.txt" 2>&1; related=$?
tail -5 "$work/related.txt"; grep -E '^\s*--- FAIL|DATA RACE' "$work/related.txt"
echo "::endgroup::"
echo "related tests: exit $related"
repeat() { # version, folder, how many processes of ten runs each
  export version=$1 folder=$2 name work
  seq "$3" | xargs -P 4 -I{} bash -c 'cd "$folder/internal/indexer" && "$work/$version.test" -test.timeout 15m -test.count 10 -test.v -test.run "$name" > "$work/$version-{}.txt" 2>&1'
  echo "$version: passed $(cat "$work/$version"-*.txt | grep -c '^--- PASS') failed $(cat "$work/$version"-*.txt | grep -c '^--- FAIL') races $(cat "$work/$version"-*.txt | grep -c 'WARNING: DATA RACE')"
}
for round in 1 2; do
  repeat changed "$top" 40
  repeat main "$work/main" 40
done
for v in changed main; do f=$(grep -l 'DATA RACE' "$work/$v"-*.txt | head -1); [ -n "$f" ] && { echo "first race, $v:"; grep -A24 -m1 'DATA RACE' "$f"; }; done
[ "$related" = 0 ]
