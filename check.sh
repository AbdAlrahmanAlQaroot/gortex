#!/bin/bash
# The test limits and their policy, and one concurrent test repeated with the race detector.
set -uo pipefail
name='^TestReconcileContractEdges_ConcurrentNoRaceOrTear$'
race=(-race "-gcflags=modernc.org/sqlite/lib=-race=false" "-gcflags=modernc.org/libc/...=-race=false")
work=${RUNNER_TEMP:-/tmp}/race; mkdir -p "$work"; fail=0
echo "::group::limits and workflow policy"
go test -count=1 ./internal/citest ./scripts/ci-result ./scripts/ci-test 2>&1 | tee "$work/policy.txt"; policy=${PIPESTATUS[0]}
go run ./scripts/ci-test --check-workflow .github/workflows/ci.yml; workflow=$?
echo "::endgroup::"
vet=0
go vet ./internal/citest ./internal/indexer || vet=1
for half in 1 2; do go vet -tags "gortex_indexer_sharded gortex_indexer_shard$half" ./internal/indexer || vet=1; done
echo "RESULT policy tests exit $policy, workflow check exit $workflow, vet $vet"
[ "$policy$workflow$vet" = 000 ] || fail=1
go test "${race[@]}" -c -o "$work/indexer.test" ./internal/indexer || exit 1
cd internal/indexer || exit 1
"$work/indexer.test" -test.timeout 20m -test.v -test.run 'ContractBridge|ReconcileContractEdges' > "$work/related.txt" 2>&1; related=$?
echo "RESULT related tests: exit $related, passed $(grep -c '^--- PASS' "$work/related.txt"), failed $(grep -c '^--- FAIL' "$work/related.txt"), races $(grep -c 'DATA RACE' "$work/related.txt")"
[ "$related" = 0 ] || { fail=1; grep -A20 -m3 -E '^--- FAIL|DATA RACE' "$work/related.txt"; }
export name work
repeat() { # label, side by side, processes of ten runs each
  export label=$1; local start; start=$(date +%s)
  seq "$3" | xargs -P "$2" -I{} bash -c '"$work/indexer.test" -test.timeout 20m -test.count 10 -test.v -test.run "$name" > "$work/$label-{}.txt" 2>&1'
  local passed failed races
  passed=$(cat "$work/$label"-*.txt | grep -c '^--- PASS'); failed=$(cat "$work/$label"-*.txt | grep -c '^--- FAIL'); races=$(cat "$work/$label"-*.txt | grep -c 'DATA RACE')
  echo "RESULT $label, $2 side by side: passed $passed of $(($3 * 10)), failed $failed, races $races, $(( $(date +%s) - start )) s; slowest $(cat "$work/$label"-*.txt | sed -nE 's/^--- (PASS|FAIL): [^(]*\(([0-9.]+)s\).*/\2/p' | sort -n | tail -1) s"
  [ "$passed" = $(($3 * 10)) ] && [ "$races" = 0 ] || { fail=1; f=$(grep -lE '^--- FAIL|DATA RACE' "$work/$label"-*.txt | head -1); [ -n "$f" ] && grep -A40 -m1 -E '^--- FAIL|DATA RACE|Error Trace' "$f"; }
}
repeat normal 4 20
repeat crowded 10 10
exit $fail
