#!/usr/bin/env bash
# A file summary reads the edges of a file's symbols. "ours" is main merged with pull request 2802 and two more commits; the first
# gives those edges a fixed order in Go and names the indexes of the read.
# Its tests pass, and each fails without what it guards: the order test without the sorting and on the file as it was, the plan test
# with the order in the statement instead (commit 0412b53dc), where SQLite picks the index. Then vet and lint.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
ours=8104d0a26f030d948ad10c01ceb500253d854136
head=6544ab72dcae368955387df61ddefd15f116f691
line=0412b53dc7a8ba4d2e419cdab56d5e1dc7365419
for c in $ours $head $line; do git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }; done
work=${RUNNER_TEMP:-/tmp}/order
mkdir -p "$work"
store=internal/graph/store_sqlite file=internal/graph/store_sqlite/file_editing_context_context.go
order=TestEditingContextEdgesKeepTheirOrder plan=TestEditingContextFindsItsEdgesByNode
bad=0
git checkout -q --detach "$ours" || exit 1
run() { go test -count=1 -v -run "$1" ./$store > "$work/out.txt" 2>&1; }
why() { grep -E '^ *--- FAIL|^panic|\.go:[0-9]+:[0-9]+: ' "$work/out.txt" | head; grep -m4 -A16 -E 'Error Trace:|Error:' "$work/out.txt" | cut -c1-900 | head -60; }
if run "^($order|$plan|TestSave.*|TestMeasured.*|TestKeyListReads.*|TestHotspot.*|TestEditingContext.*|TestFileEditingContext.*)\$" && grep -q "^--- PASS: $order" "$work/out.txt" && grep -q "^--- PASS: $plan" "$work/out.txt"; then
	echo "RESULT ok   the new tests pass, $(grep -c '^--- PASS' "$work/out.txt") in all"
else echo 'RESULT BAD  the new tests fail'; why; bad=1; fi
fails() { # <test> <what was changed>
	git diff --quiet && { echo "RESULT BAD  nothing was changed for: $2"; bad=1; }
	if run "^$1\$"; then echo "RESULT BAD  $1 passes $2"; bad=1
	elif grep -q "^--- FAIL: $1" "$work/out.txt"; then echo "RESULT ok   $1 fails $2"; grep -m2 -A6 -E 'Error:|Messages:' "$work/out.txt" | cut -c1-500 | head -16
	else echo "RESULT BAD  $1 does not build $2"; head -20 "$work/out.txt"; bad=1; fi
	git checkout -q -- $store
}
sed -i 's/slices\.SortFunc(rows, order)/_ = order/; /^\t"slices"$/d' $file; fails $order 'without the sorting'
git show "$head:$file" > $file; fails $order 'on the file as it was'
git show "$line:$file" > $file; fails $plan 'with the order in the statement'
go vet ./$store && echo 'RESULT ok   vet' || { echo 'RESULT BAD  vet'; bad=1; }
go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./$store/... > "$work/lint.txt" 2>&1 && echo 'RESULT ok   lint' || { echo 'RESULT BAD  lint'; tail -30 "$work/lint.txt"; bad=1; }
[ $bad = 0 ] && echo 'RESULT ok'
exit $bad
