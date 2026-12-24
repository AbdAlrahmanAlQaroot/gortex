#!/bin/bash
# Background writers are slowed when a reader keeps the log from being reset. Are they left alone when only the disk is slow?
# Here the other side with the real limits: one read transaction stays open for three minutes. How fast does the log grow?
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

cat > "$W/slow_disk_measure_test.go" <<'GO'
package store_sqlite

import (
	"context"
	"database/sql"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// Two writers add rows inside a generation's bulk window, as a build does, while one read transaction stays open.
func TestMeasureLongReader(t *testing.T) {
	seconds, _ := strconv.ParseInt(os.Getenv("MEASURE_SECONDS"), 10, 64)
	if seconds == 0 {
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
	reader, err := s.db.BeginTx(context.Background(), &sql.TxOptions{ReadOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	var n int
	if err := reader.QueryRow(`SELECT count(*) FROM sqlite_master`).Scan(&n); err != nil {
		t.Fatal(err)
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
			for time.Since(started) < time.Duration(seconds)*time.Second && s.retirementLogBytes() < 6<<30 { // room on the disk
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
	sizes := make(chan string)
	go func() {
		out := ""
		for i := int64(1); i*10 <= seconds; i++ {
			time.Sleep(time.Until(started.Add(time.Duration(i) * 10 * time.Second)))
			out += " " + strconv.FormatInt(s.retirementLogBytes()>>20, 10)
		}
		sizes <- out
	}()
	t.Logf("SIZES log in MiB every 10 s:%s", <-sizes)
	wg.Wait()
	took := time.Since(started)
	st := s.WALReclaimStats()
	t.Logf("MEASURED seconds=%.0f written_mib=%d longest_write=%.1fs log_file_peak_mib=%d waits=%d resets=%d misses=%d", took.Seconds(), written.Load()>>20,
		time.Duration(longest.Load()).Seconds(), peak.Load()>>20, st.BoundParks, st.BoundResets, st.BoundMisses)
	_ = reader.Rollback()
	ended := time.Now()
	for s.retirementLogBytes() >= 256<<20 && time.Since(ended) < 2*time.Minute {
		time.Sleep(100 * time.Millisecond)
	}
	t.Logf("AFTER the reader ended: log %d MiB after %.0f s", s.retirementLogBytes()>>20, time.Since(ended).Seconds())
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
df -h "$W" | tail -1
for a in before after released after; do
  out=$(cd "$W/$a/$STORE" && env MEASURE_SECONDS=180 TMPDIR="$W/tmp" "$W/$a.exe" -test.v -test.timeout 15m -test.run '^TestMeasureLongReader$' 2>&1)
  for k in SIZES MEASURED AFTER; do echo "RESULT $a | $(grep -oE "$k .*" <<< "$out" || echo "BAD no $k")"; done
  echo "   slowed after a miss: $(grep -c 'wal bound missed.*paced=true' <<< "$out"), not slowed: $(grep -c 'wal bound missed.*paced=false' <<< "$out")"
  grep -E 'wal bound missed' <<< "$out" | sed -E 's/.*(cause=.*)/      \1/' | head -8
  grep -E -A6 '^panic|--- FAIL' <<< "$out" | head -12
  rm -rf "${W:?}"/tmp/*; date -u +%T
done
exit 0
