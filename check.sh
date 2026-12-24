#!/bin/bash
# The first base of a repository is copied after the commit layers that are being built. Tests with and without the change.
# The version with the change is the commit below this branch's own one.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
step "the machine"; nproc; free -m | sed -n 1,2p; go version
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
NEW=$(git rev-parse 'HEAD^'); W=$(mktemp -d); P=./internal/indexer; S=./internal/graph/store_sqlite
echo "with the change: $NEW"; git log --format='  %h %s' "$NEW~2..$NEW"
git worktree add -q --detach $W/new "$NEW" || { echo "RESULT: FAIL, no copy"; exit 1; }
cd $W/new
WAIT='TestClaimedBaseCopyStartsAfterACommitLayer|TestClaimedBaseCopyWaitForCommitLayersIsBounded|TestClaimedBaseWaitForACommitLayerEndsWithTheBuild|TestOnlyCommitLayerBuildsHoldTheBaseCopy|TestWaitForACommitLayerNeverHoldsSomebodyWhoWaits|TestClosingARepositoryReleasesItsBaseCopy'
USE='TestLastUseGivesWayToABusyStore'
green() { # name, arguments
  local n=$1; shift
  if go test -trimpath "$@" > $W/out.txt 2>&1; then echo "RESULT $n: PASS, $(grep -c '^ *--- PASS' $W/out.txt) passed, $(grep -c '^ *--- SKIP' $W/out.txt) skipped"
  else echo "RESULT $n: FAIL"; grep -E '^ *--- FAIL|^FAIL|panic:' $W/out.txt | head -40; echo "---- the output around the failures"; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' $W/out.txt | cut -c1-600 | head -400; fi
}
red() { # name, the tests that must fail and no others, arguments
  local n=$1 want=$2; shift 2
  go test -trimpath "$@" > $W/out.txt 2>&1; local got; got=$(grep -oE '^ *--- FAIL: [^ ]+' $W/out.txt | sed 's/.*: //' | sort | tr '\n' ' ')
  want=$(echo $want | tr ' ' '\n' | sort | tr '\n' ' ')
  if [ "$got" = "$want" ]; then echo "RESULT $n: PASS, exactly the expected tests fail"; else echo "RESULT $n: FAIL"; echo "  expected: $want"; echo "  got:      $got"; tail -60 $W/out.txt | cut -c1-600; fi
  grep -E 'Error:|Messages:|_test.go:[0-9]+: ' $W/out.txt | cut -c1-260 | sort | uniq -c | head -14
}
change() { # file, old text, new text
  python3 - "$@" <<'Y'
import pathlib, sys
f, old, new = sys.argv[1:]
p = pathlib.Path(f); s = p.read_text()
assert s.count(old) == 1, (f, old, s.count(old))
p.write_text(s.replace(old, new))
Y
}
if [ "$PART" = 1 ]; then
  step "vet"; go vet $P $S ./cmd/gortex && echo "RESULT vet: PASS" || echo "RESULT vet: FAIL"
  step "the new tests"; green "new tests" -v -count=1 -timeout 15m $P -run "^($WAIT|$USE)\$"
  green "new test of the store" -v -count=1 -timeout 15m $S -run '^TestRecordCheckoutUseUnlessBusy$'
  step "the new tests ten times with the race detector"; green "new tests ten times, race" -race -v -count=10 -timeout 40m $P -run "^($WAIT|$USE)\$"

  B=internal/indexer/builder_dedicated_claimed.go C=internal/indexer/checkout_coordinator.go U=internal/indexer/dedicated_base_startup.go I=internal/indexer/checkout_idle_release.go
  H=TestWaitForACommitLayerNeverHoldsSomebodyWhoWaits
  step "a copy that does not wait"
  change $B 'if takeCopy && request.CopyHeldBy != nil && ' 'if false && '
  red "a copy that does not wait" "TestClaimedBaseCopyStartsAfterACommitLayer TestClaimedBaseCopyWaitForCommitLayersIsBounded TestClaimedBaseWaitForACommitLayerEndsWithTheBuild $H $H/a_caller_waits_for_the_base $H/HEAD_moves $H/the_daemon_stops" -v -count=1 -timeout 15m $P -run "^($WAIT)\$"
  git checkout -q -- .
  step "a copy that waits after a save too"
  change $C $'	out, settled := preflight(preCtx)\n	commitLayer.set(!c.commitLayerCurrent.Load())\n' $'	out, settled := preflight(preCtx)\n	commitLayer.set(true)\n'
  red "a copy that waits after a save too" "TestOnlyCommitLayerBuildsHoldTheBaseCopy" -v -count=1 -timeout 15m $P -run "^($WAIT)\$"
  git checkout -q -- .
  step "a layer that is reported after the base was asked for"
  change $C $'	commitLayer.set(!c.commitLayerCurrent.Load())\n	preflight := ' $'	preflight := '
  red "a layer reported too late" "TestOnlyCommitLayerBuildsHoldTheBaseCopy" -v -count=1 -timeout 15m $P -run "^($WAIT)\$"
  git checkout -q -- .
  step "a wait that goes on while somebody waits for the base"
  change $U 'free := p.waiters > 0 || ' 'free := '
  red "somebody who waits is held" "$H $H/a_caller_waits_for_the_base" -v -count=1 -timeout 15m $P -run "^($WAIT)\$"
  git checkout -q -- .
  step "a last-use record that queues as before"
  change $I 'if err := l.flushCheckoutUseWhenFree(ctx); err != nil {' 'if err := l.flushCheckoutUse(ctx); err != nil {'
  red "the record queues as before" "$USE" -v -count=1 -timeout 15m $P -run "^$USE\$"
  git checkout -q -- .
  step "a last-use record that gives way for ever"
  change $I 'now.Sub(s.delayedSince) < checkoutUseMaxDelay' 'now.After(s.delayedSince)'
  red "the record gives way for ever" "$USE" -v -count=1 -timeout 15m $P -run "^$USE\$"
  git checkout -q -- .
  step "a release that looks only at the record"
  change $I 'used.After(in.LastUse)' 'false && used.After(in.LastUse)'
  red "the release looks only at the record" "$USE" -v -count=1 -timeout 15m $P -run "^$USE\$"
  git checkout -q -- .
else
  step "the related tests of the indexer"
  green "related tests, indexer" -v -count=1 -timeout 60m $P -run 'Claimed|InitialBase|InitialCopy|Dedicated|Publisher|Publication|Coordinator|Idle|Park|LastUse|LastUsed|CheckoutUse|Resume|Lane|Gate|RefView|Pin|Watcher|Lifecycle|Linked|BaseAdvance|Preflight'
  step "the related tests of the store"
  green "related tests, store" -v -count=1 -timeout 40m $S -run 'CheckoutUse|Catalog|InitialCopy|CopyPayload|Yield|WriteGate|Dedicated|Schema'
  step "the related tests of the program"
  green "related tests, program" -v -count=1 -timeout 40m ./cmd/gortex -run 'KnownBase|Base|Startup|Warmup|Lifecycle|Linked|Worktree|Idle|BuildLane'
fi
step end
