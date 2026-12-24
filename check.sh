#!/bin/bash
# A test for the idle release of checkouts notices when a checkout in use loses its build loop. The commit below this branch's own one.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
step "the machine"; nproc; free -m | sed -n 1,2p; go version
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
NEW=$(git rev-parse 'HEAD^'); W=$(mktemp -d); P=./internal/indexer; S=./internal/graph/store_sqlite
echo "with the change: $NEW"; git log --format='  %h %s' "$NEW~1..$NEW"
git worktree add -q --detach $W/new "$NEW" || { echo "RESULT: FAIL, no copy"; exit 1; }
cd $W/new
USE='TestLastUseGivesWayToABusyStore'
green() { # name, arguments
  local n=$1; shift
  if go test -trimpath "$@" > $W/out.txt 2>&1; then echo "RESULT $n: PASS, $(grep -c '^ *--- PASS' $W/out.txt) passed, $(grep -c '^ *--- SKIP' $W/out.txt) skipped"
  else echo "RESULT $n: FAIL"; grep -E '^ *--- FAIL|^FAIL|panic:' $W/out.txt | head -40; echo "---- the output around the failures"; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' $W/out.txt | cut -c1-600 | head -400; fi
}
red() { # name, the tests that must fail and no others, arguments
  local n=$1 want=$2; shift 2
  go test -trimpath "$@" > $W/out.txt 2>&1; local got; got=$(grep -oE '^ *--- FAIL: [^ ]+' $W/out.txt | sed 's/.*: //' | sort | tr '\n' ' ')
  want=$(echo $want | tr ' ' '\n' | sort | tr '\n' ' ')
  if [ "$got" = "$want" ]; then echo "RESULT $n: PASS, exactly the expected tests fail"; else echo "RESULT $n: FAIL"; echo "  expected: $want"; echo "  got:      $got"; tail -60 $W/out.txt | cut -c1-600; fi
  grep -E 'Error:|Messages:|_test.go:[0-9]+: ' $W/out.txt | cut -c1-260 | sort | uniq -c | head -14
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
step "vet"; go vet $P && echo "RESULT vet: PASS" || echo "RESULT vet: FAIL"
step "the changed test"; green "changed test" -v -count=1 -timeout 15m $P -run "^$USE\$"
step "the changed test ten times with the race detector"; green "changed test ten times, race" -race -v -count=10 -timeout 30m $P -run "^$USE\$"
I=internal/indexer/checkout_idle_release.go
step "a release that looks only at the record"
change $I 'used.After(in.LastUse)' 'false && used.After(in.LastUse)'
red "the release looks only at the record" "$USE" -v -count=1 -timeout 15m $P -run "^$USE\$"
git checkout -q -- .
step "the neighbouring tests"; green "neighbouring tests" -v -count=1 -timeout 30m $P -run 'Idle|Park|LastUse|CheckoutUse'
step end
