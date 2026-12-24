#!/bin/bash
# The last step of a background build waits until the write-ahead log has been copied. Before, it gave up after half a second, and the whole build was lost.
# Part 1: the tests of the store, the new one also without the change; vet and linter. Part 2: the tests of the build, also without the change. Part 3: every test of the indexer that has to do with builds, lanes and the log.
# The version with the change is the commit below this branch's own one.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"; go version
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
NEW=$(git rev-parse 'HEAD^'); OLD=$(git rev-parse 'HEAD~2'); T=$(mktemp -d); S=./internal/graph/store_sqlite; X=./internal/indexer; bad=0
echo "with the change: $NEW"; git log --format='  %h %s' -1 "$NEW"; echo "without it: $OLD"
RACE=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
result() { echo "RESULT $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
around() { grep -E '^ *--- FAIL|^FAIL|panic:' "$1" | head -40; echo "---- the output around the failures"; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' "$1" | cut -c1-600 | head -300; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -trimpath -v -count=1 "$@" > $T/out.txt 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' $T/out.txt)
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' $T/out.txt) skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed"; around $T/out.txt; fi
}
red() { # name, the tests that must fail and no others, arguments
  local n=$1 want=$2 got; shift 2
  go test -trimpath -v -count=1 "$@" > $T/out.txt 2>&1; got=$(grep -oE '^ *--- FAIL: [^ ]+' $T/out.txt | sed 's/.*: //' | sort | tr '\n' ' ')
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
A=TestBackgroundWithdrawalOutlastsARunningCheckpoint; B=TestBackgroundCommitBuildWaitsForTheLog
if [ "$PART" = 1 ]; then
  step "format"
  out=$(git diff --name-only "$OLD" "$NEW" -- '*.go' | xargs gofmt -l); [ -z "$out" ] && result format PASS || result format "FAIL, $out"
  step "the store, with the change"
  green "waits for the log and withdrawals, race" 20 "${RACE[@]}" $S -run 'WALWait|WarmupWAL|Withdrawal|RetirementWAL|WarmupShrink'
  green "the new test of the store ten times, race" 10 "${RACE[@]}" -count=10 $S -run "^$A\$"
  step "the withdrawal as before"; git checkout -q "$OLD" -- internal/graph/store_sqlite/payload_withdrawal.go
  red "the withdrawal as before" "$A" "${RACE[@]}" $S -run "^$A\$|^TestStartupWALWait"; git checkout -q HEAD -- .
  step "vet"; go vet $S $X > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
  step "the linter, in the version of the CI"
  export GOMEMLIMIT=9GiB; v=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml); n="golangci-lint-$v-linux-amd64"
  if (cd $T && for f in "$n.tar.gz" "golangci-lint-$v-checksums.txt"; do curl -sSfLO --retry 5 "https://github.com/golangci/golangci-lint/releases/download/v$v/$f" || exit 1; done && grep " $n.tar.gz\$" "golangci-lint-$v-checksums.txt" | sha256sum -c - && tar xzf "$n.tar.gz") &&
     "$T/$n/golangci-lint" run --timeout=30m $S/... $X/... > $T/lint.txt 2>&1; then result "linter $v" PASS; else result "linter $v" FAIL; tail -40 $T/lint.txt; fi
elif [ "$PART" = 2 ]; then
  C=internal/indexer/checkout_coordinator.go; L='ctx = store_sqlite.WithStartupWALWait(ctx, c.gate.interactiveWaiting)'
  step "the build, with the change"
  green "the build waits for the log, race" 4 "${RACE[@]}" $X -run "^$B\$"
  grep -E '^ *--- ' $T/out.txt
  green "the same five times, race" 20 "${RACE[@]}" -count=5 $X -run "^$B\$"
  green "the test whose preparation moved, race" 2 "${RACE[@]}" $X -run '^TestCommitBuildWALPressureStaysSeparateFromPrioritySuspension$'
  step "a background build without the longer wait"; change $C "$L" '_ = c.gate.interactiveWaiting'
  red "without the longer wait" "$B $B/and_publishes_what_it_has_built $B/and_gives_the_lane_to_a_save $B/but_not_when_a_save_cannot_take_the_lane" "${RACE[@]}" $X -run "^$B\$"; git checkout -q HEAD -- .
  step "the wait does not look for a save"; change $C "$L" 'ctx = store_sqlite.WithStartupWALWait(ctx, nil); _ = c.gate.interactiveWaiting'
  red "the wait does not look for a save" "$B $B/but_not_when_a_save_cannot_take_the_lane" "${RACE[@]}" $X -run "^$B\$"; git checkout -q HEAD -- .
else
  step "every test of the indexer that has to do with builds, lanes and the log, race, four at a time"
  if ! go test -trimpath -c "${RACE[@]}" -o $T/indexer.test $X > $T/build.txt 2>&1; then result "related tests of the indexer" "FAIL, it does not compile"; head -40 $T/build.txt; exit 1; fi
  cd internal/indexer; t=$SECONDS
  $T/indexer.test -test.list 'Coordinator|Checkout|CommitBuild|CommitLayer|Withdrawal|Drain|Lane|BuildGate|Base|Warmup|WAL|Suspend|Retire' | grep '^Test' > $T/list.txt; echo "$(wc -l < $T/list.txt) tests"
  for i in 0 1 2 3; do ( $T/indexer.test -test.v -test.timeout 50m -test.run "^($(awk -v i=$i 'NR%4==i' $T/list.txt | paste -sd'|' -))\$" > $T/w$i.txt 2>&1; echo $? > $T/c$i ) & done; wait
  cat $T/w?.txt > $T/all.txt; p=$(grep -c '^--- PASS' $T/all.txt); s=$(grep -c '^--- SKIP' $T/all.txt)
  if [ "$(cat $T/c? | tr -d '\n')" = 0000 ] && [ $((p+s)) -ge "$(wc -l < $T/list.txt)" ]; then result "related tests of the indexer" "PASS, $p passed, $s skipped, $((SECONDS-t)) s"
  else result "related tests of the indexer" "FAIL, codes $(cat $T/c? | tr '\n' ' '), $p passed"; for i in 0 1 2 3; do around $T/w$i.txt; done; fi
  echo "INFO the slowest:"; grep -hE '^--- (PASS|FAIL)' $T/all.txt | sed -E 's/^--- [A-Z]+: ([^ ]+) \(([0-9.]+)s\)/\2 \1/' | sort -rn | head -12
fi
step "end, code $bad"; exit $bad
