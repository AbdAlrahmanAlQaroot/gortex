#!/bin/bash
# The commit layer of a ticket waits until the write-ahead log has been copied, the layer for uncommitted changes gives up after half a second.
# The corrected test of that, also without parts of the change. The version with the test is the commit below this branch's own one.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"; go version
NEW=$(git rev-parse "HEAD^"); T=$(mktemp -d); X=./internal/indexer; bad=0
git log --format="  %h %s" -3 "$NEW"
RACE=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
result() { echo "RESULT $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
around() { grep -E '^ *--- FAIL|^FAIL|panic:' "$1" | head -40; echo "---- the output around the failures"; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' "$1" | cut -c1-600 | head -300; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -v -count=1 "$@" > $T/out.txt 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' $T/out.txt)
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' $T/out.txt) skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed"; around $T/out.txt; fi
}
red() { # name, the tests that must fail and no others, arguments
  local n=$1 want=$2 got; shift 2
  go test -v -count=1 "$@" > $T/out.txt 2>&1; got=$(grep -oE '^ *--- FAIL: [^ ]+' $T/out.txt | sed 's/.*: //' | sort | tr '\n' ' ')
  want=$(echo $want | tr ' ' '\n' | sort | tr '\n' ' ')
  if [ "$got" = "$want" ]; then result "$n" "PASS, exactly the expected tests fail"; else result "$n" "FAIL"; echo "  expected: $want"; echo "  got:      $got"; tail -80 $T/out.txt | cut -c1-600; fi
  grep -E '^ *(Error|Error Trace|Messages):|_test.go:[0-9]+: ' $T/out.txt | cut -c1-260 | sort | uniq -c | head -24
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
limits() { # name, text before the time, least number of times, smallest, largest (seconds): reads the output of the last green
  python3 - "$T/out.txt" "$@" <<'Y'
import re, sys
f, name, text, least, low, high = sys.argv[1:]
unit = {'\u00b5s': 1e-6, 'us': 1e-6, 'ms': 1e-3, 's': 1.0}
all = [float(n) * unit[u] for n, u in re.findall(re.escape(text) + r' ([0-9.]+)(\u00b5s|us|ms|s) after', open(f, encoding='utf-8').read())]
ok = len(all) >= int(least) and all and min(all) >= float(low) and max(all) <= float(high)
print(f"RESULT {name}: {'PASS' if ok else 'FAIL'}, {len(all)} times, {min(all, default=0):.2f} to {max(all, default=0):.2f} s, allowed {low} to {high} s")
sys.exit(not ok)
Y
  [ $? = 0 ] || bad=1
}
A=TestBackgroundCommitBuildWaitsForTheLog; B=TestTicketCommitBuildWaitsForTheLog
Y=internal/indexer/view_build_yield.go; Z='return c.gate.interactiveWaiting() || byteMutationWanted(ctx)'; C=internal/indexer/checkout_coordinator.go
step "format"
out=$(gofmt -l internal/indexer internal/graph/store_sqlite); [ -z "$out" ] && result format PASS || result format "FAIL, $out"
step "the corrected test"
green "a ticket's build waits for the log, race" 4 "${RACE[@]}" $X -run "^$B\$"
grep -E '^ *--- ' $T/out.txt
green "the same five times, race" 20 "${RACE[@]}" -count=5 $X -run "^$B\$"
limits "a save of another worktree ends the ticket's wait within a second" "the build wrote on" 5 0 1
limits "the layer for uncommitted changes gives up after half a second" "the build gave up" 5 0.4 2
green "a background build waits for the log, race" 7 "${RACE[@]}" $X -run "^$A\$"
step "without the change for tickets"; change $C 'WithIndexOrigin(c.withLogWait(ctx), "checkout_coordinator")' 'WithIndexOrigin(ctx, "checkout_coordinator")'
red "without the change for tickets" "$B $B/and_publishes_what_it_has_built $B/but_not_when_a_save_of_another_worktree_needs_the_lane" "${RACE[@]}" $X -run "^$B\$"; git checkout -q HEAD -- .
step "a ticket's layer for uncommitted changes waits as well"; change $C 'ctx = store_sqlite.WithCheckoutWithdrawalLane(ctx)' 'ctx = c.withLogWait(store_sqlite.WithCheckoutWithdrawalLane(ctx))'
red "a ticket's layer for uncommitted changes waits as well" "$B $B/but_the_layer_for_uncommitted_changes_gives_up" "${RACE[@]}" $X -run "^$B\$"; git checkout -q HEAD -- .
step "the wait does not look for the builds of other worktrees"; change $Y "$Z" 'return byteMutationWanted(ctx)'
red "the wait does not look for the builds of other worktrees" "$B $B/but_not_when_a_save_of_another_worktree_needs_the_lane" "${RACE[@]}" $X -run "^$B\$"; git checkout -q HEAD -- .
step "vet"; go vet $X > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
step "end, code $bad"; exit $bad
