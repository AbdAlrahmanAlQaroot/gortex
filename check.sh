#!/bin/bash
# The last step of a build waits until the write-ahead log has been copied. Two changes on top of that: the wait ends when a save of the same worktree needs the build, and the commit layer of a ticket waits as well.
# Part 1: the first change alone, also without it; format, vet, linter. Part 2: both changes, also without parts of them. Part 3: every test of the indexer that has to do with builds, lanes and the log.
# The version with both changes is the commit below this branch's own one, the first change alone the one below that.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"; go version
BOTH=$(git rev-parse 'HEAD^'); FIRST=$(git rev-parse 'HEAD~2'); OLD=$(git rev-parse 'HEAD~3'); T=$(mktemp -d); S=./internal/graph/store_sqlite; X=./internal/indexer; bad=0
echo "both changes, the first one, without them:"; git log --format='  %h %s' --no-walk=unsorted "$BOTH" "$FIRST" "$OLD"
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
W=$A/but_not_when_a_save_of_the_worktree_waits_for_it; R=$A/but_not_when_a_save_of_the_worktree_has_been_refused; L=$A/but_not_when_a_save_cannot_take_the_lane
Y=internal/indexer/view_build_yield.go; Z='return c.gate.interactiveWaiting() || byteMutationWanted(ctx)'; C=internal/indexer/checkout_coordinator.go
if [ "$PART" = 1 ]; then
  step "format"
  out=$(git diff --name-only "$OLD" "$BOTH" -- '*.go' | xargs gofmt -l); [ -z "$out" ] && result format PASS || result format "FAIL, $out"
  step "the first change alone"; git checkout -q "$FIRST" -- internal
  green "first change alone, the build waits for the log, race" 6 "${RACE[@]}" $X -run "^$A\$"
  grep -E '^ *--- ' $T/out.txt
  green "first change alone, the same five times, race" 30 "${RACE[@]}" -count=5 $X -run "^$A\$"
  limits "first change alone, a save ends the wait within a second" "the build wrote on" 15 0 1
  green "first change alone, saves during a build, race" 10 "${RACE[@]}" $X -run '^Test(ByteMutation|CommitBuild|HeldByteMutation)'
  step "without the first change"; change $Y "$Z" 'return c.gate.interactiveWaiting()'
  red "without the first change" "$A $W $R" "${RACE[@]}" $X -run "^$A\$"; git checkout -q HEAD -- .
  step "vet"; go vet $S $X > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
  step "the linter, in the version of the CI"
  export GOMEMLIMIT=9GiB; v=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml); n="golangci-lint-$v-linux-amd64"
  if (cd $T && for f in "$n.tar.gz" "golangci-lint-$v-checksums.txt"; do curl -sSfLO --retry 5 "https://github.com/golangci/golangci-lint/releases/download/v$v/$f" || exit 1; done && grep " $n.tar.gz\$" "golangci-lint-$v-checksums.txt" | sha256sum -c - && tar xzf "$n.tar.gz") &&
     "$T/$n/golangci-lint" run --timeout=30m $S/... $X/... > $T/lint.txt 2>&1; then result "linter $v" PASS; else result "linter $v" FAIL; tail -40 $T/lint.txt; fi
elif [ "$PART" = 2 ]; then
  step "both changes"
  green "a ticket's build waits for the log, race" 4 "${RACE[@]}" $X -run "^$B\$"
  grep -E '^ *--- ' $T/out.txt
  green "the same five times, race" 20 "${RACE[@]}" -count=5 $X -run "^$B\$"
  limits "a save of another worktree ends the ticket's wait within a second" "the build wrote on" 5 0 1
  limits "the layer for uncommitted changes gives up after half a second" "the build gave up" 5 0.4 2
  green "both changes, a background build waits for the log, race" 6 "${RACE[@]}" $X -run "^$A\$"
  step "without the second change"; change $C 'WithIndexOrigin(c.withLogWait(ctx), "checkout_coordinator")' 'WithIndexOrigin(ctx, "checkout_coordinator")'
  red "without the second change" "$B $B/and_publishes_what_it_has_built $B/but_not_when_a_save_of_another_worktree_needs_the_lane" "${RACE[@]}" $X -run "^($A|$B)\$"; git checkout -q HEAD -- .
  step "a ticket's layer for uncommitted changes waits as well"; change $C 'ctx = store_sqlite.WithCheckoutWithdrawalLane(ctx)' 'ctx = c.withLogWait(store_sqlite.WithCheckoutWithdrawalLane(ctx))'
  red "a ticket's layer for uncommitted changes waits as well" "$B $B/but_the_layer_for_uncommitted_changes_gives_up" "${RACE[@]}" $X -run "^$B\$"; git checkout -q HEAD -- .
  step "the wait does not look for the builds of other worktrees"; change $Y "$Z" 'return byteMutationWanted(ctx)'
  red "the wait does not look for the builds of other worktrees" "$A $L $B $B/but_not_when_a_save_of_another_worktree_needs_the_lane" "${RACE[@]}" $X -run "^($A|$B)\$"; git checkout -q HEAD -- .
else
  step "every test of the indexer that has to do with builds, lanes and the log, race, four at a time"
  if ! go test -c "${RACE[@]}" -o $T/indexer.test $X > $T/build.txt 2>&1; then result "related tests of the indexer" "FAIL, it does not compile"; head -40 $T/build.txt; exit 1; fi
  cd internal/indexer; t=$SECONDS
  $T/indexer.test -test.list 'Coordinator|Checkout|CommitBuild|CommitLayer|Withdrawal|Drain|Lane|BuildGate|Base|Warmup|WAL|Suspend|Retire|ByteMutation|Refresh|Yield' | grep '^Test' > $T/list.txt; echo "$(wc -l < $T/list.txt) tests"
  for i in 0 1 2 3; do ( $T/indexer.test -test.v -test.timeout 50m -test.run "^($(awk -v i=$i 'NR%4==i' $T/list.txt | paste -sd'|' -))\$" > $T/w$i.txt 2>&1; echo $? > $T/c$i ) & done; wait
  cat $T/w?.txt > $T/all.txt; p=$(grep -c '^--- PASS' $T/all.txt); s=$(grep -c '^--- SKIP' $T/all.txt)
  if [ "$(cat $T/c? | tr -d '\n')" = 0000 ] && [ $((p+s)) -ge "$(wc -l < $T/list.txt)" ]; then result "related tests of the indexer" "PASS, $p passed, $s skipped, $((SECONDS-t)) s"
  else result "related tests of the indexer" "FAIL, codes $(cat $T/c? | tr '\n' ' '), $p passed"; for i in 0 1 2 3; do around $T/w$i.txt; done; fi
  echo "INFO the slowest:"; grep -hE '^--- (PASS|FAIL)' $T/all.txt | sed -E 's/^--- [A-Z]+: ([^ ]+) \(([0-9.]+)s\)/\2 \1/' | sort -rn | head -12
fi
step "end, code $bad"; exit $bad
