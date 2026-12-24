#!/usr/bin/env bash
# A save in a worktree stops only one commit build in a row.
# The tested commit merges this fix with two others for saves in worktrees.
#   part 1  the new test: with this fix alone, with all three, and without it;
#           then vet, the linter and the edit tools
#   part 2  with all three, every test of a file about saves or commit builds
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g -fno-strict-aliasing}" CGO_CXXFLAGS="${CGO_CXXFLAGS:--O2 -g -fno-strict-aliasing}"
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
dir=internal/indexer
merge=$(git rev-parse HEAD^) fix=$(git rev-parse HEAD^^1) base=$(git rev-parse HEAD^^1^)
once=TestByteMutationStopsNoTwoCommitBuildsInARow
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
run() { # run <binary> <log> <test flags>...
	local bin=$1 log=$2
	shift 2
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
names() { # names <test file>...
	cat "$@" | grep -oE '^func Test[A-Za-z0-9_]+\(t ' | sed -E 's/^func (.*)\(t $/\1/' | sort -u
}
pattern() { # pattern < names
	echo "^($(paste -sd'|' -))\$"
}
build() { # build <binary>
	go test "${flags[@]}" -c -o "$1" "./$dir" > "$tmp/build" 2>&1 || { result BAD "build of $(basename "$1")" "$tmp/build"; exit 1; }
}
finish() {
	[ $bad = 0 ] && echo 'RESULT all good' || echo 'RESULT something failed'
	exit $bad
}

git log -1 --format='tested merge %H' "$merge"
git log -1 --format='this fix     %H %s' "$fix"
git log -1 --format='base         %H %s' "$base"

if [ "$part" = 1 ]; then
	build "$tmp/all"
	git checkout -q "$fix" -- internal || exit 2
	build "$tmp/alone"
	git checkout -q "$base" -- $dir/checkout_coordinator.go || exit 2
	build "$tmp/without"
	git checkout -q HEAD -- internal || exit 2

	run "$tmp/alone" "$tmp/1" -test.count=20 -test.run "^$once\$" &
	run "$tmp/all" "$tmp/2" -test.count=20 -test.run "^$once\$" &
	wait
	passed 'with this fix alone, 20 times' "$tmp/1" 20
	passed 'with all three fixes, 20 times' "$tmp/2" 20
	run "$tmp/without" "$tmp/3" -test.run "^$once\$"
	for name in one_commit a_commit_after_every_save; do
		if grep -qE "^ *--- FAIL: $once/$name \(" "$tmp/3" && [ "$(grep -c 'build 2 is published' "$tmp/3")" = 2 ]; then
			result ok "without this fix $name fails" "$tmp/3"
		else
			result BAD "without this fix $name does not fail as expected" "$tmp/3"
		fi
	done
	grep -E 'expected *:|actual *:|Messages:' "$tmp/3" | head -n 6

	git diff --name-only "$base" "$merge" -- '*.go' | xargs gofmt -l > "$tmp/fmt"
	[ -s "$tmp/fmt" ] && result BAD 'formatting' "$tmp/fmt" || result ok 'formatting' "$tmp/fmt"
	go vet "${flags[@]}" "./$dir" > "$tmp/vet" 2>&1 && result ok 'go vet' "$tmp/vet" || result BAD 'go vet' "$tmp/vet"
	names internal/mcp/*_test.go | grep -E '^Test(SymbolEdit|EditFile|WriteFile|ByteEdit|EditAck|BatchEdit)' > "$tmp/names"
	go test "${flags[@]}" -count=1 -v -timeout 40m -run "$(pattern < "$tmp/names")" ./internal/mcp > "$tmp/tools" 2>&1
	echo $? > "$tmp/tools.code"
	passed 'edit tools' "$tmp/tools" 100

	# The linter, in the version the CI uses.
	version=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml)
	name="golangci-lint-$version-linux-amd64"
	if (cd "$tmp" && for f in "$name.tar.gz" "golangci-lint-$version-checksums.txt"; do
		curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/$f" || exit 1
	done && grep " $name.tar.gz\$" "golangci-lint-$version-checksums.txt" | sha256sum -c - && tar xzf "$name.tar.gz") > "$tmp/lint" 2>&1; then
		"$tmp/$name/golangci-lint" run --timeout=20m "./$dir/..." > "$tmp/lint" 2>&1 &&
			result ok "golangci-lint $version" "$tmp/lint" || result BAD "golangci-lint $version" "$tmp/lint"
	else
		result BAD 'golangci-lint could not be installed' "$tmp/lint"
	fi
	finish
fi

mapfile -t files < <(grep -lE 'acquirePhysicalDemand|BeginCheckout(Physical)?Mutation|commitStageReached|BuildCommitLayer\(|resolveCommitLayer|newCheckoutMutationFixture' $dir/*_test.go | grep -v performance)
names "${files[@]}" > "$tmp/names"
echo "$(wc -l < "$tmp/names") tests in ${#files[@]} files"
build "$tmp/all"
for half in 0 1; do
	awk -v half=$half 'NR % 2 == half' "$tmp/names" > "$tmp/names.$half"
	run "$tmp/all" "$tmp/wide.$half" -test.run "$(pattern < "$tmp/names.$half")" &
done
wait
for half in 0 1; do
	log=$tmp/wide.$half
	all=$(wc -l < "$tmp/names.$half")
	pass=$(grep -c '^--- PASS' "$log")
	skip=$(grep -c '^--- SKIP' "$log")
	text="saves and commit builds, half $((half + 1)): $pass passed, $skip skipped of $all"
	if [ "$(cat "$log.code")" = 0 ] && [ $((pass + skip)) = "$all" ] && [ "$pass" -ge 150 ]; then
		result ok "$text" "$log"
		continue
	fi
	result BAD "$text, exit $(cat "$log.code")" "$log"
	# Alone and three times: does it always fail, or only under load?
	grep -E '^--- FAIL' "$log" | awk '{print $3}' | sort -u | head -n 10 | while read -r test; do
		run "$tmp/all" "$tmp/again" -test.count=3 -test.run "^$test\$"
		echo "again alone: $test passes $(grep -c "^--- PASS: $test " "$tmp/again") of 3"
	done
done
finish
