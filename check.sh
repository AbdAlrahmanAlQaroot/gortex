#!/bin/bash
# A name search in a linked worktree with an outdated entry of a saved file: with the fix, without it, and in v0.64.14.
set -uo pipefail
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
bad=0
say(){ if [ "$1" = 0 ]; then echo "RESULT ok $2"; else echo "RESULT BAD $2"; bad=1; fi; }
echo "tested $(git rev-parse HEAD^) on $(uname -s)"
files="internal/mcp/projection_search.go internal/mcp/pending_projection.go"
new='TestLinked(Pending)?NameSearch'
related='NameSearch|PendingSearch|ProjectionSearch|LinkedPending|PendingProjection|SearchRefus'
go vet ./internal/mcp; say $? "go vet"
go test -run "$new" -count=10 -v ./internal/mcp > new.log 2>&1; code=$?
n=$(grep -cE '^--- PASS' new.log); [ $code = 0 ] && [ "$n" = 30 ]; say $? "the three new tests, 10 times each, $n of 30 passed"
[ $code = 0 ] || grep -vE '^(=== |[[:space:]]*--- PASS)' new.log | cut -c1-400 | head -80
go test -timeout 30m -run "$related" ./internal/mcp > related.log 2>&1; code=$?; tail -2 related.log
[ $code = 0 ] || grep -E '^[[:space:]]*--- FAIL|panic:|Error:' related.log | head -30; say $code "all related tests of internal/mcp"
if [ "$(uname -s)" = Linux ]; then
  [ -z "$(gofmt -l internal/mcp)" ]; say $? formatting
  go list -test ./... > /dev/null; say $? "all packages and tests load"
  go test -race -run "$new" -count=3 ./internal/mcp > race.log 2>&1; code=$?; tail -2 race.log
  [ $code = 0 ] || grep -E '^[[:space:]]*--- FAIL|panic:|DATA RACE|Error:' race.log | head -20; say $code "the new tests with the race detector, 3 times"
  # Without the fix every new test has to fail.
  git checkout -q HEAD^^1 -- $files; git diff --cached --stat
  go test -run "$new" -v ./internal/mcp > counter.log 2>&1
  f=$(grep -cE '^--- FAIL' counter.log); [ "$f" = 3 ]; say $? "without the fix $f of 3 tests fail"
  grep -oE '^[[:space:]]*--- (FAIL|PASS): [^ ]+|projection_superseded' counter.log | sort | uniq -c
  git checkout -q HEAD -- $files
  # The same situation in v0.64.14, for information.
  git rev-parse -q --verify v0.64.14 > /dev/null || git fetch -q origin tag v0.64.14
  git worktree add -q ../v14 v0.64.14; say $? "v0.64.14 is there"
  cp internal/mcp/linked_search_outdated_entry_test.go ../v14/internal/mcp/
  ( cd ../v14 && go test -run TestLinkedNameSearchOutlivesAnOutdatedEntry -v ./internal/mcp ) > v14.log 2>&1
  echo "INFO v0.64.14:"; grep -oE '^[[:space:]]*--- (FAIL|PASS): [^ ]+|projection_superseded|undefined: .*|build failed' v14.log | sort | uniq -c
fi
[ $bad = 0 ] && echo "RESULT all good"; exit $bad
