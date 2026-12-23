#!/usr/bin/env bash
# Do the repaired tests fail without their repair? Runs each test as it was
# before the change beside the current one, under the conditions that made it
# fail: busy processors, an ended process that stays visible for a moment, a
# file that another program holds, and many edits earlier in the same process.
set -euo pipefail

before=0a9b5970be5debdf7c5655038206b36eb132a5ae
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false '-gcflags=modernc.org/libc/...=-race=false')
out=/tmp/o

main() {
  mkdir -p "$out"
  nproc; free -m | sed -n 1,2p
  held_file
  old_tests
  build store ./internal/graph/store_sqlite
  build cmd ./cmd/gortex
  build mcp ./internal/mcp

  echo "== the store file is cut while a background worker may still read it"
  local store=TruncateReclaimedFileDefersWhenCheckpointLeavesFileUnshrunk
  many store internal/graph/store_sqlite "TestOld$store" 12 25
  many store internal/graph/store_sqlite "Test$store" 12 25

  echo "== the ended process stays visible for 200 ms, as on Windows"
  local stop=DaemonStopReapedBeforeCaptureCleansOnlyPinnedStaleRuntime
  LINGER=1 many cmd cmd/gortex "TestOld$stop" 2 5
  LINGER=1 many cmd cmd/gortex "Test$stop" 2 5
  echo "== the same without the delay"
  many cmd cmd/gortex "Test$stop" 6 10

  echo "== reading the batch journal"
  many mcp internal/mcp TestJournalSetup 1 1
  many mcp internal/mcp TestBatchFileObservationRealHandlerCommitAndFailedWriter 4 25

  echo "== many edits in the same process: a pending file with the fixed number 200"
  local ack=AgentLoopLocalAckEditAttributedInDiffContextPRReviewAndSearchText test
  many mcp internal/mcp "TestOld$ack" 1 54 &
  many mcp internal/mcp "Test$ack" 1 60
  wait
  echo "== the same with the counter at 100000 from the start"
  for test in "TestOld$ack" "Test$ack" TestRegisteredFullAckSummaryRecoversAfterMetadataPoolDeadline \
    TestRegisteredFullAckSummaryReturnsOwnDefinitionOnStoreDeadline TestConcurrentUnrelatedPublicationKeepsUnchangedFileAttributed; do
    EDITS=100000 many mcp internal/mcp "$test" 1 2
  done
  date -u +%T
}

build() { # <binary> <package>
  go test -c "${race[@]}" -o "$out/$1.test" "$2"
  echo "built $1 $(date -u +%T)"
}

# many <binary> <package directory> <test> <processes> <runs each>
many() {
  local log="$out/$3.${EDITS:-0}" load
  rm -f "$log".*
  for _ in $(seq "$4"); do
    (
      dir=/tmp/$BASHPID; mkdir -p "$dir/h" "$dir/t"; cd "$2"
      HOME=$dir/h TMPDIR=$dir/t timeout 900 "$out/$1.test" -test.run "^$3\$" -test.v -test.count="$5" -test.timeout=14m > "$log.$BASHPID" 2>&1 || true
    ) &
  done
  sleep 5; load=$(cut -d' ' -f1 /proc/loadavg)
  wait
  cat "$log".* > "$log"
  echo "RESULT $3: $(grep -c "^--- PASS: $3 " "$log") passed, $(grep -c "^--- FAIL: $3 " "$log") failed; $4 side by side, load $load, $(grep -c 'DATA RACE' "$log") data races, $(date -u +%T)"
  { grep -E '_test.go:[0-9]+:|Error:|expected|actual|panic:' "$log" || true; } | { grep -v 'owned stop helper' || true; } |
    sed 's/^ *//' | sort | uniq -c | sort -rn | sed -n 1,6p | cut -c1-260
}

# The tests as they were before the change, under the name TestOld...
old_test() { # <file> <test>
  git show "$before:$1" | awk -v start="^func Test$2[(]" '$0 ~ start { on = 1 } on { print } on && /^}/ { exit }' | sed '1s/^func Test/func TestOld/'
}

old_tests() {
  local file
  {
    printf '%s\n' 'package store_sqlite' '' 'import (' '"context"' '"database/sql"' '"errors"' '"fmt"' '"os"' '"path/filepath"' '"runtime"' '"testing"' ')' ''
    old_test internal/graph/store_sqlite/store_incremental_vacuum_test.go TruncateReclaimedFileDefersWhenCheckpointLeavesFileUnshrunk
  } > internal/graph/store_sqlite/old_test.go
  {
    printf '%s\n' 'package main' '' 'import (' '"bytes"' '"errors"' '"sync/atomic"' '"testing"' \
      '"github.com/stretchr/testify/require"' '"github.com/zzet/gortex/internal/platform"' ')' ''
    old_test cmd/gortex/daemon_stop_wait_test.go DaemonStopReapedBeforeCaptureCleansOnlyPinnedStaleRuntime
  } > cmd/gortex/old_test.go
  {
    cat <<'GO'
package mcp

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"github.com/zzet/gortex/internal/graph/store_sqlite"
	"github.com/zzet/gortex/internal/indexer"
)

func init() {
	if edits, err := strconv.ParseUint(os.Getenv("EDITS"), 10, 64); err == nil {
		mutationDiskCommitSequence.Store(edits)
	}
}

// The setup of the Windows test for a held journal, without the hold.
func TestJournalSetup(t *testing.T) {
	t.Setenv(batchTransactionDirEnv, t.TempDir())
	receipt := batchTransactionReceipt{
		Version: batchTransactionVersion, TransactionID: "held-journal", Status: "prepared",
		Files: []batchTransactionFile{{RelativePath: "held.txt", Backup: "before-0000.bin", BeforeSHA256: digestBatchBytes([]byte("old"))}},
	}
	require.NoError(t, new(Server).persistBatchManifest(receipt))
	require.NoError(t, os.WriteFile(filepath.Join(batchTransactionDir(receipt.TransactionID), receipt.Files[0].Backup), []byte("old"), 0o600))
	_, found, err := readBatchManifest(receipt.TransactionID)
	require.NoError(t, err)
	require.True(t, found)
	content, err := readBatchBackup(receipt, receipt.Files[0])
	require.NoError(t, err)
	require.Equal(t, "old", string(content))
	_, found, err = readBatchManifest("never-written")
	require.NoError(t, err)
	require.False(t, found, "a missing journal is not an error")
}

GO
    old_test internal/mcp/symbol_attribution_test.go AgentLoopLocalAckEditAttributedInDiffContextPRReviewAndSearchText
  } > internal/mcp/old_test.go
  for file in internal/graph/store_sqlite cmd/gortex internal/mcp; do
    grep -c '^func TestOld' "$file/old_test.go" > /dev/null || { echo "no old test in $file"; exit 1; }
  done
  # With LINGER=1 the test's helper process is reaped 200 ms after it ended.
  python3 - <<'PY'
path = 'cmd/gortex/daemon_stop_target_test.go'
source = open(path).read()
reap = '\t\t\twaitErr = cmd.Wait()\n'
assert source.count(reap) == 1
open(path, 'w').write(source.replace(reap, '''\t\t\tif os.Getenv("LINGER") == "1" {
\t\t\t\tfor {
\t\t\t\t\tid, err := platform.CaptureProcessIdentity(cmd.Process.Pid)
\t\t\t\t\tif err != nil {
\t\t\t\t\t\tbreak
\t\t\t\t\t}
\t\t\t\t\tif running, err := id.Running(); err != nil || !running {
\t\t\t\t\t\tbreak
\t\t\t\t\t}
\t\t\t\t\ttime.Sleep(time.Millisecond)
\t\t\t\t}
\t\t\t\tgo func() { time.Sleep(200 * time.Millisecond); _ = cmd.Wait() }()
\t\t\t\treturn
\t\t\t}
''' + reap))
PY
}

# Windows refuses to open a file that another program holds. Here a file
# without read permission stands for it, and only for this step.
held_file() {
  echo "== a file that is held for 350 ms"
  cat > internal/platform/atomicfile_unix.go <<'GO'
//go:build !windows

package platform

import (
	"errors"
	"os"
)

func classifyTransientFileError(err error) transientFileErrorKind {
	if errors.Is(err, os.ErrPermission) {
		return transientFileErrorSharing
	}
	return transientFileErrorNone
}
GO
  cat > internal/platform/held_test.go <<'GO'
package platform

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestHeldRead(t *testing.T) {
	path := filepath.Join(t.TempDir(), "manifest.json")
	for _, reader := range []struct {
		name string
		read func(string) ([]byte, error)
	}{{"before the change", os.ReadFile}, {"with the change", ReadFile}} {
		_ = os.Remove(path)
		if err := os.WriteFile(path, []byte("x"), 0o000); err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		go func() { defer close(done); time.Sleep(350 * time.Millisecond); _ = os.Chmod(path, 0o600) }()
		start := time.Now()
		data, err := reader.read(path)
		t.Logf("RESULT held file, %s: %q, error: %v, after %s", reader.name, data, err != nil, time.Since(start).Round(time.Millisecond))
		<-done
	}
	start := time.Now()
	_, err := ReadFile(path + ".missing")
	t.Logf("RESULT missing file: not found: %v, after %s", errors.Is(err, os.ErrNotExist), time.Since(start).Round(time.Millisecond))
}
GO
  go test -count=1 -run '^TestHeldRead$' -v ./internal/platform | grep -E 'RESULT|^(ok|FAIL|---)'
  git checkout -q -- internal/platform/atomicfile_unix.go
  rm internal/platform/held_test.go
}

main
exit
