#!/usr/bin/env bash
# The calls into another repository after a save: the changed test 20 times
# with the race detector, its whole file once, gofmt, and vet of the package
# in both halves of its tests.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
work=$(mktemp -d)
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
file=internal/indexer/save_ambiguous_call_test.go
bad=0
result() { # name, code
	if [ "$2" = 0 ]; then echo "RESULT ok  $1"; else echo "RESULT BAD $1 (exit $2)"; bad=1; fi
}
echo "commit under test: $(git log -1 --format='%H %s' HEAD) ($(date +%T))"

unformatted=$(gofmt -l "$file"); echo "$unformatted"
[ -z "$unformatted" ]; result "gofmt" $?

go test -c "${flags[@]}" -vet=off -tags gortex_indexer_sharded,gortex_indexer_shard1 -o "$work/indexer.test" ./internal/indexer
code=$?; result "build with the race detector" $code
if [ $code = 0 ]; then
	cd internal/indexer || exit 2
	# 20 runs of the changed test: all have to pass, and all have to run.
	"$work/indexer.test" -test.v -test.count=20 -test.timeout 30m -test.run '^TestSaveKeepsCrossRepositoryCalls$' > "$work/twenty.txt" 2>&1
	code=$?
	passed=$(grep -c '^--- PASS: TestSaveKeepsCrossRepositoryCalls ' "$work/twenty.txt")
	echo "passed $passed of 20 runs; the parts:"
	grep -E '^ +--- (PASS|FAIL)' "$work/twenty.txt" | sed -E 's/ \([0-9.]+s\)//' | sort | uniq -c
	echo "what the imports and calls led to, over all runs:"
	grep -oE 'imports: .*|app/main\.go::Use -[a-z_]+-> .*' "$work/twenty.txt" | sort | uniq -c
	if [ $code != 0 ]; then
		grep -vE 'store_sqlite: ' "$work/twenty.txt" | grep -m1 -B60 -A25 -E 'Error Trace' | cut -c1-300
	fi
	[ $code = 0 ] && [ "$passed" = 20 ]; result "the changed test 20 times with the race detector" $?

	names=$(grep -oE '^func Test[A-Za-z0-9_]+' "$(basename "$file")" | sed 's/^func //' | paste -sd '|' -)
	wanted=$(tr '|' '\n' <<< "$names" | wc -l)
	"$work/indexer.test" -test.v -test.count=1 -test.timeout 20m -test.run "^($names)\$" > "$work/file.txt" 2>&1
	code=$?
	grep -E '^ *--- ' "$work/file.txt"
	passed=$(grep -c '^--- PASS: ' "$work/file.txt")
	[ $code = 0 ] || grep -vE 'store_sqlite: ' "$work/file.txt" | grep -B5 -A25 -E 'Error Trace|panic:|DATA RACE' | head -120 | cut -c1-300
	[ $code = 0 ] && [ "$passed" = "$wanted" ]; result "the whole file: $passed of $wanted tests" $?
	cd ../..
fi
for half in 1 2; do
	go vet -tags "gortex_indexer_sharded,gortex_indexer_shard$half" ./internal/indexer; result "vet of half $half" $?
done
echo "done ($(date +%T))"
[ $bad = 0 ] && echo "RESULT all as expected" || echo "RESULT not as expected"
exit $bad
