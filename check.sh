#!/bin/bash
# Repeats one test on a busy machine, with and without the five lines that stop the repair before the test begins.
set -uo pipefail
c=$(git rev-parse HEAD^); change=7b4d07eaf64bfedabff8590ef18363b514497dc4; t=TestContractBaselinePauseHoldsForAWaitingRequest
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
git worktree add -q --detach "$RUNNER_TEMP/src" "$c" && cd "$RUNNER_TEMP/src" || { echo "RESULT BAD no source"; exit 1; }
echo "RESULT tested commit $(git rev-parse HEAD), $(nproc) processors"
git merge-base --is-ancestor $change HEAD || { echo "RESULT BAD the change is not in this commit"; exit 1; }
bad=0
round() { # <label> <binary> <processes side by side> <times each>
  local d=$RUNNER_TEMP/$1-$3; mkdir -p "$d"
  for i in $(seq "$3"); do ( cd internal/indexer && "$2" -test.run "^$t\$" -test.count "$4" -test.v -test.timeout 12m > "$d/$i.txt" 2>&1 ) & done; wait
  local ok fail; ok=$(cat "$d"/*.txt | grep -c "^--- PASS: $t "); fail=$(cat "$d"/*.txt | grep -c "^--- FAIL: $t ")
  echo "RESULT $1, $3 side by side: $ok passed, $fail failed of $(( $3 * $4 )), slowest $(cat "$d"/*.txt | sed -nE "s/^--- (PASS|FAIL): $t \(([0-9.]+)s\)/\2/p" | sort -n | tail -1) s"
  cat "$d"/*.txt | grep -A6 -E '_test.go:[0-9]+' | cut -c1-300 | sort | uniq -c | sort -rn | head -12
  FAILED=$fail; [ $(( ok + fail )) = $(( $3 * $4 )) ] || { echo "RESULT BAD $1: some runs did not finish"; tail -5 "$d"/*.txt | cut -c1-300 | head -40; bad=1; }
}
go test "${race[@]}" -c -o "$RUNNER_TEMP/with" ./internal/indexer || { echo "RESULT BAD build"; exit 1; }
round with "$RUNNER_TEMP/with" 1 20; [ "$FAILED" = 0 ] || bad=1
round with "$RUNNER_TEMP/with" 16 10; [ "$FAILED" = 0 ] || bad=1
git show $change -- '*.go' | git apply -R || { echo "RESULT BAD the change can't be taken out"; exit 1; }
go test "${race[@]}" -c -o "$RUNNER_TEMP/without" ./internal/indexer || { echo "RESULT BAD build without"; exit 1; }
round without "$RUNNER_TEMP/without" 1 20
round without "$RUNNER_TEMP/without" 16 10
[ $bad = 0 ] && echo "RESULT all good with the change"
exit $bad
