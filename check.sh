#!/usr/bin/env bash
# A save in a worktree resolves only the files whose references it changed.
# The tested commit merges this fix with the one for a save that meets a
# running build.
#   part 1     the new tests: with this fix alone, with both, and without it
#   part 2     vet, the linter and the other packages that write such layers
#   part 3, 4  with both fixes, every test that builds the layer of a worktree
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g -fno-strict-aliasing}" CGO_CXXFLAGS="${CGO_CXXFLAGS:--O2 -g -fno-strict-aliasing}"
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
merge=$(git rev-parse HEAD^) fix=$(git rev-parse HEAD^^1) base=$(git rev-parse HEAD^^1^)
code=(internal/graph/delta_writer.go internal/graph/delta_writer_row_claims.go)
record=TestDeltaWriterReceiptLeavesOutRestatedRowsOfOtherFiles
worktree=TestWorktreeSaveResolvesOnlyFilesWithNewReferences
primary=TestSaveResolvesOnlyFilesWithNewReferences
part=${PART:-1}
tmp=$(mktemp -d)
bad=0
result() { # result <ok|BAD> <text> <log>
	echo "RESULT $1 $2"
	[ "$1" = ok ] && return
	bad=1
	grep -E '^ *--- FAIL|^panic:|DATA RACE|^FAIL' "$3" | head -n 40
	grep -E -B 60 -A 3 '^--- FAIL|^panic:|DATA RACE' "$3" | grep -vE '^=== |^ *--- (PASS|SKIP)' | cut -c1-600 | head -n 400
	tail -n 15 "$3" | cut -c1-600
}
run() { # run <package folder> <binary> <log> <test flags>...
	local dir=$1 bin=$2 log=$3
	shift 3
	(cd "$dir" && "$bin" -test.v -test.timeout 70m "$@") > "$log" 2>&1
	echo $? > "$log.code"
}
passed() { # passed <text> <log> <least number of passed tests>
	local n
	n=$(grep -c '^--- PASS' "$2")
	if [ "$(cat "$2.code")" = 0 ] && [ "$n" -ge "$3" ]; then
		result ok "$1: $n passed" "$2"
	else
		result BAD "$1: exit $(cat "$2.code"), $n passed" "$2"
	fi
}
fails() { # fails <text> <log> <test or subtest> <what the failure says>
	if grep -qE "^ *--- FAIL: $3 \(" "$2" && grep -qF "$4" "$2"; then
		result ok "$1: $3 fails" "$2"
		grep -E 'expected *:|actual *:|Messages:|resolution files' "$2" | head -n 6
	else
		result BAD "$1: $3 does not fail as expected" "$2"
	fi
}
names() { # names <test file>...
	cat "$@" | grep -oE '^func Test[A-Za-z0-9_]+\(t ' | sed -E 's/^func (.*)\(t $/\1/' | sort -u
}
pattern() { # pattern < names
	echo "^($(paste -sd'|' -))\$"
}
build() { # build <package> <binary>
	go test "${flags[@]}" -c -o "$2" "./$1" > "$tmp/build" 2>&1 || { result BAD "build of $(basename "$2")" "$tmp/build"; exit 1; }
}
finish() {
	[ $bad = 0 ] && echo 'RESULT all good' || echo 'RESULT something failed'
	exit $bad
}

git log -1 --format='tested merge %H' "$merge"
git log -1 --format='this fix     %H %s' "$fix"
git log -1 --format='base         %H' "$base"

if [ "$part" = 1 ]; then
	build internal/graph "$tmp/record"
	build internal/indexer "$tmp/both"
	git checkout -q "$fix" -- internal || exit 2
	build internal/indexer "$tmp/alone"
	git checkout -q "$base" -- "${code[@]}" || exit 2
	build internal/graph "$tmp/record.without"
	build internal/indexer "$tmp/without"
	git checkout -q HEAD -- internal || exit 2

	run internal/graph "$tmp/record" "$tmp/1" -test.count=20 -test.run "^$record\$"
	passed 'the change record, 20 times' "$tmp/1" 20
	run internal/indexer "$tmp/alone" "$tmp/2" -test.count=20 -test.run "^$worktree\$" &
	run internal/indexer "$tmp/both" "$tmp/3" -test.count=20 -test.run "^($worktree|$primary)\$" &
	wait
	passed 'saves with this fix alone, 20 times' "$tmp/2" 20
	passed 'saves with both fixes, 20 times' "$tmp/3" 40
	run internal/graph "$tmp/record.without" "$tmp/4" -test.run "^$record\$"
	fails 'without this fix' "$tmp/4" "$record/unchanged" '[cfg.go u1.go]; want [cfg.go]'
	run internal/indexer "$tmp/without" "$tmp/5" -test.run "^$worktree\$"
	fails 'without this fix' "$tmp/5" "$worktree" 'the save resolves the hub alone'
	finish
fi

if [ "$part" = 2 ]; then
	git diff --name-only "$base" "$merge" -- '*.go' | xargs gofmt -l > "$tmp/fmt"
	[ -s "$tmp/fmt" ] && result BAD 'formatting' "$tmp/fmt" || result ok 'formatting' "$tmp/fmt"
	go vet "${flags[@]}" ./internal/graph ./internal/indexer > "$tmp/vet" 2>&1 && result ok 'go vet' "$tmp/vet" || result BAD 'go vet' "$tmp/vet"
	go test "${flags[@]}" -count=1 -v -timeout 40m ./internal/graph ./internal/graphview ./internal/reach > "$tmp/graph" 2>&1
	echo $? > "$tmp/graph.code"
	passed 'graph, graphview and reach' "$tmp/graph" 500
	mapfile -t files < <(grep -lw NewDeltaWriter internal/resolver/*_test.go internal/mcp/*_test.go)
	{ names "${files[@]}"; names internal/mcp/*_test.go | grep -E '^Test(SymbolEdit|EditFile|WriteFile|ByteEdit|EditAck|BatchEdit)'; } | sort -u > "$tmp/names"
	go test "${flags[@]}" -count=1 -v -timeout 40m -run "$(pattern < "$tmp/names")" ./internal/resolver ./internal/mcp > "$tmp/tools" 2>&1
	echo $? > "$tmp/tools.code"
	passed 'resolver and edit tools' "$tmp/tools" 25

	# The linter, in the version the CI uses.
	version=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml)
	name="golangci-lint-$version-linux-amd64"
	if (cd "$tmp" && for f in "$name.tar.gz" "golangci-lint-$version-checksums.txt"; do
		curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/$f" || exit 1
	done && grep " $name.tar.gz\$" "golangci-lint-$version-checksums.txt" | sha256sum -c - && tar xzf "$name.tar.gz") > "$tmp/lint" 2>&1; then
		"$tmp/$name/golangci-lint" run --timeout=20m ./internal/graph/... ./internal/indexer/... > "$tmp/lint" 2>&1 &&
			result ok "golangci-lint $version" "$tmp/lint" || result BAD "golangci-lint $version" "$tmp/lint"
	else
		result BAD 'golangci-lint could not be installed' "$tmp/lint"
	fi
	finish
fi

# Every test of a file that builds such a layer, except the performance tests:
# a quarter per process, two processes per part.
mapfile -t files < <(grep -lE 'mcpChainFixture\(|newCoordinatorFixture[A-Za-z]*\(|BuildDirtyLayer\(|newDirtyChainBuilder\(|NewDeltaWriter\(|newReplayOriginals\(' internal/indexer/*_test.go | grep -v performance)
names "${files[@]}" > "$tmp/names"
echo "$(wc -l < "$tmp/names") tests in ${#files[@]} files"
build internal/indexer "$tmp/both"
for half in 0 1; do
	awk -v quarter=$(((part - 3) * 2 + half)) 'NR % 4 == quarter' "$tmp/names" > "$tmp/names.$half"
	run internal/indexer "$tmp/both" "$tmp/wide.$half" -test.run "$(pattern < "$tmp/names.$half")" &
done
wait
for half in 0 1; do
	log=$tmp/wide.$half
	all=$(wc -l < "$tmp/names.$half")
	pass=$(grep -c '^--- PASS' "$log")
	skip=$(grep -c '^--- SKIP' "$log")
	text="worktree tests, quarter $(((part - 3) * 2 + half + 1)): $pass passed, $skip skipped of $all"
	if [ "$(cat "$log.code")" = 0 ] && [ $((pass + skip)) = "$all" ] && [ $((pass * 3)) -ge $((all * 2)) ]; then
		result ok "$text" "$log"
		continue
	fi
	result BAD "$text, exit $(cat "$log.code")" "$log"
	# Alone and three times: does it always fail, or only under load?
	grep -E '^--- FAIL' "$log" | awk '{print $3}' | sort -u | head -n 10 | while read -r test; do
		run internal/indexer "$tmp/both" "$tmp/again" -test.count=3 -test.run "^$test\$"
		echo "again alone: $test passes $(grep -c "^--- PASS: $test " "$tmp/again") of 3"
	done
done
finish
