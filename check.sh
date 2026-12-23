#!/bin/bash
# The second half of the check of 744851271: the related tests with the race detector, and one of them with the old way of
# cutting a batch. The timing is known from the first run (51443258297); its last benchmark was too large for these machines.
set -uo pipefail
pkg=internal/graph/store_sqlite; bad=0
race=(-race "-gcflags=modernc.org/sqlite/lib=-race=false" "-gcflags=modernc.org/libc/...=-race=false")
go vet ./$pkg/ ./internal/graph/... || { echo "RESULT BAD go vet"; bad=1; }
go test "${race[@]}" -json -timeout 30m -run 'Reindex|Rebind|Dataflow' ./$pkg ./internal/graph ./internal/graph/storetest > t.json; rc=$?
python3 - <<'PY'
import json, collections
c = collections.Counter()
for x in open('t.json'):
    try:
        e = json.loads(x)
    except ValueError:
        continue
    if e.get('Test') and e['Action'] in ('pass', 'fail', 'skip'):
        c[e['Action']] += 1
        if e['Action'] == 'fail':
            print('failed', e['Package'].split('/')[-1], e['Test'])
print('RESULT related tests with the race detector', dict(c))
PY
[ $rc = 0 ] || { bad=1; echo "RESULT BAD related tests, exit $rc"; grep -h '"Action":"output"' t.json | tail -40 | cut -c1-300; }
sed -i 's/size >= chunkSize \&\& reach < i/size >= chunkSize/' $pkg/reindex_set.go
git diff --quiet -- $pkg/reindex_set.go && { echo "RESULT BAD the line to change was not found"; bad=1; }
go test -count=1 -timeout 10m -run 'TestReindexSetFreeFirst' ./$pkg > cut.txt 2>&1; rc=$?
if [ $rc != 0 ] && grep -q -- '--- FAIL' cut.txt; then echo "RESULT ok   with the old way of cutting the test fails: $(grep -c -- '--- FAIL' cut.txt)"; else echo "RESULT BAD the test passes with the old way of cutting (exit $rc)"; tail -20 cut.txt; bad=1; fi
echo "RESULT $([ $bad = 0 ] && echo 'all good' || echo BAD)"; exit $bad
