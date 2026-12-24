#!/bin/bash
# One test of the indexer about contracts failed. Which one, and does it also fail without the change?
# All these tests twice with the change and twice without it, in turns, then every test that failed 15 times each way.
# The whole output of every failed run of a test is at the end of the log, uncut, each in its own section.
# The version with the change is the commit below this branch's own one, the version without it is three commits below that.
set -uo pipefail
step() { echo "== $(date '+%T') $*"; }
step "the machine"; nproc; free -m | sed -n 1,2p; go version
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
NEW=$(git rev-parse 'HEAD^'); BASE=$(git rev-parse 'HEAD^~3'); W=$(mktemp -d)
echo "with the change: $NEW, without it: $BASE"; git log --format='  %h %s' "$BASE..$NEW"
git worktree add -q --detach $W/with "$NEW" && git worktree add -q --detach $W/without "$BASE" || { echo "RESULT: FAIL, no copies"; exit 1; }
cat > $W/read.py <<'P'
import sys, json, collections, pathlib
src, name, names, keep = sys.argv[1:]
now, end = collections.defaultdict(list), {}
for l in open(src, errors='replace'):
    try:
        e = json.loads(l)
    except ValueError:
        print('   ', l[:300].rstrip())
        continue
    t = e.get('Test')
    if not t:
        if e['Action'] == 'output' and ('panic' in e['Output'] or 'timed out' in e['Output']):
            print('   ', e['Output'].rstrip())
        continue
    top = t.split('/')[0]   # the cases of a test belong to its section
    if e['Action'] == 'run' and t == top:
        now[top] = []
    if e['Action'] == 'output':
        now[top].append(e['Output'])
    if e['Action'] in ('pass', 'fail', 'skip'):
        end.setdefault(t, []).append(e['Action'])
        if t == top and e['Action'] == 'fail':
            f = pathlib.Path(keep) / f'{len(list(pathlib.Path(keep).iterdir())):03d}'
            f.write_text(f'################ {t} | {name} | run {len(end[t])}\n' + ''.join(now[top]))
tops = [t for t in end if '/' not in t]
bad = sorted(t for t in end if 'fail' in end[t])
print('RESULT', name + ':', sum(end[t].count('pass') for t in tops), 'passed,', sum(end[t].count('fail') for t in tops), 'failed', ', '.join(f'{t} ({end[t].count("fail")} of {len(end[t])})' for t in bad), flush=True)
open(names, 'a').write(''.join(t.split('/')[0] + '\n' for t in bad))
P
touch $W/names; mkdir $W/keep
run() { # with or without, the name of the line, then the arguments
  local tree=$1 n=$2; shift 2
  (cd $W/$tree && go test -json -trimpath -timeout 40m ./internal/indexer "$@") > $W/out.json 2>$W/err.txt; tail -5 $W/err.txt
  python3 $W/read.py $W/out.json "$n" $W/names $W/keep
}
for i in 1 2; do for A in with without; do step "all tests about contracts, $A the change, $i"; run $A "all, $A the change, $i" -count=1 -run 'Contract|Fixture'; done; done
sort -u $W/names > $W/again
[ -s $W/again ] || echo "RESULT nothing failed, so there is nothing to repeat"
while read -r t; do
  for A in with without; do step "$t, $A the change"; run $A "$t, $A the change" -count=15 -run "^$t$" < /dev/null; done
done < $W/again
step "the whole output of every failed run"
for f in $W/keep/*; do [ -e "$f" ] && { echo; cat "$f"; }; done
step end
