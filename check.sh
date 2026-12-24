#!/bin/bash
# The linter as in the CI, with its memory use: part 1 as it is, part 2 with a memory limit for Go, part 3 with two workers.
set -uo pipefail
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
version=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml)
name="golangci-lint-$version-linux-amd64"; tmp=$(mktemp -d)
(cd "$tmp" && curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/$name.tar.gz" \
  && curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/golangci-lint-$version-checksums.txt" \
  && grep " $name.tar.gz\$" "golangci-lint-$version-checksums.txt" | sha256sum -c - && tar xzf "$name.tar.gz") || { echo "RESULT BAD no linter"; exit 1; }
echo "tested $(git rev-parse HEAD^)"; nproc; free -m | sed -n 1,3p
args=(run --timeout=30m)
case $PART in 2) export GOMEMLIMIT=9GiB;; 3) args+=(--concurrency=2);; esac
( while sleep 5; do free -m | awk -v t="$SECONDS" 'NR==2{print "MEM " t " s: used " $3 " MB, free for use " $7 " MB"} NR==3{print "SWAP used " $3}' ; done ) > "$tmp/mem" & watch=$!
( while sleep 60; do tail -n 2 "$tmp/mem" | paste -sd' ' -; done ) & show=$!
start=$SECONDS
/usr/bin/time -v "$tmp/$name/golangci-lint" "${args[@]}" > "$tmp/out" 2> "$tmp/err"; code=$?
kill $watch $show 2>/dev/null
grep -E 'Maximum resident|Elapsed|Percent of CPU' "$tmp/err"
echo "least memory left: $(grep -oE 'free for use [0-9]+' "$tmp/mem" | awk '{print $4}' | sort -n | head -1) MB"
echo "most swap used: $(grep -oE 'SWAP used [0-9]+' "$tmp/mem" | awk '{print $3}' | sort -n | tail -1) MB"
tail -n 40 "$tmp/out"
[ $code = 0 ] && echo "RESULT ok linter without findings after $((SECONDS-start)) s" || { grep -v 'Maximum\|Page size' "$tmp/err" | tail -n 20; echo "RESULT BAD linter exit $code after $((SECONDS-start)) s"; }
exit $code
