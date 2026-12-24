#!/bin/bash
# A queued build that somebody asks for, while another build waits for log space. Three parts: 1 the tests and the
# counter-check without the line, 2 and 3 the whole package as in CI.
set -uo pipefail
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
bad=0
say(){ if [ "$1" = 0 ]; then echo "RESULT ok $2"; else echo "RESULT BAD $2"; bad=1; fi; }
echo "tested $(git rev-parse HEAD^) on $(uname -s), part ${PART:-1}"
gate=internal/indexer/view_build_gate.go
wait=TestBackgroundCommitBuildWaitsForTheLog
asked=$wait/and_gives_the_lane_to_a_queued_build_that_is_asked_for
tests="^($wait|TestTicketCommitBuildWaitsForTheLog|TestViewBuildGate.*|TestCheckoutSelection.*|TestCheckoutPromotion.*)\$"

case ${PART:-1} in
  1)
    go vet ./internal/indexer; say $? "go vet"
    [ -z "$(gofmt -l internal/indexer | tee /dev/stderr)" ]; say $? formatting
    go test -run "$tests" -count=5 -v ./internal/indexer > new.log 2>&1; code=$?
    n=$(grep -cE '^ *--- PASS: '"$asked " new.log); [ $code = 0 ] && [ "$n" = 5 ]
    say $? "the tests around the lane and the log, 5 times each, the new one passed $n times"
    [ $code = 0 ] || grep -vE '^(=== |[[:space:]]*--- PASS)' new.log | cut -c1-400 | head -80
    grep -E '^ *--- PASS: '"$asked " new.log
    cp $gate keep.txt
    sed -i '/^func (g \*ViewBuildGate) interactiveWaiting/,/^}/{/g.promoteDemandedLocked()/d;}' $gate
    git diff --unified=0 -- $gate | grep -E '^[-+][^-+]'
    go test -run "^$wait\$" -v ./internal/indexer > counter.log 2>&1
    got=$(grep -oE '^ *--- FAIL: [^ ]+' counter.log | awk '{print $3}' | sort | paste -sd' ' -)
    [ "$got" = "$wait $asked" ]; say $? "without the line these tests fail: ${got:-none}"
    grep -E 'Error:|Messages:|panic:|undefined|\.go:[0-9]+:' counter.log | cut -c1-300 | head -12
    cp keep.txt $gate ;;
  2|3)
    TEST_RACE=true go run ./scripts/ci-test --partition "indexer:$((PART - 1))/2" > package.log 2>&1; code=$?
    tail -3 package.log | cut -c1-300
    [ $code = 0 ] || grep -E '^[[:space:]]*--- FAIL|panic:|DATA RACE|Error:|_test\.go:[0-9]+:' package.log | cut -c1-300 | head -60
    say $code "internal/indexer, half $((PART - 1)), with the race detector" ;;
esac
[ $bad = 0 ] && echo "RESULT all good"; exit $bad
