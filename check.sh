#!/bin/bash
# A clean-up of old layers that runs while the build lane is held stops when a write waits:
# its own test, a counter-check, the related tests of the store and the indexer, vet, formatting.
set -uo pipefail
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
bad=0
say(){ if [ "$1" = 0 ]; then echo "RESULT ok $2"; else echo "RESULT BAD $2"; bad=1; fi; }
grep -m1 'model name' /proc/cpuinfo; echo "tested $(git rev-parse HEAD^)"
d=internal/graph/store_sqlite
go vet ./$d ./internal/indexer; say $? "go vet"
go list -test ./... > /dev/null; say $? "every package lists"
[ -z "$(gofmt -l $d/payload_generation.go $d/repository_base_drain.go $d/retirement_wal_wait.go $d/retirement_wal_wait_test.go)" ]; say $? formatting
go test -race -count=3 -run '^TestYieldedRetirementResumesOnTheNextPass$' -v ./$d > new.log 2>&1; code=$?
n=$(grep -cE '^ +--- PASS: TestYieldedRetirementResumesOnTheNextPass/' new.log); [ $code = 0 ] && [ "$n" = 6 ]; say $? "the test, both cases, 3 times each, $n of 6 passed"
[ $code = 0 ] || tail -40 new.log
sed -i 's/; yield {$/; yield \&\& false {/' $d/retirement_wal_wait.go
n=$(git diff --numstat $d/retirement_wal_wait.go | awk '{print $1}'); [ "$n" = 1 ]; say $? "the counter-check changed one line (${n:-0})"
git diff -U0 $d/retirement_wal_wait.go | grep '^[-+] '
go test -run '^TestYieldedRetirementResumesOnTheNextPass$' ./$d > counter.log 2>&1; code=$?
[ $code != 0 ] && grep -q -- '--- FAIL: TestYieldedRetirementResumesOnTheNextPass/open_checkout_refresh' counter.log; say $? "without the stop the new case fails"
grep -q -- '--- FAIL: TestYieldedRetirementResumesOnTheNextPass/log_over_the_mark' counter.log && echo "note: the old case failed as well"
git checkout -q $d/retirement_wal_wait.go
go test -race -timeout 40m -run 'Retire|Sweep|Drain|Yield|Lane|Withdraw|Quantum|Reclaim' ./$d > store.log 2>&1; code=$?; tail -3 store.log; [ $code = 0 ] || grep -E '^\s*--- FAIL|panic:' store.log | head -20; say $code "related tests of the store, race detector on"
go test -timeout 40m -run 'Retire|Retirement|Sweep|Backlog|Owed|Retain|Untrack|RepositoryCleanup' ./internal/indexer > ix.log 2>&1; code=$?; tail -3 ix.log; [ $code = 0 ] || grep -E '^\s*--- FAIL|panic:' ix.log | head -20; say $code "related tests of the indexer"
[ $bad = 0 ] && echo "RESULT all good"; exit $bad
