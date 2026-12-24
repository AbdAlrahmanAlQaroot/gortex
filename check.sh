#!/bin/bash
# TestWALBulkPressureResetsDuringWriteStorm, before (old) and after (new) a change of the test: how often does it pass, alone
# and next to other test programs that use the same disk? Does the new one fail without the code that it protects?
set -uo pipefail
STORE=internal/graph/store_sqlite
T=TestWALBulkPressureResetsDuringWriteStorm
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false '-gcflags=modernc.org/libc/...=-race=false')

native() { if [ "$WIN" = 1 ]; then cygpath -w "$1"; else echo "$1"; fi; }

build() { # name, flags
  local n=$1; shift
  (cd "$W/src/$STORE" && go test -c -o "$W/$n.exe" "$@" .) || { echo "RESULT BAD build $n"; exit 1; }
}

on() { # folder for temporary files, program, arguments
  local t p=$2; t=$(native "$1"); shift 2
  (cd "$W/src/$STORE" && TMP=$t TEMP=$t TMPDIR=$t "$W/$p.exe" -test.v "$@") 2>&1
}

many() { # words for the result, folder, program, runs: prints the result, adds it to a total
  local out ok bad
  out=$(on "$2" "$3" -test.count="$4" -test.timeout 15m -test.run "^$T\$")
  ok=$(grep -c '^--- PASS' <<< "$out"); bad=$(grep -c '^--- FAIL' <<< "$out")
  echo "$1 | $3 | $ok passed, $bad failed"
  PASSED[$3]=$((${PASSED[$3]:-0} + ok)); FAILED[$3]=$((${FAILED[$3]:-0} + bad))
  grep -E 'Messages|no pressure reset|panic|DATA RACE|_test.go:[0-9]+: *$|expected|actual' <<< "$out" | sort | uniq -c | sort -rn | head -6
  grep -oE 'an edit ended the attempt after .*' <<< "$out" | sed 's/^/ACCEPTED /'
  grep -E '^--- PASS' <<< "$out" | sed -E 's/.*\(([0-9.]+)s\)/\1/' | sort -n | awk '{a[NR]=$1} END{if (NR) print "   seconds per run: median " a[int((NR+1)/2)] ", longest " a[NR]}'
}

total() { # words, programs
  local w=$1 p; shift
  for p in "$@"; do echo "RESULT $w | $p | ${PASSED[$p]:-0} passed, ${FAILED[$p]:-0} failed"; done
  PASSED=(); FAILED=()
}

load() { # number, tests: other tests of the package again and again
  local t="$W/tmp/load$1"; mkdir -p "$t"
  while [ ! -e "$W/stop" ]; do on "$t" store-load -test.shuffle on -test.timeout 5m -test.run "$2" >> "$W/load-$1.txt"; done
}

without() { # words, file, sed expression, program, expected in the output
  local out ok
  sed -i "$3" "$W/src/$STORE/$2"
  [ "$(git -C "$W/src" diff --shortstat | wc -l)" = 1 ] || { echo "RESULT BAD nothing changed for: $1"; return; }
  build "$4" "${RACE[@]}"
  out=$(on "$W/tmp" "$4" -test.count=10 -test.timeout 5m -test.run "^$T\$")
  ok=$(grep -c '^--- PASS' <<< "$out")
  echo "RESULT $([ "$ok" = 0 ] && grep -q "^--- FAIL: $T" <<< "$out" && echo "ok   the test fails" || echo "$ok of 10 passed") without: $1 ($4)"
  grep -E 'Messages|no pressure reset|panic|expected|actual' <<< "$out" | sort | uniq -c | sort -rn | head -4
  git -C "$W/src" checkout -q -- .
}

main() {
  local i new old
  W=$RUNNER_TEMP/w; mkdir -p "$W/tmp"; WIN=0; [ "${OS:-}" = Windows_NT ] && WIN=1
  declare -gA PASSED FAILED
  new=$(git rev-parse HEAD^); old=$(git rev-parse HEAD~5)
  echo "new $new, old $old"
  git worktree add -q --detach "$W/src" "$old" || exit 1
  build old "${RACE[@]}"; [ $WIN = 1 ] && build old-c
  git -C "$W/src" checkout -q --detach "$new" || exit 1
  build new "${RACE[@]}"; [ $WIN = 1 ] && build new-c
  cp "$W/new.exe" "$W/store-load.exe"
  (cd "$W/src" && go vet ./$STORE) && echo "RESULT ok   go vet" || echo "RESULT BAD  go vet"
  echo "built $(date -u +%T)"

  many "alone" "$W/tmp" old 60; many "alone" "$W/tmp" new 60
  total "alone" old new
  if [ $WIN = 1 ]; then
    c=$(cygpath -u "$USERPROFILE")/AppData/Local/Temp/storm; mkdir -p "$c"
    many "slow disk C:, without the race detector" "$c" old-c 20; many "slow disk C:, without the race detector" "$c" new-c 100
    total "slow disk C:, without the race detector" old-c new-c
  fi

  load 1 'Test[A-F]' & load 2 'Test[G-R]' & load 3 'Test[S-V]' &
  sleep 20
  for i in 1 2 3 4 5 6; do
    many "next to three other test programs" "$W/tmp" old 10; many "next to three other test programs" "$W/tmp" new 50
    many "next to three other test programs" "$W/tmp" new 50; many "next to three other test programs" "$W/tmp" old 10
  done
  total "next to three other test programs" old new
  : > "$W/stop"
  if [ $WIN = 1 ]; then taskkill //F //IM store-load.exe > /dev/null 2>&1; else pkill store-load.exe; fi
  wait
  echo "tests that ran next to it: $(cat "$W"/load-*.txt | grep -c '^--- ')"
  echo "with load done $(date -u +%T)"

  if [ $WIN = 0 ]; then
    without "the early retry after a cut-off attempt" wal_reclaim.go '/^func (s \*Store) earlyPressureYield/a\	return false' new-m1
    without "resets under pressure" wal_reclaim_pressure.go 's/^	walPressureOff = false$/	walPressureOff = true/' new-m2
    without "giving way to an edit" wal_reclaim_observations.go '/^func (s \*Store) reclaimDemandCause/a\	return nil' new-m3
    without "a reset inside a bulk window" wal_reclaim.go 's/^	return r.leaseOverride || r.bound || r.producerWaiting$/	return r.bound || r.producerWaiting/' new-m4
    git -C "$W/src" checkout -q --detach "$old"
    without "the early retry after a cut-off attempt" wal_reclaim.go '/^func (s \*Store) earlyPressureYield/a\	return false' old-m1
    git -C "$W/src" checkout -q --detach "$new"
  fi
  out=$(on "$W/tmp" new -test.timeout 20m -test.run 'WAL|Reclaim'); rc=$?
  echo "RESULT $([ $rc = 0 ] && echo 'ok  ' || echo BAD) all log tests: exit $rc, $(grep -c '^--- PASS' <<< "$out") passed, $(grep -c '^--- FAIL' <<< "$out") failed"
  grep -E -A8 '^ *--- FAIL|DATA RACE' <<< "$out" | head -40
  date -u +%T
}
main; exit
