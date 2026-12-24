#!/bin/bash
# Two tests that failed in one run: does the start by a question cause it, or do they fail without it too?
# part 1: before that change   part 2: with it   part 3: the combined version, plus vet and a compile check of every test
set -uo pipefail
case $PART in
  1) c=fd48f8ebb69d24e6a87224dc62e393e9aa7466b7 ;;
  2) c=a8d045cfef55ebf4f3c2449a7f754bdabc83ecb9 ;;
  *) c=$(git rev-parse HEAD^) ;;
esac
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
git worktree add -q --detach "$RUNNER_TEMP/src" "$c" && cd "$RUNNER_TEMP/src" || { echo "RESULT BAD no source"; exit 1; }
echo "RESULT tested commit $(git rev-parse HEAD)"
bad=0
if [ "$PART" = 3 ]; then
  if go vet ./cmd/... ./internal/... > vet.txt 2>&1; then echo "RESULT ok vet"; else echo "RESULT BAD vet"; tail -40 vet.txt; bad=1; fi
  if go list -test ./... > /dev/null 2> list.txt; then echo "RESULT ok all tests load"; else echo "RESULT BAD load"; tail -20 list.txt; bad=1; fi
  f=$(git diff --name-only --diff-filter=AM fd48f8ebb69d24e6a87224dc62e393e9aa7466b7 HEAD -- '*.go' | xargs gofmt -l); [ -z "$f" ] && echo "RESULT ok format" || { echo "RESULT BAD format: $f"; bad=1; }
fi
one() { # <package> <test> <times>
  local out=out-$RANDOM.txt
  go test "${race[@]}" -count="$3" -timeout 25m -v -run "^$2\$" "$1" > "$out" 2>&1; local rc=$?
  local ok fail; ok=$(grep -c "^--- PASS: $2 " "$out"); fail=$(grep -c "^--- FAIL: $2 " "$out")
  echo "RESULT $([ $rc = 0 ] && echo ok || echo BAD) $2: $ok passed, $fail failed"
  grep -E '^ *--- (PASS|FAIL)' "$out" | sort | uniq -c | sort -rn | head -20
  [ $rc = 0 ] || { bad=1; grep -vE '^=== |^\{' "$out" | grep -B2 -A14 -E '_test.go:[0-9]+|panic|FAIL' | cut -c1-600 | head -120; }
}
one ./internal/indexer TestAnOldLayerThatListsTheFilesCountsAsTheFirstLook 3
one ./internal/mcp TestBatchPendingCohortRefusalKeepsEveryPriorEntry 25
[ $bad = 0 ] && echo "RESULT all good"
exit $bad
