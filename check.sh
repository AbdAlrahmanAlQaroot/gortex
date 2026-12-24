#!/bin/bash
# #2892 merged into the last bundle: its tests, counter-checks, the facade, view and checkout tests of internal/mcp, vet, formatting.
set -uo pipefail
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
bad=0
say(){ if [ "$1" = 0 ]; then echo "RESULT ok $2"; else echo "RESULT BAD $2"; bad=1; fi; }
grep -m1 'model name' /proc/cpuinfo; echo "tested $(git rev-parse HEAD^)"
go list -test ./... > /dev/null; say $? "all packages and tests load"
go vet ./cmd/gortex ./internal/indexer ./internal/mcp; say $? "go vet"
[ -z "$(gofmt -l internal/mcp cmd/gortex internal/indexer)" ]; say $? formatting
new='TestWorkspaceCheckoutsRepoRefusalNamesFamily|TestRefViewGraphIDAmbiguityNamesTheListing'
go test -race -count=3 -run "^($new)\$" -v ./internal/mcp > new.log 2>&1; code=$?
n=$(grep -cE '^--- PASS' new.log); [ $code = 0 ] && [ "$n" = 6 ]; say $? "the two tests, 3 times each, $n of 6 passed"
[ $code = 0 ] || tail -40 new.log
git checkout -q HEAD^^1 -- internal/mcp/facade_tools.go internal/mcp/view_ref.go
go test -run "^($new)\$" -v ./internal/mcp > counter.log 2>&1
f=$(grep -cE '^--- FAIL' counter.log); [ "$f" = 2 ]; say $? "without the change $f of 2 tests fail"
[ "$f" = 2 ] || tail -40 counter.log
git checkout -q HEAD -- internal/mcp/facade_tools.go internal/mcp/view_ref.go
go test -timeout 40m -run 'Facade|View|Checkout|Famil|Workspace|Scope|Refus|Unknown|Docs' ./internal/mcp > mcp.log 2>&1; code=$?; tail -3 mcp.log
[ $code = 0 ] || grep -E '^\s*--- FAIL|panic:' mcp.log | head -20; say $code "facade, view, checkout and scope tests of internal/mcp"
[ $bad = 0 ] && echo "RESULT all good"; exit $bad
