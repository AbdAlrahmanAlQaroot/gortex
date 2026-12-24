#!/bin/bash
# A worktree whose commit layer waits for log space: the tests with the fix, the whole package, and the tests again with one
# part of the fix taken out at a time. Five parts: 1 the tests, 2 and 3 the package as in CI, 4 and 5 without parts of the fix.
set -uo pipefail
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
bad=0
say(){ if [ "$1" = 0 ]; then echo "RESULT ok $2"; else echo "RESULT BAD $2"; bad=1; fi; }
echo "tested $(git rev-parse HEAD^) on $(uname -s), part ${PART:-1}"
loop=internal/indexer/checkout_coordinator.go report=internal/indexer/checkout_refresh.go
wait=TestCommitLayerWaitingForWALHeadroomHoldsTheBaseCopy
after=TestNoteOfACommitLayerAfterACycleWithoutIt
only=TestOnlyCommitLayerBuildsHoldTheBaseCopy
backoff=TestCoordinatorBacksOffAfterWALPressurePause
tests="^($wait|$after|$only|$backoff|TestCommitBuildDefersBeforePassWithoutWALHeadroom)\$"
room=$wait/the_log_has_room head=$wait/HEAD_goes_back_to_a_commit_that_has_its_layer
folder=$wait/the_folder_is_gone removed=$wait/the_worktree_is_removed

# without <what is taken out> <file> <sed program that does it> <the tests that have to fail, one word each>
without(){
  local what=$1 code=$2 program=$3 want got; shift 3
  want=$(printf '%s\n' "$@" | sort | paste -sd' ' -)
  cp $code keep.txt
  sed -i "$program" $code
  if cmp -s $code keep.txt; then say 1 "without $what: nothing was taken out"; return; fi
  git diff --unified=0 -- $code | grep -E '^[-+][^-+]'
  go test -run "$tests" -v ./internal/indexer > counter.log 2>&1
  got=$(grep -oE '^ *--- FAIL: [^ ]+' counter.log | awk '{print $3}' | sort | paste -sd' ' -)
  [ "$got" = "$want" ]; say $? "without $what these tests fail: ${got:-none}"
  [ "$got" = "$want" ] || { echo "expected: $want"; grep -E 'Error:|Messages:|panic:|cannot use|undefined|declared and not used|\.go:[0-9]+:' counter.log | cut -c1-300 | head -30; }
  cp keep.txt $code
}

case ${PART:-1} in
  1)
    go vet ./internal/indexer; say $? "go vet"
    go test -run "$tests" -count=10 -v ./internal/indexer > new.log 2>&1; code_=$?
    n=$(grep -cE '^--- PASS' new.log); [ $code_ = 0 ] && [ "$n" = 50 ]; say $? "the five tests, 10 times each, $n of 50 passed"
    [ $code_ = 0 ] || grep -vE '^(=== |[[:space:]]*--- PASS)' new.log | cut -c1-400 | head -80
    grep -E '^--- PASS' new.log | sort | uniq -c | sort -rn | head -8
    if [ "$(uname -s)" = Linux ]; then
      [ -z "$(gofmt -l internal/indexer | tee /dev/stderr)" ]; say $? formatting
      go list -test ./... > /dev/null; say $? "all packages and tests load"
    fi ;;
  2|3)
    TEST_RACE=true go run ./scripts/ci-test --partition "indexer:$((PART - 1))/2" > package.log 2>&1; code_=$?
    tail -3 package.log | cut -c1-300
    [ $code_ = 0 ] || grep -E '^[[:space:]]*--- FAIL|panic:|DATA RACE|Error:|_test\.go:[0-9]+:' package.log | cut -c1-300 | head -60
    say $code_ "internal/indexer, half $((PART - 1)), with the race detector" ;;
  4)
    without "the note between two tries" $report 's/if c.commitLayerCurrent.Load() || !out.Rescheduled .*/if true {/' $wait $room $head $folder $removed $after $backoff
    without "the note at the start of a cycle" $loop '0,/c.noteCommitLayer(!c.commitLayerCurrent.Load())/{//d;}' $only $wait $room $head $folder $removed
    without "the end of the note when a cycle was deferred" $report 's/!out.Rescheduled \&\& /!out.Rescheduled \&\& !out.Deferred \&\& /' $after
    without "the end of the note when the family is not admitted" $loop '/What this checkout waits for now may be the base itself/{n;d;}' $after ;;
  5)
    without "the look after five seconds" $loop '/pollDelay = min(pollDelay, maxRefreshWALBackoff)/d' $wait $room $folder
    without "the look before a cycle" $loop 's/} else if notStarted \&\& !c.refreshWALReady() {/} else if false {/' $wait $room $head $folder $removed
    without "the exception for a build that never began" $loop 's/if !notStarted {/if true {/' $wait $room $head $folder $removed
    without "the end of the note when the folder is gone" $loop '/No cycle runs that would end a note/{n;d;}' $wait $folder
    without "the end of the note when the worktree is removed" $loop '/^\tdefer c.noteCommitLayer(false)$/d' $wait $removed ;;
esac
[ $bad = 0 ] && echo "RESULT all good"; exit $bad
