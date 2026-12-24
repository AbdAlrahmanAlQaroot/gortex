#!/bin/bash
# Background writers are slowed when a reader keeps the log from being reset. Are they left alone when only the disk is slow?
# Part 1: the tests, and whether they fail without the change. Part 2: a large write behind a slow disk, before and after.
set -uo pipefail
STORE=internal/graph/store_sqlite
SLOW=TestWALBoundDoesNotPaceWritersBehindASlowCopy
LONG=TestWALBoundPacesWritersBehindALongReader
F=wal_background_bound.go
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false '-gcflags=modernc.org/libc/...=-race=false')
WIN=0; [ "${OS:-}" = Windows_NT ] && WIN=1
W=$RUNNER_TEMP/w; mkdir -p "$W/tmp"
NEW=$(git rev-parse HEAD^); OLD=$(git rev-parse HEAD^^); RELEASED=9c9e5c224a63a3d6104ede376fc38ddbf76a17e2 # v0.64.14
native() { if [ $WIN = 1 ]; then cygpath -w "$1"; else echo "$1"; fi; }

build() { # name, flags
  local n=$1; shift
  (cd "$W/src/$STORE" && go test -c -o "$W/$n.exe" "$@" .) || { echo "RESULT BAD build $n"; exit 1; }
}

run() { # program, arguments
  local t p=$1; t=$(native "$W/tmp"); shift
  (cd "$W/src/$STORE" && TMP=$t TEMP=$t TMPDIR=$t "$W/$p.exe" -test.v "$@") 2>&1
}

many() { # words, program, runs, tests
  local out
  out=$(run "$2" -test.count="$3" -test.timeout 20m -test.run "$4")
  echo "RESULT $1 | $(grep -c '^--- PASS' <<< "$out") passed, $(grep -c '^--- FAIL' <<< "$out") failed"
  grep -E '^--- PASS' <<< "$out" | sed -E 's/--- PASS: ([^ ]*) \(([0-9.]+)s\)/\1 \2/' | sort -k1,1 -k2,2n | awk '{n[$1]++; v[$1,n[$1]]=$2} END{for (k in n) print "   " k " seconds: median " v[k,int((n[k]+1)/2)] ", longest " v[k,n[k]]}'
  grep -E -B2 -A12 'Error Trace|DATA RACE|^panic' <<< "$out" | head -60
}

without() { # words, sed expression, tests that must fail, tests that must pass
  local out bad
  sed -i "$2" "$W/src/$STORE/$F"
  [ "$(git -C "$W/src" diff --shortstat | wc -l)" = 1 ] || { echo "RESULT BAD nothing changed for: $1"; return; }
  build mutant "${RACE[@]}"
  out=$(run mutant -test.count=5 -test.timeout 10m -test.run "^$3\$"); bad=$(grep -c '^--- FAIL' <<< "$out")
  echo "RESULT $([ "$bad" = 5 ] && echo 'ok  ' || echo BAD) without $1: $3 failed $bad of 5 times"
  grep -E '_test.go:[0-9]+|Error:|expected|actual|Messages' <<< "$out" | sort | uniq -c | sort -rn | head -6
  out=$(run mutant -test.count=5 -test.timeout 10m -test.run "^$4\$"); bad=$(grep -c '^--- PASS' <<< "$out")
  echo "RESULT $([ "$bad" = 5 ] && echo 'ok  ' || echo BAD) without $1: $4 passed $bad of 5 times"
  git -C "$W/src" checkout -q -- .
}

load() { # number, tests: other tests of the package again and again
  while [ ! -e "$W/stop" ]; do run store-load -test.shuffle on -test.timeout 5m -test.run "$2" >> "$W/load-$1.txt"; done
}

tests() {
  git worktree add -q --detach "$W/src" "$NEW" || exit 1
  (cd "$W/src" && go vet ./$STORE) && echo "RESULT ok   go vet" || echo "RESULT BAD  go vet"
  build new "${RACE[@]}"; cp "$W/new.exe" "$W/store-load.exe"
  echo "built $(date -u +%T)"
  many "alone" new 20 "^($SLOW|$LONG)\$"
  load 1 'Test[A-F]' & load 2 'Test[G-R]' & load 3 'Test[S-V]' &
  sleep 20; many "next to three other test programs" new 30 "^($SLOW|$LONG)\$"; : > "$W/stop"
  if [ $WIN = 1 ]; then taskkill //F //IM store-load.exe > /dev/null 2>&1; else pkill store-load.exe; fi
  wait; echo "tests that ran next to it: $(cat "$W"/load-*.txt | grep -c '^--- ')"
  if [ $WIN = 0 ]; then
    without "the change" 's/if !b.pinned.Load() {/if false {/' $SLOW $LONG
    without "looking at when the reader began" 's/s.walBoundMiss(ep, "park_cap", s.walBoundOldestReader(now), pinned)/s.walBoundMiss(ep, "park_cap", s.walBoundOldestReader(now), pinned || s.walBoundOldestReader(now) != "")/' $SLOW $LONG
    without "slowing writers behind a reader" 's/if !b.pinned.Load() {/if true {/' $LONG $SLOW
  fi
  out=$(run new -test.timeout 30m -test.run 'WAL|Reclaim|FirstLoad|Checkpoint'); rc=$?
  echo "RESULT $([ $rc = 0 ] && echo 'ok  ' || echo BAD) all log tests: exit $rc, $(grep -c '^--- PASS' <<< "$out") passed, $(grep -c '^--- FAIL' <<< "$out") failed"
  grep -E -A10 '^ *--- FAIL|DATA RACE' <<< "$out" | head -60
}

measure() {
  local a c i n dev base
  cat > "$W/slow_disk_measure_test.go" <<'GO'
package store_sqlite

import (
	"context"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// Two writers add rows inside a generation's bulk window, as a build does, until the target is written.
func TestMeasureSlowDisk(t *testing.T) {
	mib, _ := strconv.ParseInt(os.Getenv("MEASURE_MIB"), 10, 64)
	if mib == 0 {
		t.Skip("only on request")
	}
	s, path := openWALReclaimStore(t)
	defer func() { _ = s.Close() }()
	s.writeMu.Lock()
	_, err := s.writerDB.Exec(`CREATE TABLE measure_rows (id INTEGER PRIMARY KEY, payload BLOB)`)
	s.writeMu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	if ok, err := s.BeginGenerationBulkLoad(77); err != nil || !ok {
		t.Fatal(ok, err)
	}
	const rows = 32000 // about 33 MiB in one commit
	var written, peak atomic.Int64
	var longest atomic.Int64
	started := time.Now()
	var wg sync.WaitGroup
	for range 2 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for written.Load() < mib<<20 {
				began := time.Now()
				s.writeMu.Lock()
				before := s.retirementLogBytes()
				tx, err := s.beginWriteContext(context.Background())
				if err == nil {
					_, err = tx.Exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < ?) INSERT INTO measure_rows(payload) SELECT randomblob(1000) FROM n`, rows)
					if err == nil {
						err = tx.Commit()
					}
				}
				after := s.retirementLogBytes()
				s.writeMu.Unlock()
				if err != nil {
					t.Error(err)
					return
				}
				if after > before {
					written.Add(after - before)
				} else {
					written.Add(after)
				}
				peak.Store(max(peak.Load(), walFileSize(path+"-wal")))
				longest.Store(max(longest.Load(), int64(time.Since(began))))
			}
		}()
	}
	wg.Wait()
	took := time.Since(started)
	st := s.WALReclaimStats()
	t.Logf("MEASURED seconds=%.0f written_mib=%d longest_write=%.1fs log_file_peak_mib=%d waits=%d resets=%d misses=%d", took.Seconds(), written.Load()>>20,
		time.Duration(longest.Load()).Seconds(), peak.Load()>>20, st.BoundParks, st.BoundResets, st.BoundMisses)
	if err := s.EndGenerationBulkLoadFor(77); err != nil {
		t.Fatal(err)
	}
}
GO
  for a in "before $OLD" "after $NEW" "released $RELEASED"; do
    set -- $a
    git worktree add -q --detach "$W/$1" "$2" || exit 1
    cp "$W/slow_disk_measure_test.go" "$W/$1/$STORE/"
    (cd "$W/$1/$STORE" && go test -c -o "$W/$1.exe" .) || { echo "RESULT BAD build $1"; exit 1; }
    echo "built $1 $(date -u +%T)"
  done
  df -h "$W" | tail -1; dev=$(findmnt -no SOURCE -T "$W"); base=/dev/$(lsblk -no PKNAME "$dev" | head -1); [ -b "$base" ] || base=$dev
  lsblk -o NAME,SIZE,TYPE,MOUNTPOINT | head; echo "disk $dev on $base"
  for LIMIT in 70 400; do
    slow() { sudo systemd-run --quiet --scope --uid="$(id -u)" --gid="$(id -g)" -p IOWriteBandwidthMax="$base ${LIMIT}M" -p IOReadBandwidthMax="$base ${LIMIT}M" -- env "PATH=$PATH" "HOME=$HOME" "$@"; }
    slow dd if=/dev/zero of="$W/tmp/probe" bs=1M count=600 conv=fdatasync 2>&1 | tail -1; rm -f "$W/tmp/probe"
    order="before after released released after before"; [ $LIMIT = 400 ] && order="before after after before"
    for a in $order; do
      out=$(cd "$W/$a/$STORE" && slow env MEASURE_MIB=5120 TMPDIR="$W/tmp" "$W/$a.exe" -test.v -test.timeout 20m -test.run '^TestMeasureSlowDisk$' 2>&1)
      echo "RESULT limit ${LIMIT} MB/s | $a | $(grep -oE 'MEASURED .*' <<< "$out" || echo 'BAD no result')"
      echo "   slowed after a miss: $(grep -c 'wal bound missed.*paced=true' <<< "$out"), not slowed: $(grep -c 'wal bound missed.*paced=false' <<< "$out"), given up: $(grep -c 'wal reclaim abandoned' <<< "$out")"
      grep -E 'wal bound missed' <<< "$out" | sed -E 's/.*(cause=.*)/      \1/' | head -4
      grep -E -A6 '^panic|--- FAIL' <<< "$out" | head -12
      rm -rf "${W:?}"/tmp/*; date -u +%T
    done
  done
}

if [ $WIN = 1 ] || [ "$PART" = 1 ]; then tests; else measure; fi
date -u +%T
exit 0
