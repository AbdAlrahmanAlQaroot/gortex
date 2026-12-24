#!/bin/bash
# The last step of a build waits until the write-ahead log has been copied, and ends that wait when a save needs the build. The new tests on Windows.
# The version with both changes is the commit below this branch's own one.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
go version; echo "$(nproc) processors"; git log --format='  %h %s' -2 'HEAD^'
T=$(mktemp -d); S=./internal/graph/store_sqlite; X=./internal/indexer; bad=0
result() { echo "RESULT Windows, $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -v -count=1 "$@" > $T/out.txt 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' $T/out.txt)
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' $T/out.txt) skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed"; grep -E '^ *--- FAIL|^FAIL|panic:' $T/out.txt | head -40; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|^[^ ]+\.go:[0-9]+:[0-9]+:' $T/out.txt | cut -c1-600 | head -300; fi
}
step "vet"; go vet $S $X > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
step "the new tests"
green "a background build waits for the log, three times" 18 -count=3 $X -run '^TestBackgroundCommitBuildWaitsForTheLog$'
grep -oE 'the build (wrote on|gave up) [^ ]+ after .*' $T/out.txt | sort | uniq -c
green "a ticket's build waits for the log, three times" 12 -count=3 $X -run '^TestTicketCommitBuildWaitsForTheLog$'
grep -oE 'the build (wrote on|gave up) [^ ]+ after .*' $T/out.txt | sort | uniq -c
step "their neighbours"
green "saves during a build, log space, tickets" 20 $X -run '^Test(ByteMutation|CommitBuild|CheckoutRefresh|HeldByteMutation|TicketCommitBuild)'
green "the store waits for the log" 20 $S -run 'WALWait|WarmupWAL|Withdrawal|RetirementWAL|WarmupShrink'
step "end, code $bad"; exit $bad
