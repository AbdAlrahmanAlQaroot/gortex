#!/bin/bash
# A text search test failed once beside other tests: which of its checks fails under load, and does the changed test
# still fail? The checked commit changes only the test. Every failure is printed in full.
set -uo pipefail
T=TestTextSearchFirstOnParkedCheckoutWaitsForResume
FILE=internal/indexer/checkout_text_park_resume_test.go
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false '-gcflags=modernc.org/libc/...=-race=false')
W=$RUNNER_TEMP/w; mkdir -p "$W/tmp"; export TMPDIR=$W/tmp
NEW=$(git rev-parse HEAD^); OLD=$(git rev-parse HEAD^^)
git worktree add -q --detach "$W/src" "$NEW" || exit 1
cd "$W/src" || exit 1
echo "RESULT changed files: $(git diff --name-only "$OLD" "$NEW" | tr '\n' ' ')"

build() { go test -c -o "$W/$1" "${@:2}" ./internal/indexer || { echo "RESULT BAD build $1"; exit 1; }; }
failures() { # files: the line of the check that failed and how often, then every failure in full
  grep -hoE 'Error Trace:.*' "$@" | grep -oE '[a-z_]+\.go:[0-9]+' | sort | uniq -c
  grep -hE 'panic:|DATA RACE|test timed out' "$@" | sort | uniq -c
  grep -hE -A25 'Error Trace' "$@" | head -300
}
run() { # words, program, processes at once, times each
  local i d="$W/out-$2-$3"; mkdir -p "$d"
  for ((i = 1; i <= $3; i++)); do
    (cd internal/indexer && "$W/$2" -test.v -test.count="$4" -test.timeout 15m -test.run "^$T\$" > "$d/$i.txt" 2>&1) &
  done
  sleep 20; local load; load=$(cut -d' ' -f1 /proc/loadavg)
  wait
  echo "RESULT $1 | runs: $(cat "$d"/*.txt | grep -c "^--- PASS: $T") passed, $(cat "$d"/*.txt | grep -c "^--- FAIL: $T") failed | subtests: $(cat "$d"/*.txt | grep -cE '^    --- PASS') passed, $(cat "$d"/*.txt | grep -cE '^    --- FAIL') failed | $3 at once on $(nproc) processors, load after 20 s $load"
  case $2 in old*) echo "RESULT   failures at the parking step: $(cat "$d"/*.txt | grep -cE "Error Trace:.*checkout_text_park_resume_test.go:$PARK\$") of $(cat "$d"/*.txt | grep -c 'Error Trace:')";; esac
  failures "$d"/*.txt
}

build new
git checkout -q "$OLD" -- $FILE
PARK=$(grep -n 'require.True(t, f.lc.parkCoordinator(' $FILE | cut -d: -f1)
echo "RESULT the old test parks in line $PARK"; grep -nE '(require|assert)\.' $FILE
build old
# The cycle keeps its lock 300 ms longer after it reported the refresh as done.
perl -0pi -e 's/(\tc\.reportCheckoutCycle\(ctx, through, out\)\n)(\treturn walPaused\n)/$1\ttime.Sleep(300 * time.Millisecond)\n$2/' internal/indexer/checkout_coordinator.go
git diff --stat -- internal/indexer/checkout_coordinator.go
build old-late
git checkout -q "$NEW" -- $FILE
build new-late
git checkout -q "$NEW" -- internal/indexer/checkout_coordinator.go
build new-race "${RACE[@]}"

run "old test, lock released late (has to fail)" old-late 1 3
run "new test, lock released late" new-late 1 3
run "old test, alone" old 1 10
run "new test, alone" new 1 10
run "old test, under load" old 24 12
run "new test, under load" new 24 12
run "new test, race detector" new-race 4 5

go vet ./internal/indexer/ && echo "RESULT ok   go vet" || echo "RESULT BAD go vet"
TEST_RACE=false go run ./scripts/ci-test --partition indexer:2/2 > "$W/suite.txt" 2>&1; rc=$?
echo "RESULT $([ $rc = 0 ] && echo 'ok  ' || echo 'BAD ') tests indexer:2/2, exit $rc, failed before a rerun: $(grep -cE '^ *--- FAIL' "$W/suite.txt")"
grep -E -B40 -A5 '^ *--- FAIL' "$W/suite.txt" | head -300
tail -5 "$W/suite.txt"
exit 0
