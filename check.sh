#!/usr/bin/env bash
# The tests of the file summary and of the reads by key: which one fails, with its error text, on three versions: main merged with
# pull request 2802, the same with the commit that orders the edges of a file summary, and that with the commit after it.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
without=bc3834e09a41135ab59ca2764b5162f67713e79e
ordered=75c686ded55d22fa82c110cbb2f5c618ddc31c04
newest=44c939c1ea88d235db979d26578a2c186fb046cf
store=internal/graph/store_sqlite
for v in without ordered newest; do
	c=${!v}; git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }
	git checkout -q --detach "$c" || exit 1
	out=${RUNNER_TEMP:-/tmp}/$v.txt
	go test -count=1 -v -run '^(TestSave.*|TestMeasured.*|TestKeyListReads.*|TestHotspot.*|TestEditingContext.*|TestFileEditingContext.*)$' ./$store > "$out" 2>&1
	echo "RESULT $v: $(grep -c '^--- PASS' "$out") pass, $(grep -c '^--- FAIL' "$out") fail"
	grep -E '^ *--- FAIL' "$out"
	grep -B1 -A24 -E 'Error Trace:' "$out" | cut -c1-900 | head -80
	grep -E '^ +[a-z_]+_test\.go:[0-9]+: ' "$out" | grep -v -E 'key_list_reads_stats_test' | cut -c1-600 | head -40
done
exit 0
