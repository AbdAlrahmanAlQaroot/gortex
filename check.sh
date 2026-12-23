#!/bin/bash
# The new workflow test with the rule, and the same test on the old workflow files, where it has to fail.
set -uo pipefail
go vet ./scripts/ci-result && go test -count=1 -v -run 'TestPullRequestRunsAreCancelledOnceOutdated|TestMainPushRuns|TestCodeTrigger|TestUnrelatedLabels' ./scripts/ci-result 2>&1 | tail -30; a=${PIPESTATUS[0]}
go test -count=1 ./scripts/ci-result ./internal/workflowtest ./bench/check-budgets 2>&1 | tail -15; b=${PIPESTATUS[0]}
git show "${BEFORE:-origin/main}":.github/workflows/skill-drift.yml > .github/workflows/skill-drift.yml
go test -count=1 -run TestPullRequestRunsAreCancelledOnceOutdated ./scripts/ci-result 2>&1 | tail -8; c=${PIPESTATUS[0]}
echo "RESULT new test $a, packages $b, on one old workflow file $c (want 0 0 1)"
[ "$a$b$c" = 001 ]
