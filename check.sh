#!/bin/bash
# Compares how fast large batches of moved links are written before and after the change, taking turns on
# the same machine. Then runs the related tests, and one of them with the old way of cutting a batch.
set -uo pipefail
before=746e96d19785d982e2910d4c55bfa7d06675ab7d
top=$PWD; work=${RUNNER_TEMP:-/tmp}/cuts; pkg=internal/graph/store_sqlite; mkdir -p "$work"
race=(-race "-gcflags=modernc.org/sqlite/lib=-race=false" "-gcflags=modernc.org/libc/...=-race=false")
go vet ./$pkg/ ./internal/graph/ || exit 1
git worktree add -q --detach "$work/old" "$before"
go test -c -o "$work/new.test" ./$pkg || exit 1
(cd "$work/old" && go test -c -o "$work/old.test" ./$pkg) || exit 1
echo "built"
one() { # version, benchmark, iterations
  local folder=$top; [ "$1" = old ] && folder=$work/old
  (cd "$folder/$pkg" && "$work/$1.test" -test.run '^$' -test.bench "$2" -test.benchtime "$3" -test.benchmem -test.timeout 30m 2>/dev/null) | grep '^Benchmark' | tee -a "$work/$1.txt"
}
for i in 1 2 3 4 5 6 7 8; do
  if [ $((i % 2)) = 1 ]; then a=old b=new; else a=new b=old; fi
  for v in $a $b; do echo "round $i $v"; one $v 'BenchmarkReindexEdgesResolvedConversions50K$' 3x; done
done
for i in 1 2 3 4; do
  if [ $((i % 2)) = 1 ]; then a=old b=new; else a=new b=old; fi
  for v in $a $b; do echo "seeded round $i $v"; one $v 'BenchmarkReindexEdgesResolvedConversionsSeeded1M$' 3x; done
done
python3 - "$work/old.txt" "$work/new.txt" <<'PY'
import sys, statistics, collections
def read(p):
    d = collections.defaultdict(list)
    for l in open(p):
        f = l.split()
        for v, unit in zip(f[2::2], f[3::2]): d[f[0].split('-')[0], unit].append(float(v))
    return d
o, n = read(sys.argv[1]), read(sys.argv[2])
for k in o:
    if n.get(k): a, b = statistics.median(o[k]), statistics.median(n[k]); print(f"{k[0]} {k[1]}: old {a:.4g} new {b:.4g} ratio {b/a if a else 0:.3f} old {sorted(o[k])} new {sorted(n[k])}")
PY
echo "tests with the race detector"
go test "${race[@]}" -timeout 25m -run 'Reindex|Rebind|Dataflow' ./$pkg ./internal/graph ./internal/graph/storetest; echo "related tests: exit $?"
sed -i 's/size >= chunkSize \&\& reach < i/size >= chunkSize/' $pkg/reindex_set.go && git diff --stat
go test -timeout 10m -run 'TestReindexSetFreeFirst' ./$pkg 2>&1 | grep -E '^\s*--- FAIL|^ok|^FAIL' ; echo "the line above has to say FAIL: the batch was cut at every 5000th entry"
