#!/bin/bash
# TestContractBaselinePauseHoldsForAWaitingRequest failed in 6 of 42 runs. Is it the background repair, which meets a receipt that the test
# has only half written? The commit below this branch's own one lets the test hold the repository's lane while it writes. Both versions run
# 200 times as they are, with one line of output added that counts what the repair did, and 60 times with a pause of 20 ms
# between the two writes and a repair that starts 10 ms later, so that it falls into the pause.
set -uo pipefail
step() { echo "== $(date '+%T') $*"; }
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"; go version
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
W=$(mktemp -d); FIX=$(git rev-parse 'HEAD^'); OLD=$(git rev-parse 'HEAD^^'); echo "with the fix: $FIX, without it: $OLD"
T=TestContractBaselinePauseHoldsForAWaitingRequest; F=internal/indexer/contract_receipt_rebuild_test.go; rc=0
cat > $W/edit.py <<'P'
import sys, pathlib
f, pause = pathlib.Path(sys.argv[1]), sys.argv[2] == 'pause'
s = f.read_text()
def put(a, b):
    global s
    if s.count(a) != 1:
        sys.exit(f'RESULT FAIL, not once in the file: {a[:80]}')
    s = s.replace(a, b)
put('	require.False(t, <-second)\n', '''	admittedAgain := <-second
	repairs := 0
	for _, entry := range f.logs.All() {
		if entry.Message == "contract stuck repair" {
			repairs++
			if repairs == 1 {
				t.Log("the repair:", entry.ContextMap())
			}
		}
	}
	fmt.Printf("COUNT failed=%v repair=%v\\n", admittedAgain, repairs > 0)
	require.False(t, admittedAgain)
''')
if pause:
    put('	require.NoError(t, store.AcceptContractBoundaryReceiptsContext(t.Context(), rows))\n', '	time.Sleep(20 * time.Millisecond)\n	require.NoError(t, store.AcceptContractBoundaryReceiptsContext(t.Context(), rows))\n')
    put('	r, err := NewContractStuckRepair(ContractStuckRepairOptions{Store: store, MultiIndexer: f.mi, Baseline: capture, Coordinator: f.c, Logger: f.options.Logger, Period: contractRepairTestPeriod})\n', '	r, err := newContractStuckRepair(ContractStuckRepairOptions{Store: store, MultiIndexer: f.mi, Baseline: capture, Coordinator: f.c, Logger: f.options.Logger, Period: contractRepairTestPeriod}, func(r *ContractStuckRepair) { r.beforeLane = func(string) { time.Sleep(10 * time.Millisecond) } })\n')
f.write_text(s)
P
one() { # tree, pause or none, times, the title
  step "$4"
  git -C $W/$1 checkout -q -- . && python3 -I $W/edit.py $W/$1/$F $2 || { rc=1; return; }
  (cd $W/$1 && go test -trimpath -timeout 25m ./internal/indexer -count=$3 -v -run "^$T\$") > $W/out 2>&1
  local pass bad; pass=$(grep -c "^--- PASS: $T" $W/out); bad=$(grep -c "^--- FAIL: $T" $W/out)
  echo "RESULT $4: $pass passed, $bad failed; $(grep -oE 'COUNT failed=(true|false) repair=(true|false)' $W/out | sort | uniq -c | awk '{printf "%s%s with %s %s", n++ ? ", " : "", $1, $3, $4}')"
  [ $((pass + bad)) -eq "$3" ] || { echo "RESULT FAIL, not every run was counted"; tail -30 $W/out | cut -c1-300; rc=1; }
  grep -A1 'the repair:' $W/out | head -4 | cut -c1-300; grep -E 'Error Trace|Error:' $W/out | sort | uniq -c | head -6
  LAST_BAD=$bad
}
git worktree add -q --detach $W/fix "$FIX" && git worktree add -q --detach $W/old "$OLD" || { echo "RESULT FAIL, no copies"; exit 1; }
step "vet"; (cd $W/fix && go vet ./internal/indexer) && echo "RESULT vet: PASS" || { echo "RESULT vet: FAIL"; exit 1; }
one old none 200 "as it is, without the fix"
one fix none 200 "as it is, with the fix"; [ "$LAST_BAD" = 0 ] || rc=1
one old pause 60 "with the pause, without the fix"; [ "$LAST_BAD" != 0 ] || { echo "RESULT the pause does not make it fail, so the cause is another one"; rc=1; }
one fix pause 60 "with the pause, with the fix"; [ "$LAST_BAD" = 0 ] || rc=1
step "the other tests of the file and of the repair, with the fix"
git -C $W/fix checkout -q -- .
R="^($(cd $W/fix/internal/indexer && grep -hoE '^func Test[A-Za-z0-9_]*' contract_receipt_rebuild_test.go contract_stuck_repair*_test.go | awk '{print $2}' | sort -u | paste -sd'|' -))\$"
(cd $W/fix && go test -trimpath -race -timeout 25m ./internal/indexer -count=2 -v -run "$R") > $W/out 2>&1; c=$?
echo "RESULT the neighbours, twice, with the race detector: $(grep -c '^--- PASS' $W/out) passed, $(grep -c '^--- FAIL' $W/out) failed, code $c"; [ $c = 0 ] || { rc=1; grep -E -A6 '^--- FAIL|DATA RACE' $W/out | head -60 | cut -c1-300; }
step "end, code $rc"; exit $rc
