# Shared part of the check scripts; pasted into each one.
set -uo pipefail
bad=0
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
say() { echo "== $(date -u +%T) $*"; }
step() { local n=$1; shift; say "$n"; if "$@"; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi; }
names() { grep -hoE '^func (Test[A-Za-z0-9_]+)' "$@" 2>/dev/null | awk '{print $2}' | sort -u | grep -v '^TestMain$' | paste -sd'|' -; }
# tests <label> <package> <timeout> <run pattern> [flags...]
tests() {
  local n=$1 p=$2 t=$3 r=$4; shift 4
  say "$n"
  go test "${race[@]}" -count=1 "$@" -timeout "$t" -run "$r" -json "$p" > /tmp/out.json 2> /tmp/err.txt
  local rc=$?
  python3 - "$n" "$rc" <<'PY'
import json, sys
label, rc = sys.argv[1], sys.argv[2]
status, out = {}, {}
other = []
for line in open('/tmp/out.json', errors='replace'):
    try:
        e = json.loads(line)
    except ValueError:
        other.append(line.rstrip()); continue
    t = e.get('Test')
    if e.get('Action') == 'output':
        out.setdefault(t, []).append(e.get('Output', ''))
    elif t and e.get('Action') in ('pass', 'fail', 'skip'):
        status[t] = e['Action']
top = {t: s for t, s in status.items() if '/' not in t}
count = lambda s: sum(1 for v in top.values() if v == s)
print(f"{label}: exit {rc}, passed {count('pass')}, failed {count('fail')}, skipped {count('skip')}")
for t, s in sorted(status.items()):
    if s == 'fail':
        print(f"--- FAILED {t}")
        print(''.join(out.get(t, []))[-6000:])
started = set(out) - {None}
for t in sorted(started - set(status)):
    print(f"--- NO RESULT {t}")
    print(''.join(out.get(t, []))[-3000:])
if rc != '0':
    print(''.join(out.get(None, []))[-6000:])
    print('\n'.join(other)[-3000:])
    print(open('/tmp/err.txt', errors='replace').read()[-6000:])
PY
  if [ $rc = 0 ]; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi
}
finish() { say "result: $bad"; exit $bad; }
# TestWriterTurnOutlastsOneOfTheOverlappingReads with writers that pause: ten rounds next to its neighbours, two
# counter-proofs, and the whole store package once.
st=internal/graph/store_sqlite
file=$st/retirement_wal_wait_edits_test.go
one='^TestWriterTurnOutlastsOneOfTheOverlappingReads$/^read_fits$'
group="^($(names $st/store_purge*_test.go $st/purge_cancel*_test.go $st/repository_base_drain*_test.go $st/repository_untrack*_test.go $st/repo_work*_test.go $st/retirement*_test.go $st/payload_generation*_test.go $st/payload_retirement*_test.go))\$"
fmt() { local f; f=$(gofmt -d $file); echo "$f"; [ -z "$f" ]; }
# must_fail <label> <reason that has to appear> : five runs of read_fits, each of them has to fail
must_fail() {
  git diff | grep '^[+-]'
  [ -n "$(git diff --name-only)" ] || return 1
  local i bad=0
  go vet ./$st || bad=1
  for i in 1 2 3 4 5; do
    if go test "${race[@]}" -count=1 -timeout 10m -run "$one" -v ./$st > /tmp/must.txt 2>&1; then echo "run $i passed, it had to fail"; bad=1; fi
    grep -E 'reset=(true|false) writer=|^ *--- |build failed' /tmp/must.txt | cut -c1-260
    grep -q -- '--- FAIL: TestWriterTurnOutlastsOneOfTheOverlappingReads/read_fits' /tmp/must.txt || bad=1
  done
  git checkout -q -- $st
  return $bad
}
no_turn() { # one ordinary pressure attempt; its own turn is an hour away
  sed -i '0,/err := s\.reclaimWALWriterTurn(t\.Context(), db, res)/s//err := s.reclaimWALPressureReset(t.Context(), db, res)/' $file
  must_fail
}
open_gate() { # a turn that does not hold back new reads
  sed -i 's/case errors\.Is(err, errSQLiteCheckpointIncomplete) \&\& writer\.held \&\& s\.readGate != nil:/case errors.Is(err, errSQLiteCheckpointIncomplete) \&\& writer.held \&\& s.readGate == nil:/' $st/wal_reclaim_writer_turn.go
  must_fail
}
step "gofmt" fmt
step "vet store" go vet ./$st
for i in $(seq 10); do tests "group, round $i" ./$st 20m "$group"; done
step "read_fits fails without the writer turn" no_turn
step "read_fits fails when the turn does not hold back new reads" open_gate
tests "the whole store package" ./$st 60m '.'
finish
