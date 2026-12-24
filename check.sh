#!/usr/bin/env bash
# A save that meets a running build: the new tests with the change and, to see
# them fail, without it; then the tests around it.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g -fno-strict-aliasing}" CGO_CXXFLAGS="${CGO_CXXFLAGS:--O2 -g -fno-strict-aliasing}"
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
dir=internal/indexer
code=($dir/builder_generation.go $dir/checkout_coordinator.go $dir/dirty_chain_compaction.go $dir/edit_delta.go)
waits=TestByteMutationInsideAPassWaitsForItsPublication
parent=TestStoppedBuildReturnsItsDirtyParent
resumes=TestByteMutationNoPrepareCloseResumesDrainedOldWork
hold=TestByteMutationHoldResumesAfterTheEnrichmentAndEndsWithTheBuild
tmp=$(mktemp -d)
bad=0
result() { # result <ok|BAD> <text> <log>
	echo "RESULT $1 $2"
	[ "$1" = ok ] && return
	bad=1
	grep -E '^ *--- FAIL|^panic:|DATA RACE' "$3" | head -n 40
	grep -vE '^=== |^ *--- (PASS|SKIP)' "$3" | head -n 250
}
run() { # run <binary> <log> <test flags>...
	local bin=$1 log=$2
	shift 2
	(cd "$dir" && "$bin" -test.v -test.timeout 45m "$@") > "$log" 2>&1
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
fails() { # fails <text> <log> <test or subtest>...
	local text=$1 log=$2 name
	shift 2
	for name in "$@"; do
		grep -qE "^ *--- FAIL: $name \(" "$log" || { result BAD "$text: $name does not fail" "$log"; return; }
	done
	result ok "$text: $*" "$log"
	grep -E 'Error:|Messages:' "$log" | sort | uniq -c | head -n 12
}
names() { # names <test file>...: a pattern of all their tests
	echo "^($(cat "$@" | grep -oE '^func Test[A-Za-z0-9_]+\(t ' | sed -E 's/^func (.*)\(t $/\1/' | sort -u | paste -sd'|' -))\$"
}

git log -1 --format='tested commit %H %s' HEAD^
out=$(git diff --name-only HEAD~2 HEAD^ -- '*.go' | xargs gofmt -l)
echo "$out" > "$tmp/fmt"
[ -z "$out" ] && result ok 'formatting' "$tmp/fmt" || result BAD 'formatting' "$tmp/fmt"
go vet "${flags[@]}" "./$dir" > "$tmp/vet" 2>&1 && result ok 'go vet' "$tmp/vet" || result BAD 'go vet' "$tmp/vet"

# Three builds of the tests: with the change, without it, and with a hold that
# does not end when the build published nothing.
go test "${flags[@]}" -c -o "$tmp/with" "./$dir" > "$tmp/build" 2>&1 || { result BAD 'build' "$tmp/build"; exit 1; }
git checkout -q HEAD~2 -- "${code[@]}" || exit 2
go test "${flags[@]}" -c -o "$tmp/without" "./$dir" > "$tmp/build" 2>&1 || result BAD 'build without the change' "$tmp/build"
git checkout -q HEAD -- "${code[@]}" || exit 2
sed -i '/_ = holdByteMutation(ctx, false)/d' $dir/edit_delta.go
git diff --quiet HEAD -- $dir && result BAD 'the end of the hold was not found' "$tmp/build"
go test "${flags[@]}" -c -o "$tmp/endless" "./$dir" > "$tmp/build" 2>&1 || result BAD 'build with an endless hold' "$tmp/build"
git checkout -q HEAD -- "${code[@]}" || exit 2
git diff --quiet HEAD -- internal || exit 2

run "$tmp/with" "$tmp/new" -test.count=20 -test.run "^($waits|$parent|$resumes|$hold)\$"
passed 'the new and changed tests, 20 times' "$tmp/new" 80
run "$tmp/without" "$tmp/old" -test.run "^($waits|$parent|$resumes)\$"
fails 'without the change' "$tmp/old" "$waits/published" "$parent/parent" "$parent/ordered_direct" "$resumes"
run "$tmp/endless" "$tmp/endless.log" -test.run "^$waits\$"
fails 'with an endless hold' "$tmp/endless.log" "$waits/torn"

# The tests of saves, builds and chains; the performance tests are not for here.
cd "$dir" || exit 2
saves=$(ls checkout_{batch,byte_handoff,content_proof,coordinator,edit_path,enrichment,import,mutation,refresh,semantic_motion,version_race}*_test.go \
	builder_{commit_resume,dirty,torn_parent}*_test.go clone_{carry,followup}*_test.go contract_demand_semantic_deferral*_test.go enrichment_followup*_test.go | grep -v performance)
chains=$(ls dirty_chain*_test.go edit_delta*_test.go | grep -v performance)
# shellcheck disable=SC2086
saves=$(names $saves) chains=$(names $chains)
cd - > /dev/null || exit 2
run "$tmp/with" "$tmp/saves" -test.run "$saves" &
run "$tmp/with" "$tmp/chains" -test.run "$chains" &
wait
passed 'saves and builds' "$tmp/saves" 180
passed 'chains and deltas' "$tmp/chains" 180

# The edit tools on top.
go test "${flags[@]}" -count=1 -v -timeout 30m -run '^(TestSymbolEdit.*|TestEditFile.*|TestWriteFile.*|TestByteEdit.*|TestEditAck.*|TestBatchEdit.*)$' ./internal/mcp > "$tmp/mcp" 2>&1
echo $? > "$tmp/mcp.code"
passed 'edit tools' "$tmp/mcp" 20

# The linter, in the version the CI uses.
version=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml)
name="golangci-lint-$version-linux-amd64"
if (cd "$tmp" && for f in "$name.tar.gz" "golangci-lint-$version-checksums.txt"; do
	curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/$f" || exit 1
done && grep " $name.tar.gz\$" "golangci-lint-$version-checksums.txt" | sha256sum -c - && tar xzf "$name.tar.gz") > "$tmp/lint" 2>&1; then
	"$tmp/$name/golangci-lint" run --timeout=15m "./$dir/..." > "$tmp/lint" 2>&1 &&
		result ok "golangci-lint $version" "$tmp/lint" || result BAD "golangci-lint $version" "$tmp/lint"
else
	result BAD 'golangci-lint could not be installed' "$tmp/lint"
fi
[ $bad = 0 ] && echo 'RESULT all good' || echo 'RESULT something failed'
exit $bad
