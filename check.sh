#!/bin/bash
# TestWALBulkPressureResetsDuringWriteStorm: how often it fails on each disk
# and with one or many runs per process, and how soon the log cleanup catches
# up with writes that keep coming when the attempt is repeated.
set -uo pipefail
STORE=internal/graph/store_sqlite
T=TestWALBulkPressureResetsDuringWriteStorm

on() { # disk, program, arguments: runs one test program with its temp folder there
  local d=$1 p=$2 t; shift 2
  t=${DIR[$d]}
  (cd "$W/src-$p/$STORE" && TMP=$t TEMP=$t TMPDIR=$t "$W/store-$p.exe" -test.v "$@")
}

storm() { # disk, program, how the log is reset, gap, limit, kind, arguments
  local d=$1 p=$2 how=$3 gap=$4 limit=$5 kind=$6; shift 6
  STORM_LABEL="version=$p disk=$d how=$how gap=$gap" STORM_RESET=$how STORM_GAP=$gap STORM_LIMIT=$limit STORM_KIND=$kind \
    on "$d" "$p" -test.timeout 30m "$@" 2>&1
}

loops() { # disk: the daemon's own loop and waiting times
  local d=$1
  storm "$d" main in_place 10ms 240s loop -test.count=4 -test.run '^TestStormLoop$'
  storm "$d" main in_place 10ms 120s last_resort -test.count=3 -test.run '^TestStormLoop$'
  storm "$d" main in_place 0s 120s last_resort -test.count=2 -test.run '^TestStormLoop$'
  storm "$d" main in_place 10ms 60s background -test.count=3 -test.run '^TestStormLoop$'
  storm "$d" main in_place 0s 60s background -test.count=2 -test.run '^TestStormLoop$'
}

main() {
  local new p d i ok bad how
  W=$RUNNER_TEMP/w; mkdir -p "$W/tmp"
  new=$(git rev-parse HEAD^)
  declare -gA DIR
  if [ "${OS:-}" = Windows_NT ]; then
    mkdir -p "$(cygpath -u "$USERPROFILE")/AppData/Local/Temp/storm"
    DIR[C]=$(cygpath -w "$(cygpath -u "$USERPROFILE")/AppData/Local/Temp/storm"); DIR[D]=$(cygpath -w "$W/tmp")
    DISKS="C D"; PY=python
    echo "without a setting the temp folder is TMP=${TMP:-} TEMP=${TEMP:-}, the runner's own is $RUNNER_TEMP"
  else
    DIR[runner]=$W/tmp; DISKS=runner; PY=python3
  fi
  git worktree add -q --detach "$W/src-main" "$new" && git worktree add -q --detach "$W/src-v0.64.14" v0.64.14 || exit 1
  for p in main v0.64.14; do
    cp "$W/storm_test.go" "$W/src-$p/$STORE/write_storm_catch_up_test.go"
    (cd "$W/src-$p" && go test -c -o "$W/store-$p.exe" ./$STORE) || { echo "RESULT BAD build $p"; exit 1; }
    echo "built $p $(date -u +%T)"
  done

  echo "== the test as it is, main"
  for how in one_process own_process; do
    for d in $DISKS; do
      : > "$W/log"
      if [ $how = one_process ]; then
        on "$d" main -test.count=60 -test.timeout 15m -test.run "^$T\$" > "$W/log" 2>&1
      else
        for i in $(seq 60); do on "$d" main -test.count=1 -test.timeout 2m -test.run "^$T\$" >> "$W/log" 2>&1; done
      fi
      ok=$(grep -c '^--- PASS' "$W/log"); bad=$(grep -c '^--- FAIL' "$W/log")
      echo "RESULT as it is | disk $d | $how | $ok passed, $bad failed"
      grep -E 'Messages|no pressure reset|panic' "$W/log" | sort | uniq -c | sort -rn | head -4
    done
  done

  echo "== repeated attempts"
  : > "$W/all"
  for d in $DISKS; do storm "$d" main truncate 10ms 1s disk -test.count=1 -test.run '^TestStormDisk$' >> "$W/all"; done
  for how in "main in_place" "main truncate" "v0.64.14 in_place"; do
    for d in $DISKS; do
      set -- $how
      storm "$d" "$1" "$2" 10ms 20s attempts -test.count=15 -test.run '^TestStormAttempts$' >> "$W/all"
      storm "$d" "$1" "$2" 0s 10s attempts -test.count=4 -test.run '^TestStormAttempts$' >> "$W/all"
    done
  done
  echo "attempts done $(date -u +%T)"

  echo "== the daemon's own loop"
  for d in $DISKS; do loops "$d" > "$W/loops-$d" & done
  wait
  cat "$W"/loops-* >> "$W/all"
  echo "loops done $(date -u +%T)"

  echo "== summary"
  $PY "$W/evaluate.py" "$W/all"
  echo "== failed runs"
  grep -aE '^--- FAIL|panic|Error:|_test.go:[0-9]+:' "$W/all" | sort | uniq -c | sort -rn | head -20
  echo "== every run"
  grep -a 'STORM kind=' "$W/all" | cut -c1-420
  echo "== what the loop wrote"
  for d in $DISKS; do echo "-- disk $d"; grep -aE 'wal reclaim|wal bound|STORM kind' "$W/loops-$d" | cut -c1-330 | head -150; done
}

mkdir -p "$RUNNER_TEMP/w"
cat > "$RUNNER_TEMP/w/storm_test.go" <<'GO_END'
package store_sqlite

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

// Measures how a log cleanup catches up with writes that keep coming. The state
// is that of TestWALBulkPressureResetsDuringWriteStorm: a bulk window is open
// and an edit holds the build lane. One line per run, evaluated by the script.

func stormShare(took []time.Duration, share float64) time.Duration {
	if len(took) == 0 {
		return 0
	}
	sorted := append([]time.Duration(nil), took...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i] < sorted[j] })
	return sorted[int(share*float64(len(sorted)-1))]
}

func stormMS(d time.Duration) string { return fmt.Sprintf("%.1f", float64(d.Microseconds())/1000) }

func stormMiB(n int64) string { return fmt.Sprintf("%.1f", float64(n)/(1<<20)) }

// stormWriter commits 16 KiB at a time with a gap in between, or without one.
type stormWriter struct {
	stop, done       chan struct{}
	commits, largest atomic.Int64
	longest          atomic.Int64
	began            time.Time
	err              error
}

func startStormWriter(s *Store, gap time.Duration) *stormWriter {
	w := &stormWriter{stop: make(chan struct{}), done: make(chan struct{}), began: time.Now()}
	payloads := [2]string{strings.Repeat("a", 16<<10), strings.Repeat("b", 16<<10)}
	path := s.dbPath + "-wal"
	go func() {
		defer close(w.done)
		var tick <-chan time.Time
		if gap > 0 {
			ticker := time.NewTicker(gap)
			defer ticker.Stop()
			tick = ticker.C
		}
		for {
			if tick != nil {
				select {
				case <-w.stop:
					return
				case <-tick:
				}
			}
			select {
			case <-w.stop:
				return
			default:
			}
			started := time.Now()
			if w.err = f2WritePayload(context.Background(), s, payloads[w.commits.Load()%2]); w.err != nil {
				return
			}
			w.longest.Store(max(w.longest.Load(), int64(time.Since(started))))
			w.largest.Store(max(w.largest.Load(), s.walReclaimPolicyBytes(path)))
			w.commits.Add(1)
		}
	}()
	return w
}

func (w *stormWriter) finish(t *testing.T) {
	t.Helper()
	close(w.stop)
	<-w.done
	require.NoError(t, w.err)
}

func stormSettings(t *testing.T) (label string, gap time.Duration) {
	t.Helper()
	label = os.Getenv("STORM_LABEL")
	if label == "" {
		t.Skip("measurement only")
	}
	gap, err := time.ParseDuration(os.Getenv("STORM_GAP"))
	require.NoError(t, err)
	if os.Getenv("STORM_RESET") == "in_place" {
		// What the daemon does with a log over 512 MiB.
		previous := walShrinkInPlaceBytes
		walShrinkInPlaceBytes = 1
		t.Cleanup(func() { walShrinkInPlaceBytes = previous })
	}
	return label, gap
}

func TestStormDisk(t *testing.T) {
	label, _ := stormSettings(t)
	dir := t.TempDir()
	f, err := os.Create(filepath.Join(dir, "probe"))
	require.NoError(t, err)
	defer func() { require.NoError(t, f.Close()) }()
	block := make([]byte, 16<<10)
	var took []time.Duration
	for i := range 200 {
		_, err := f.WriteAt(block, int64(i%64)*int64(len(block)))
		require.NoError(t, err)
		started := time.Now()
		require.NoError(t, f.Sync())
		took = append(took, time.Since(started))
	}
	fmt.Printf("STORM kind=disk %s dir=%s sync_median=%s sync_p90=%s sync_longest=%s\n",
		label, strings.ReplaceAll(dir, " ", "_"), stormMS(stormShare(took, 0.5)), stormMS(stormShare(took, 0.9)), stormMS(stormShare(took, 1)))
}

// One attempt after the other with a short wait, and next to it the time that
// the daemon's loop would have needed for them: it looks every five seconds,
// waits longer after an attempt without progress, and waits 30 seconds after an
// attempt that used up its turn with the writer.
func TestStormAttempts(t *testing.T) {
	label, gap := stormSettings(t)
	limit, err := time.ParseDuration(os.Getenv("STORM_LIMIT"))
	require.NoError(t, err)
	s, ckpt, cfg := busyBulkPressureFixture(t)
	cfg.ceilingBytes += 128 << 10
	cfg.hardCapBytes = 64 << 30 // the last resort is measured on its own
	path := s.dbPath + "-wal"
	for i := 0; s.walReclaimPolicyBytes(path) < cfg.ceilingBytes; i++ {
		require.Less(t, i, 64)
		require.NoError(t, f2WritePayload(t.Context(), s, strings.Repeat("c", 16<<10)))
	}
	var mu sync.Mutex
	var resetCalls []time.Duration
	walCheckpointResultObserver = func(mode string, _ time.Time, took time.Duration, _ walCheckpointResult, _ error) {
		if mode != "PASSIVE" {
			mu.Lock()
			resetCalls = append(resetCalls, took)
			mu.Unlock()
		}
	}
	defer func() { walCheckpointResultObserver = nil }()
	w := startStormWriter(s, gap)
	defer w.finish(t)

	schedule := newWALReclaimSchedule(walReclaimBackoffInitial, walReclaimPressureBackoffMax)
	start := time.Unix(1_000_000, 0)
	clock := start
	reasons := map[string]int{}
	var holds []time.Duration
	attempts, usedUp, held, reset, last := 0, 0, 0, false, time.Duration(0)
	for began := time.Now(); attempts < 300 && time.Since(began) < limit && w.largest.Load() < 1<<30; {
		s.walReclaim.cycle.lastLeaseOverride.Store(0)
		res := s.reclaimWALOnce(cfg, ckpt, path)
		attempts++
		if res.outcome == walReclaimReset {
			reset, last = true, res.writerSpent
			break
		}
		if res.writerHolds > 0 {
			held++
			holds = append(holds, res.writerSpent)
		}
		reason, _, _ := strings.Cut(res.reason, " ")
		reasons[res.outcome.String()+"/"+reason]++
		due := clock
		if s.walReclaim.cycle.lastLeaseOverride.Load() != 0 {
			usedUp++
			due = clock.Add(walReclaimLeaseOverrideSpacing)
		}
		schedule.observeProgress(clock, res.outcome, res.progressed)
		clock = clock.Add(walReclaimPollInterval)
		for !schedule.ready(clock) || clock.Before(due) {
			clock = clock.Add(walReclaimPollInterval)
		}
		time.Sleep(20 * time.Millisecond)
	}
	var names []string
	for name, n := range reasons {
		names = append(names, fmt.Sprintf("%s:%d", name, n))
	}
	sort.Strings(names)
	mu.Lock()
	defer mu.Unlock()
	fmt.Printf("STORM kind=attempts %s reset=%t attempts=%d daemon_s=%.0f used_up=%d others_held=%d hold_of_reset_ms=%s hold_of_others_ms=%s reset_calls=%d reset_call_ms=%s longest_write_ms=%s write_every_ms=%s largest_mib=%s reasons=%s\n",
		label, reset, attempts, clock.Sub(start).Seconds(), usedUp, held, stormMS(last), stormMS(stormShare(holds, 0.5)),
		len(resetCalls), stormMS(stormShare(resetCalls, 0.5)),
		stormMS(time.Duration(w.longest.Load())), stormMS(time.Since(w.began)/time.Duration(max(w.commits.Load(), 1))),
		stormMiB(w.largest.Load()), strings.Join(names, ","))
}

// The daemon's own loop with its own waiting times, until the first reset. The
// limits are the daemon's, divided by 64: cleanup from 4 MiB, background
// writers wait from 16 MiB, ceiling 32 MiB.
func TestStormLoop(t *testing.T) {
	label, gap := stormSettings(t)
	kind := os.Getenv("STORM_KIND") // loop, last_resort or background
	limit, err := time.ParseDuration(os.Getenv("STORM_LIMIT"))
	require.NoError(t, err)
	s, _, _ := busyBulkPressureFixture(t)
	path := s.dbPath + "-wal"
	cfg := walReclaimConfig{
		thresholdBytes: 4 << 20, ceilingBytes: 32 << 20, hardCapBytes: 64 << 30,
		readerWait: defaultWALReclaimReaderWait, drainDeadline: defaultWALReclaimDrainDeadline,
		truncateBudget: walReclaimTruncateBudget,
	}
	if kind == "last_resort" {
		cfg.hardCapBytes = 48 << 20
	}
	s.stopCheckpointLoop()
	stop, done, wake := make(chan struct{}), make(chan struct{}), make(chan struct{}, 1)
	s.stopCheckpoint = stop
	s.walReclaimWake.Store(&wake)
	s.walReclaim.cycle.loopThreshold.Store(cfg.thresholdBytes)
	if kind == "background" {
		// No edit holds the lane: background writers have to wait for the
		// cleanup once the log is over their limit.
		s.SetBuildLaneBusy(func() bool { return false })
		s.installWALBound(cfg)
	} else {
		for s.walReclaimPolicyBytes(path) < cfg.ceilingBytes {
			require.NoError(t, f2WritePayload(t.Context(), s, strings.Repeat("c", 1<<20)))
		}
	}
	w := startStormWriter(s, gap)
	began := time.Now()
	go s.runWALReclaimLoop(cfg, path, walReclaimPollInterval, done)
	for time.Since(began) < limit && s.WALReclaimStats().Resets == 0 {
		time.Sleep(5 * time.Millisecond)
	}
	took, st := time.Since(began), s.WALReclaimStats()
	close(stop)
	s.uninstallWALBound()
	<-done
	s.walReclaimWake.Store(nil)
	w.finish(t)
	fmt.Printf("STORM kind=%s %s reset=%t seconds=%.1f attempts=%d refused=%d last_resort=%d waits=%d misses=%d longest_hold_ms=%s longest_write_ms=%s write_every_ms=%s largest_mib=%s last=%s/%s\n",
		kind, label, st.Resets > 0, took.Seconds(), st.Attempts, st.Skips, st.LastResortRuns, st.BoundParks, st.BoundMisses,
		stormMS(st.WriterHoldMax), stormMS(time.Duration(w.longest.Load())), stormMS(time.Since(w.began)/time.Duration(max(w.commits.Load(), 1))),
		stormMiB(w.largest.Load()), st.LastOutcome, strings.ReplaceAll(st.LastReason, " ", "_"))
}
GO_END
cat > "$RUNNER_TEMP/w/evaluate.py" <<'PY_END'
import sys
from collections import OrderedDict

def share(v, q):
    v = sorted(v)
    return v[int(q * (len(v) - 1))] if v else float('nan')

groups = OrderedDict()
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    at = line.find('STORM kind=')
    if at < 0:
        continue
    f = dict(x.split('=', 1) for x in line[at + 6:].split() if '=' in x)
    if f['kind'] == 'disk':
        print('DISK', f['version'], f['disk'], 'sync ms: median', f['sync_median'], 'p90', f['sync_p90'], 'longest', f['sync_longest'], f['dir'])
        continue
    key = (f['kind'], f['version'], 'disk ' + f['disk'], 'reset ' + f['how'], 'gap ' + f['gap'])
    groups.setdefault(key, []).append(f)

for key, runs in groups.items():
    num = lambda n, rs=runs: [float(r[n]) for r in rs if n in r]
    done = [r for r in runs if r['reset'] == 'true']
    print('RESULT ' + ' | '.join(key) + f' | {len(done)} of {len(runs)} runs reached the reset')
    if done:
        a = [float(r['attempts']) for r in done]
        print(f'   attempts until the reset: median {share(a, .5):.0f}, p90 {share(a, .9):.0f}, most {max(a):.0f}; at the first attempt {sum(x == 1 for x in a)}')
    field = 'daemon_s' if key[0] == 'attempts' else 'seconds'
    if done:
        a = [float(r[field]) for r in done]
        what = 'time the daemon needs for these attempts' if key[0] == 'attempts' else 'time until the reset'
        print(f'   {what}: median {share(a, .5):.0f} s, p90 {share(a, .9):.0f} s, longest {max(a):.0f} s')
    for r in runs:
        if r['reset'] != 'true':
            print(f"   without a reset: {r['attempts']} attempts, {r.get(field)} s, log {r['largest_mib']} MiB, {r.get('reasons') or r.get('last')}")
    a = num('largest_mib')
    print(f'   largest log MiB: median {share(a, .5):.1f}, largest {max(a):.1f}; one write every {share(num("write_every_ms"), .5):.1f} ms, longest single write {max(num("longest_write_ms")):.0f} ms')
    if key[0] == 'attempts':
        tried = sum(float(r['attempts']) for r in runs)
        print(f'   attempts in total {tried:.0f}, {len(done)} with a reset ({100 * len(done) / tried:.0f} %), {sum(num("used_up")):.0f} used up the turn (30 s wait)')
        print(f'   attempts without a reset that got the writer: {sum(num("others_held")):.0f}; reset calls to SQLite {sum(num("reset_calls")):.0f}, {share([float(r["reset_call_ms"]) for r in runs if r["reset_calls"] != "0"], .5):.1f} ms each (median)')
        if done:
            print(f'   writer held for: reset {share([float(r["hold_of_reset_ms"]) for r in done], .5):.1f} ms, other attempts {share(num("hold_of_others_ms"), .5):.1f} ms (medians)')
        reasons = {}
        for r in runs:
            for part in filter(None, r['reasons'].split(',')):
                n, c = part.rsplit(':', 1)
                reasons[n] = reasons.get(n, 0) + int(c)
        print('   why others ended:', ', '.join(f'{n} {c}' for n, c in sorted(reasons.items(), key=lambda x: -x[1])) or 'none')
    else:
        print(f'   waits of background writers {sum(num("waits")):.0f}, given up after 10 s {sum(num("misses")):.0f}, last resorts {sum(num("last_resort")):.0f}, longest hold {max(num("longest_hold_ms")):.0f} ms')
PY_END
main; exit
