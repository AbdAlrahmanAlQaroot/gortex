#!/usr/bin/env bash
# Parts 1 and 2 run the package's whole test suite as the test job does.
# Part 3 runs the tests of superseded reads many times, once more with the
# product files from before the change (they have to fail then), and the linter.
set -euo pipefail

old=1986bbc427107ec18191b23eee754ba4cd82dbea

main() {
  local new
  new=$(git rev-parse HEAD^)
  git checkout -q --detach "$new"
  case ${PART:-3} in
    1|2) TEST_RACE=true go run ./scripts/ci-test --partition "mcp:$PART/2" ;;
    *) forced "$new" ;;
  esac
}

forced() {
  local new=$1 out copy code
  local flags=(-race -gcflags=modernc.org/sqlite/lib=-race=false '-gcflags=modernc.org/libc/...=-race=false')
  local tests='^(TestRegisteredFreshCallers|TestFreshCallers|TestFreshReadReplace|TestSharedReceipt|TestSharedFile)'
  local product=(fresh_read_replace_guard.go metadata_read_refusal.go projected_reads.go projected_source_retry.go)
  out=$(mktemp -d)
  go vet ./internal/mcp && echo "VET ok" || echo "VET FAILED"
  go test -c -o "$out/new.test" "${flags[@]}" ./internal/mcp
  git checkout -q "$old" -- "${product[@]/#/internal/mcp/}"
  git status --short
  go test -c -o "$out/old.test" "${flags[@]}" ./internal/mcp || echo "BUILD WITH THE OLD FILES FAILED"
  git checkout -q "$new" -- "${product[@]/#/internal/mcp/}"
  git status --short
  cd internal/mcp
  for copy in 1 2 3 4; do
    (
      code=0
      TMPDIR=$(mktemp -d) "$out/new.test" -test.run "$tests" -test.v -test.count=5 -test.timeout=25m > "$out/new-$copy.log" 2>&1 || code=$?
      echo "NEW copy $copy: exit code $code, $(grep -c '^--- PASS' "$out/new-$copy.log") tests passed, $(grep -c '^--- FAIL' "$out/new-$copy.log") failed, load $(cut -d' ' -f1 /proc/loadavg)"
    ) &
  done
  wait
  grep -hE '^ *--- FAIL' "$out"/new-*.log | sort | uniq -c || true
  grep -hE '^--- PASS' "$out/new-1.log" | sort | uniq -c || true
  for copy in 1 2 3 4; do
    echo "::group::NEW copy $copy, failures"
    grep -E -A25 'Error Trace|panic:|DATA RACE' "$out/new-$copy.log" | grep -v ' store_sqlite: ' | cut -c1-3000 | head -400 || true
    echo "::endgroup::"
  done
  code=0
  "$out/old.test" -test.run "$tests" -test.v -test.timeout=25m > "$out/old.log" 2>&1 || code=$?
  echo "OLD PRODUCT FILES: exit code $code"
  grep -E '^ *--- (PASS|FAIL)' "$out/old.log" || true
  echo "::group::OLD PRODUCT FILES, failures"
  grep -E -A12 'Error Trace|panic:' "$out/old.log" | grep -v ' store_sqlite: ' | cut -c1-1500 | head -600 || true
  echo "::endgroup::"
  cd ../..
  go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 run --timeout=15m ./internal/mcp && echo "LINT ok" || echo "LINT FAILED"
}

main
exit
