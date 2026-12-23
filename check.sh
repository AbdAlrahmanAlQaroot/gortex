#!/usr/bin/env bash
# Runs one test many times on two versions of the code, in turns on the same
# machine, and counts how often it fails.
#   old = the version before the change, new = the version with it
# Several copies run side by side, as the test job does with its batches.
set -euo pipefail

old=1986bbc427107ec18191b23eee754ba4cd82dbea
test=TestSharedFileOwnReceiptsReachExactRelationsAtFourEditsPerSecond

main() {
  local new copies out end round=0 version
  new=$(git rev-parse HEAD^)
  # Part 1 keeps one copy per processor busy, part 2 twice as many.
  copies=$((4 * ${PART:-1}))
  out=$(mktemp -d)
  nproc; free -m | sed -n 1,2p
  for version in new old; do
    echo "== build $version ${!version}"
    git checkout -q --detach "${!version}"
    go test -c -o "$out/$version.test" -tags=gortex_mcp_sharded,gortex_mcp_shard1 \
      -race -gcflags=modernc.org/sqlite/lib=-race=false '-gcflags=modernc.org/libc/...=-race=false' \
      -cover -covermode=atomic ./internal/mcp
    date -u +%T
  done
  cd internal/mcp
  end=$((SECONDS + ${RUN_MINUTES:-30} * 60))
  # Complete blocks only (old new new old), so both versions get the same
  # number of runs under the same conditions.
  while [ $SECONDS -lt $end ]; do
    for version in old new new old; do
      round=$((round + 1))
      side_by_side "$out" "$version" "$round" "$copies"
    done
  done
  date -u +%T
  report "$out" "$copies"
}

# the test once in each of the copies
side_by_side() {
  local out=$1 version=$2 round=$3 copies=$4 copy dir log
  for copy in $(seq "$copies"); do
    dir=$out/w$copy; log=$out/$version-$round-$copy.log
    mkdir -p "$dir/h" "$dir/t"
    (
      code=0
      HOME=$dir/h TMPDIR=$dir/t XDG_CONFIG_HOME=$dir/h/.config XDG_CACHE_HOME=$dir/h/.cache \
        XDG_DATA_HOME=$dir/h/.local/share XDG_STATE_HOME=$dir/h/.local/state \
        timeout -k 10 180 "$out/$version.test" -test.run "^$test\$" -test.v -test.paniconexit0 -test.timeout=150s \
        -test.coverprofile="$dir/cover.out" > "$log" 2>&1 || code=$?
      echo "exit code $code load $(cut -d' ' -f1 /proc/loadavg)" >> "$log"
    ) &
  done
  wait
}

report() {
  python3 - "$1" "$2" <<'PY'
import collections, datetime, glob, json, os, re, statistics, sys
out, copies = sys.argv[1], sys.argv[2]
reference = 'reference own receipt first replies: '

def pct(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(p * len(values)))] if values else float('nan')

def seconds(stamp):
    stamp = re.sub(r'\.(\d+)', lambda m: '.' + (m.group(1) + '000000')[:6], stamp.replace('Z', '+00:00'))
    return datetime.datetime.fromisoformat(stamp).timestamp()

def first_refusal(row):
    reply = (row.get('first_responses') or {}).get('get_callers') or {}
    trace = (reply.get('_meta') or {}).get('gortex_projection_predicate') or {}
    return trace['first_refusal'] if isinstance(trace.get('first_refusal'), dict) else {}

failures = []
for version in ('old', 'new'):
    runs = failed = reads = restarted = 0
    reasons, waits, slow, loads, took = collections.Counter(), [], [], [], []
    for path in sorted(glob.glob(f'{out}/{version}-*-*.log'), key=os.path.getmtime):
        text = open(path, encoding='utf-8', errors='replace').read()
        code, load = re.findall(r'^exit code (\d+) load ([0-9.]+)$', text, re.M)[-1]
        runs += 1
        loads.append(float(load))
        took += [float(s) for s in re.findall(r'--- (?:PASS|FAIL): \S+ \(([0-9.]+)s\)', text)]
        refused = []
        for line in text.splitlines():
            if reference not in line:
                continue
            row = json.loads(line.split(reference, 1)[1])
            if row['population'] != 'loaded':
                continue
            reads += 1
            first = first_refusal(row)
            if row['error'] == '<nil>':
                ms = 1000 * (seconds(row['readbacks_finished_at']) - seconds(row['relations_at']))
                waits.append(ms)
                if first:
                    restarted += 1
                    slow.append(ms)
                continue
            refused.append(line)
            why = re.sub(r'"(wait_deadline|requested_view)":"[^"]*",?', '', row['error'])
            why = re.sub(r'\d+', 'N', why)[:260]
            verdict = 'accepted by the test' if (row.get('caller_followup') or {}).get('verified') else 'NOT accepted'
            reasons[f"{verdict}; attempt {first.get('attempt')}, {first.get('site')}/{first.get('decision')}; {why}"] += 1
        if code != '0':
            failed += 1
            lines = [l for l in text.splitlines() if ' store_sqlite: ' not in l and 'reference own receipt' not in l]
            if version == 'old' and failed > 10:
                lines = [l for l in lines if 'failed own receipt: ' not in l]
            else:
                lines += refused
            failures.append((version, os.path.basename(path), '\n'.join(lines)))
    print(f'RESULT {version}: {runs} runs, {failed} failed; {reads} loaded reads, {sum(reasons.values())} refused, '
          f'{restarted} answered after a restart; {copies} copies side by side, '
          f'load {min(loads):.1f}/{statistics.median(loads):.1f}/{max(loads):.1f} (min/median/max), '
          f'{statistics.median(took or [0]):.1f} s per run')
    for name, values in (('all answered', waits), ('answered after a restart', slow)):
        print(f'FRESH RECEIPT TO BOTH ANSWERS {version}, {name} (ms): n={len(values)} median={pct(values, .5):.0f} '
              f'p90={pct(values, .9):.0f} p99={pct(values, .99):.0f} max={max(values, default=0):.0f}')
    for reason, count in reasons.most_common():
        print(f'  REFUSED {version} {count}x {reason}')
for version, name, text in failures:
    print(f'::group::FAILED {version} {name}')
    print(text)
    print('::endgroup::')
PY
}

main
exit
