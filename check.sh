#!/bin/bash
# find_usages and get_callers say in one sentence how to get the weaker matches
# that they leave out: the tests of the change, also without it, the tests of
# both tools, of all output formats and of merged answers, and the linter.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
CHANGE=$(git rev-parse HEAD^); BASE=$(git rev-parse HEAD^^)
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
OUT=$RUNNER_TEMP/out; mkdir -p "$OUT"
failed=0
say() { echo "RESULT $*"; }
clock() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }
# passes <what> <command...>: the command has to succeed.
passes() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "ok   $what ($(clock)): $(grep -c '^ *--- PASS' "$OUT/last.txt") passed, $(tail -n 1 "$OUT/last.txt" | cut -c1-120)"
  else
    say "BAD  $what ($(clock))"; failed=1
    echo "--- what failed"; grep -nE '^ *--- FAIL|^FAIL|^panic|^fatal error|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' "$OUT/last.txt" | cut -c1-400 | head -n 100
    echo "--- why"; grep -nE '_test\.go:[0-9]+:|Error Trace:|Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-1500 | head -n 120
    echo "--- end of the output"; tail -n 60 "$OUT/last.txt" | cut -c1-900
  fi
}
# breaks <what> <command...>: the command has to fail in a test, not in the build.
breaks() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "BAD  $what ($(clock)): still passes"; failed=1
  elif grep -q '^ *--- FAIL' "$OUT/last.txt"; then say "ok   $what ($(clock)): fails"
  else say "BAD  $what ($(clock)): no test failed"; failed=1; tail -n 40 "$OUT/last.txt"; fi
  grep -E '^ *--- (FAIL|PASS)' "$OUT/last.txt" | sort | uniq -c | head -n 40
  grep -E 'Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-300 | head -n 40
}

NEW='^(TestFindUsages_SuppressionCaveat|TestFindUsages_AdaptivePolicyExampleAndFormats|TestGetCallers_AdaptivePolicyExample|TestGetCallers_PerCalleeEvidenceAndDisconnectedTotals|TestGetCallers_SuppressionCaveatUsesTotalHiddenCount|TestFederator_UsageWeakPeerWithConfirmedPeerBothOrders|TestFederator_GroupedGlobalRankingBeforeLimit|TestFederator_MergedSuppressionWarningUsesHiddenFloorAndConfirmedSummary)$'
PKGS=(./internal/query/ ./internal/mcp/ ./internal/daemon/)
echo "change under test: $CHANGE on $BASE"
mapfile -t files < <(git diff --name-only --diff-filter=d "$BASE" "$CHANGE" -- '*.go')
printf 'changed: %s\n' "${files[@]}"
unformatted=$(gofmt -s -l "${files[@]}")
if [ -z "$unformatted" ]; then say "ok   gofmt"; else say "BAD  gofmt $unformatted"; gofmt -s -d $unformatted; failed=1; fi
passes "the changed tests, 20 times" go test "${RACE[@]}" -v -count=20 -timeout=20m -run "$NEW" ./internal/mcp/ ./internal/daemon/
for f in internal/query/subgraph.go internal/mcp/tools_core.go internal/daemon/federation.go; do git show "$BASE:$f" > "$f"; done
breaks "the changed tests without the change" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$NEW" ./internal/mcp/ ./internal/daemon/
git checkout -q -- internal
passes "all tests of internal/query" go test "${RACE[@]}" -v -timeout=20m ./internal/query/
passes "merged answers" go test "${RACE[@]}" -v -timeout=20m -run 'Federat|Merge|Caveat|Usage|Caller' ./internal/daemon/
passes "both tools and all formats" go test "${RACE[@]}" -v -timeout=40m -run '(?i)usage|caller|suppress|caveat|gcx|toon|golden|relations|format|budget|compact|respbudget|wire|facade' ./internal/mcp/
passes "go vet" go vet "${PKGS[@]}"
url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
(mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
  grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
passes "golangci-lint" "$OUT/lint/golangci-lint" run --timeout=20m "${PKGS[@]}"
echo "failed=$failed"; exit $failed
