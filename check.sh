#!/usr/bin/env bash
# A symbol search that parses files for longer than the default wait: the new
# test with the change and, to see it fail, without it; then the tests around it.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
new='^TestSourceNameSearchParsesPastTheDefaultWait$'
code=(internal/mcp/source_name_search.go internal/mcp/source_search_snapshot.go internal/mcp/source_search_text.go)
bad=0
result() { # result <ok|BAD> <text> <log>
	echo "RESULT $1 $2"
	[ "$1" = ok ] && return
	bad=1
	grep -vE '^=== ' "$3" | head -n 250
}
tests() { # tests <package> <pattern> <how often> [least number of passed tests]
	local log code passed
	log=$(mktemp)
	go test "${flags[@]}" -count="$3" -v -run "$2" "$1" > "$log" 2>&1
	code=$?
	passed=$(grep -c '^--- PASS' "$log")
	grep -E '^--- |^ok|^FAIL' "$log" >&2
	if [ $code = 0 ] && [ "$passed" -ge "${4:-1}" ]; then
		result ok "$1 $2: $passed passed" "$log"
	else
		result BAD "$1 $2: exit $code, $passed passed" "$log"
	fi
}
git log -1 --format='tested commit %H %s' HEAD^
log=$(mktemp)
out=$(git diff --name-only HEAD~2 HEAD^ -- '*.go' | xargs gofmt -l)
[ -z "$out" ] && result ok 'formatting' "$log" || { echo "$out" > "$log"; result BAD 'formatting' "$log"; }
go vet "${flags[@]}" ./internal/mcp ./cmd/gortex > "$log" 2>&1 && result ok 'go vet' "$log" || result BAD 'go vet' "$log"

# With the change, also under load.
tests ./internal/mcp "$new" 20 20

# Without it, the same test must fail, and not because it does not compile.
git checkout -q HEAD~2 -- "${code[@]}" || exit 2
go test "${flags[@]}" -count=1 -v -run "$new" ./internal/mcp > "$log" 2>&1
if [ $? != 0 ] && grep -q '^--- FAIL: TestSourceNameSearchParsesPastTheDefaultWait' "$log" && grep -q 'context deadline exceeded' "$log"; then
	result ok 'without the change the new test fails' "$log"
	grep -E 'Error:|Error Trace|Messages|deadline' "$log" | head -n 12
else
	result BAD 'without the change the new test does not fail as expected' "$log"
fi
git checkout -q HEAD -- "${code[@]}" || exit 2
git diff --quiet HEAD -- internal || exit 2

# The searches of a worktree's own files, their limits and their fallback.
tests ./internal/mcp '^(TestSourceName.*|TestSourceSearch.*)$' 1 30
tests ./internal/mcp '^(TestFresh.*|TestFreshness.*|TestViewFreshness.*|TestRequireFresh.*|TestRestarted.*|TestSearchText.*|TestSearchSymbols.*|TestContinuationless.*)$' 1 10
tests ./cmd/gortex '^TestDispatcher_BulkWindowSameSession$' 1

# The linter, in the version the CI uses.
bin=$(mktemp -d)
version=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml)
name="golangci-lint-$version-linux-amd64"
if (cd "$bin" && for f in "$name.tar.gz" "golangci-lint-$version-checksums.txt"; do
	curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/$f" || exit 1
done && grep " $name.tar.gz\$" "golangci-lint-$version-checksums.txt" | sha256sum -c - && tar xzf "$name.tar.gz") > "$log" 2>&1; then
	"$bin/$name/golangci-lint" run --timeout=15m ./internal/mcp/... > "$log" 2>&1 &&
		result ok "golangci-lint $version" "$log" || result BAD "golangci-lint $version" "$log"
else
	result BAD 'golangci-lint could not be installed' "$log"
fi
[ $bad = 0 ] && echo 'RESULT all good' || echo 'RESULT something failed'
exit $bad
