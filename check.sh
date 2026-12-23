#!/bin/bash
# The tests of the test runner's limits and of the "CI result" rule, on the commit below this branch's own one.
set -uo pipefail
bad=0
out=$(gofmt -l internal/citest scripts/ci-result scripts/ci-test); [ -z "$out" ] || { echo "$out"; bad=1; }
go vet ./internal/citest ./scripts/ci-result ./scripts/ci-test || bad=1
go test -count=1 -json ./internal/citest ./scripts/ci-result > t.json; rc=$?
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
            print('failed', e['Test'])
print('RESULT tests', dict(c))
PY
[ $rc = 0 ] || { bad=1; tail -c 3000 t.json; }
echo "RESULT $([ $bad = 0 ] && echo 'all good' || echo BAD)"; exit $bad
