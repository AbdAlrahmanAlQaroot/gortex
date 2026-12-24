#!/usr/bin/env bash
# The load harness turns Git maintenance off in its config file instead of the environment: tests, the new test
# without either half of the change, vet and lint.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
file=bench/load/lifecycle.go
bad=0
say() { if [ "$1" = 0 ]; then echo "RESULT ok   $2"; else echo "RESULT BAD  $2"; bad=1; fi; }
go vet ./bench/load; say $? vet
go test -count=1 -timeout 40m ./bench/load > load.txt 2>&1; rc=$?; grep -E '^(\s*--- FAIL|FAIL|ok|panic)' load.txt | head -40; [ $rc = 0 ] || tail -n 120 load.txt; say $rc 'whole harness package'
without() { # the new test must fail when this part of the change is missing
	cp $file kept.txt
	python3 - "$file" "$2" "$3" <<'P' || return 1
import sys
s = open(sys.argv[1]).read()
assert s.count(sys.argv[2]) == 1, sys.argv[2]
open(sys.argv[1], 'w').write(s.replace(sys.argv[2], sys.argv[3]))
P
	go test -count=1 -run TestPrivateGitSettingsKeepTheDaemonOnMarkerFiles ./bench/load > without.txt 2>&1
	grep -E '^\s*(--- FAIL|lifecycle_test|ok)' without.txt | head -5
	grep -q -- '--- FAIL: TestPrivateGitSettingsKeepTheDaemonOnMarkerFiles' without.txt; say $? "the new test fails with $1"
	cp kept.txt $file
}
without 'the variable set again' '"GIT_CONFIG_NOSYSTEM": "1",' '"GIT_CONFIG_COUNT": "0", "GIT_CONFIG_NOSYSTEM": "1",'
without 'an empty config file' '[]byte(privateGitConfig), 0o600); err' 'nil, 0o600); err'
rm -f load.txt without.txt kept.txt
go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./bench/load/...; say $? lint
exit $bad
