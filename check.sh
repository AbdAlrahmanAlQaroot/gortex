#!/bin/bash
# After a branch switch a new base should copy the index. Tests for the limit of the watcher's wait, with and without the change.
# The version with the change is the commit below this branch's own one, the version without it is two commits below that.
set -uo pipefail
step() { echo "== $(date '+%T') $*"; }
step "the machine"; nproc; free -m | sed -n 1,2p; go version
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
NEW=$(git rev-parse 'HEAD^'); W=$(mktemp -d); P=./internal/indexer
echo "with the change: $NEW"; git log --format='  %h %s' "$NEW~2..$NEW"
git worktree add -q --detach $W/new "$NEW" || { echo "RESULT: FAIL, no copy"; exit 1; }
cd $W/new
NEWTESTS='^(TestBranchSwitchCopiesTheIndexAfterALongWaitForTheLane|TestStopEndsABatchAtWork|TestABatchGivesUpItsWaitForABusyLane)$'
REASON='^TestClaimedAsyncBaseRefusesUncertifiedOrForeignPrimaryPolicy$'
green() { # name, arguments
  local n=$1; shift
  if go test -trimpath "$@" > $W/out.txt 2>&1; then echo "RESULT $n: PASS, $(grep -c '^ *--- PASS' $W/out.txt) passed, $(grep -c '^ *--- SKIP' $W/out.txt) skipped"
  else echo "RESULT $n: FAIL"; grep -E '^ *--- FAIL|^FAIL|panic:' $W/out.txt | head -40; echo "---- the output around the failures"; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|DATA RACE' $W/out.txt | cut -c1-600 | head -400; fi
}
red() { # name, the tests that must fail and no others, arguments
  local n=$1 want=$2; shift 2
  go test -trimpath "$@" > $W/out.txt 2>&1; local got; got=$(grep -oE '^ *--- FAIL: [^ ]+' $W/out.txt | sed 's/.*: //' | sort | tr '\n' ' ')
  if [ "$got" = "$want" ]; then echo "RESULT $n: PASS, exactly the expected tests fail"; else echo "RESULT $n: FAIL"; echo "  expected: $want"; echo "  got:      $got"; tail -60 $W/out.txt | cut -c1-600; fi
  grep -E 'Error:|Messages:|reads the repository again|deadline exceeded' $W/out.txt | cut -c1-260 | sort | uniq -c | head -12
}
step "vet"; go vet $P && echo "RESULT vet: PASS" || echo "RESULT vet: FAIL"
step "the new tests"; green "new tests" -v -count=1 -timeout 15m $P -run "$NEWTESTS|$REASON"
step "the new tests ten times with the race detector"; green "new tests ten times, race" -race -v -count=10 -timeout 25m $P -run "$NEWTESTS|$REASON"

step "without the change of the limit"
python3 - <<'Y'
import pathlib
p=pathlib.Path('internal/indexer/repository_mutation_coordinator.go'); s=p.read_text()
a="	ctx, endWork := laneWorkContext(ctx)\n	defer endWork()\n"; assert s.count(a)==1; p.write_text(s.replace(a,""))
Y
red "without the change of the limit" "TestBranchSwitchCopiesTheIndexAfterALongWaitForTheLane TestStopEndsABatchAtWork TestStopEndsABatchAtWork/past_the_limit_of_the_wait " -v -count=1 -timeout 15m $P -run "$NEWTESTS"
git checkout -q -- .
step "with work that no stop reaches"
python3 - <<'Y'
import pathlib
p=pathlib.Path('internal/indexer/watcher_mutation_admission.go'); s=p.read_text()
a="	return contextWithDoneChannel(context.WithoutCancel(ctx), stopped)\n"; assert s.count(a)==1; p.write_text(s.replace(a,"	_ = stopped\n	return context.WithoutCancel(ctx), func() {}\n"))
Y
red "with work that no stop reaches" "TestStopEndsABatchAtWork TestStopEndsABatchAtWork/past_the_limit_of_the_wait TestStopEndsABatchAtWork/within_the_limit_of_the_wait " -v -count=1 -timeout 15m $P -run "$NEWTESTS"
git checkout -q -- .
step "without the real reason in the log"
python3 - <<'Y'
import pathlib
p=pathlib.Path('internal/indexer/builder_dedicated_contract_copy.go'); s=p.read_text()
for a in ("generation zero has no accepted contract inputs","generation zero has no certified contract receipts"):
    assert s.count(a)==1; s=s.replace(a,"generation zero was indexed by different extractor versions")
p.write_text(s)
Y
T=TestClaimedAsyncBaseRefusesUncertifiedOrForeignPrimaryPolicy
red "without the real reason" "$T $T/accepted_without_census $T/legacy $T/pending " -v -count=1 -timeout 15m $P -run "$REASON"
git checkout -q -- .

step "the related tests of the indexer"
green "related tests" -v -count=1 -timeout 40m $P -run 'Watcher|Storm|Batch|Lane|RepositoryMutation|Claimed|Dedicated|Catchup|Contract|OutputGeneration|OutputMutation'
step end
