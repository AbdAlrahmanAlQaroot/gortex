#!/bin/bash
# The commit layer of a ticket waits until the write-ahead log has been copied, the layer for uncommitted changes gives up after half a second. The corrected test of that on Windows.
# The version with the test is the commit below this branch's own one.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
go version; echo "$(nproc) processors"; git log --format='  %h %s' -3 'HEAD^'
T=$(mktemp -d); X=./internal/indexer; bad=0
result() { echo "RESULT Windows, $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -v -count=1 "$@" > $T/out.txt 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' $T/out.txt)
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' $T/out.txt) skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed"; grep -E '^ *--- FAIL|^FAIL|panic:' $T/out.txt | head -40; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|^[^ ]+\.go:[0-9]+:[0-9]+:' $T/out.txt | cut -c1-600 | head -300; fi
  grep -oE 'the build (wrote on|gave up) [^ ]+ after .*' $T/out.txt | sort | uniq -c
}
step "the corrected test"
green "a ticket's build waits for the log, five times" 20 -count=5 $X -run '^TestTicketCommitBuildWaitsForTheLog$'
step "its neighbours"
green "saves during a build, log space, tickets" 90 $X -run '^Test(ByteMutation|CommitBuild|CheckoutRefresh|HeldByteMutation|TicketCommitBuild|BackgroundCommitBuild)'
step "end, code $bad"; exit $bad
