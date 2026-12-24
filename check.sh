#!/bin/bash
# The file watcher writes an empty file into the root of a checkout when it starts, and removes it again. This change
# leaves that file out when the checkout is checked for uncommitted changes. The tests for it, on top of the commit
# below this branch's own one: green with the change, red without it, and red after small deliberate errors.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
go version; git log --format='  %h %s' -2 'HEAD^'
T=$(mktemp -d); X=./internal/indexer; bad=0
OS=Linux; [ "${RUNNER_OS:-Linux}" = Windows ] && OS=Windows
FLAGS=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
[ $OS = Windows ] && FLAGS=()
NEW='^Test(WatcherProbeFileIsNoUncommittedChange|CheckoutStaysCleanWhileTheWatcherStarts|ClaimedDedicatedBaseCopiesBesideTheWatcherProbeFile)$'
cat > "$T/fix.patch" <<'EOF_PATCH'
diff --git a/internal/indexer/builder_dedicated_claimed.go b/internal/indexer/builder_dedicated_claimed.go
index adfb89c42..2f450c26b 100644
--- a/internal/indexer/builder_dedicated_claimed.go
+++ b/internal/indexer/builder_dedicated_claimed.go
@@ -1062,15 +1062,11 @@ func claimedBaseWorkingTreeState(ctx context.Context, rootPath string) (head str
 	if err != nil || head == "" {
 		return "", false, false
 	}
-	// --no-optional-locks for the same reason the indexer uses it: status would
-	// otherwise refresh Git's cached stat data under the worktree index lock,
-	// and indexing is a read-only observer that must not compete with a user's
-	// own git add.
-	status, err := gitcmd.Output(probe, rootPath, "--no-optional-locks", "status", "--porcelain")
+	changed, err := workingTreeChanged(probe, rootPath)
 	if err != nil {
 		return head, false, false
 	}
-	return head, status == "", true
+	return head, !changed, true
 }
 
 // claimedBaseGitProbeTimeout bounds the predicate's own shell-outs. It matches
diff --git a/internal/indexer/builder_dedicated_claimed_copy_test.go b/internal/indexer/builder_dedicated_claimed_copy_test.go
index e6518eb6d..02311ceff 100644
--- a/internal/indexer/builder_dedicated_claimed_copy_test.go
+++ b/internal/indexer/builder_dedicated_claimed_copy_test.go
@@ -309,6 +309,30 @@ func TestClaimedDedicatedBaseReparsesWhenTheWorkingTreeStateIsUnreadable(t *test
 	}
 }
 
+// The file watcher's probe file is no uncommitted change. A checkout that is
+// indexed and claimed while the file lies in its root still has its base
+// copied.
+func TestClaimedDedicatedBaseCopiesBesideTheWatcherProbeFile(t *testing.T) {
+	builder, request, claim, logs := claimedCopyFixture(t)
+	if err := os.WriteFile(filepath.Join(request.RootPath, nextProbeBase(0)), nil, 0o600); err != nil {
+		t.Fatal(err)
+	}
+	indexGenerationZero(t, builder, request)
+	probe := &copyProbe{store: builder.Store}
+
+	buildClaimedBase(t, builder, ClaimedDedicatedBaseRequest{
+		Claim: claim, RootPath: request.RootPath, WorkspaceID: request.WorkspaceID,
+		ProjectID: request.ProjectID, CopySource: probe,
+	})
+
+	if route, reason := claimedRoute(t, logs); route != "copy_generation_zero" {
+		t.Fatalf("route = %q (%s), want the copy plan beside the watcher's probe file", route, reason)
+	}
+	if len(probe.calls) != 1 {
+		t.Fatalf("copy calls = %+v, want one", probe.calls)
+	}
+}
+
 // A working tree that is dirty NOW is the case the copy must refuse even when
 // generation zero was indexed clean: the working-copy view is continuously
 // re-indexed, so a base copied out of it could carry an edit that was never
diff --git a/internal/indexer/index_state.go b/internal/indexer/index_state.go
index aa82f18b4..0864c63f1 100644
--- a/internal/indexer/index_state.go
+++ b/internal/indexer/index_state.go
@@ -4,6 +4,7 @@ import (
 	"context"
 	"encoding/json"
 	"fmt"
+	"strings"
 	"time"
 
 	"go.uber.org/zap"
@@ -255,14 +256,36 @@ func repoHeadAndDirty(rootAbs string) (sha string, dirty bool) {
 	if err != nil {
 		return "", false
 	}
+	changed, err := workingTreeChanged(ctx, rootAbs)
+	if err != nil {
+		return sha, false
+	}
+	return sha, changed
+}
+
+// workingTreeChanged reports whether git lists an uncommitted change in the
+// checkout at root.
+//
+// The file watcher's own probe file does not count. When a watch starts,
+// confirmBackendWatchActive writes an empty file into the root and removes it
+// again, and a status read in that moment lists it as untracked. Everything
+// else counts, also a file with such a name that is staged, tracked or in a
+// subdirectory.
+func workingTreeChanged(ctx context.Context, root string) (bool, error) {
 	// Status may otherwise refresh Git's cached stat data by taking the
 	// worktree index lock. Indexing is a read-only observer and can run beside
 	// user commands such as git add, so it must not compete for index.lock.
-	status, err := gitcmd.Output(ctx, rootAbs, "--no-optional-locks", "status", "--porcelain")
+	status, err := gitcmd.Output(ctx, root, "--no-optional-locks", "status", "--porcelain")
 	if err != nil {
-		return sha, false
+		return false, err
 	}
-	return sha, status != ""
+	for line := range strings.SplitSeq(status, "\n") {
+		probe, untracked := strings.CutPrefix(line, "?? "+probeMarker)
+		if line != "" && (!untracked || strings.Contains(probe, "/")) {
+			return true, nil
+		}
+	}
+	return false, nil
 }
 
 // repoHeadProvenance is a HEAD commit and dirty bit a caller already holds.
diff --git a/internal/indexer/index_state_test.go b/internal/indexer/index_state_test.go
index 2313ac1ba..9d6c0055f 100644
--- a/internal/indexer/index_state_test.go
+++ b/internal/indexer/index_state_test.go
@@ -13,9 +13,14 @@ import (
 	"testing"
 	"time"
 
+	"github.com/stretchr/testify/assert"
 	"github.com/stretchr/testify/require"
+	"go.uber.org/zap"
 
+	"github.com/zzet/gortex/internal/config"
 	"github.com/zzet/gortex/internal/gitcmd"
+	"github.com/zzet/gortex/internal/graph"
+	"github.com/zzet/gortex/internal/thirdparty/fswatcher"
 )
 
 func TestRepoHeadAndDirtyDoesNotRefreshLinkedWorktreeIndex(t *testing.T) {
@@ -80,3 +85,114 @@ func requireIndexBytesEqual(t *testing.T, indexPath string, want []byte) {
 func sha256String(content []byte) string {
 	return fmt.Sprintf("%x", sha256.Sum256(content))
 }
+
+// probeFileCheckout is a clean checkout with one committed file in its root
+// and one in a subdirectory.
+func probeFileCheckout(t *testing.T) string {
+	t.Helper()
+	if _, err := exec.LookPath("git"); err != nil {
+		t.Skip("git binary not available in PATH")
+	}
+	root := canonicalTempRoot(t)
+	require.NoError(t, os.Mkdir(filepath.Join(root, "sub"), 0o755))
+	for _, name := range []string{"tracked.go", filepath.Join("sub", "tracked.go")} {
+		require.NoError(t, os.WriteFile(filepath.Join(root, name), []byte("package fixture\n"), 0o644))
+	}
+	runGit(t, root, "init", "-q", "-b", "main")
+	runGit(t, root, "config", "user.email", "test@example.invalid")
+	runGit(t, root, "config", "user.name", "Test")
+	runGit(t, root, "config", "commit.gpgsign", "false")
+	runGit(t, root, "add", ".")
+	runGit(t, root, "commit", "-q", "-m", "initial")
+	return root
+}
+
+// The file watcher's probe file leaves a clean checkout clean for both readers
+// of git status. A real change beside it still counts, and so does everything
+// that only looks like the probe file.
+func TestWatcherProbeFileIsNoUncommittedChange(t *testing.T) {
+	probe := nextProbeBase(0)
+	for _, tc := range []struct {
+		name    string
+		files   map[string]string
+		stage   bool
+		changed bool
+	}{
+		{name: "probe file", files: map[string]string{probe: ""}},
+		{name: "two probe files", files: map[string]string{probe: "", nextProbeBase(1): ""}},
+		{name: "probe file and a changed file", files: map[string]string{probe: "", "tracked.go": "package fixture\n\nfunc Changed() {}\n"}, changed: true},
+		{name: "probe file and a new file", files: map[string]string{probe: "", "new.go": "package fixture\n"}, changed: true},
+		{name: "staged file of that name", files: map[string]string{probe: ""}, stage: true, changed: true},
+		{name: "file of that name in a subdirectory", files: map[string]string{"sub/" + probe: ""}, changed: true},
+		{name: "directory of that name", files: map[string]string{probe + "/new.go": "package fixture\n"}, changed: true},
+		{name: "longer name", files: map[string]string{"notes" + probe: ""}, changed: true},
+	} {
+		t.Run(tc.name, func(t *testing.T) {
+			root := probeFileCheckout(t)
+			requireCheckoutChanged(t, root, false)
+			for name, content := range tc.files {
+				path := filepath.Join(root, filepath.FromSlash(name))
+				require.NoError(t, os.MkdirAll(filepath.Dir(path), 0o755))
+				require.NoError(t, os.WriteFile(path, []byte(content), 0o644))
+			}
+			if tc.stage {
+				runGit(t, root, "add", ".")
+			}
+			requireCheckoutChanged(t, root, tc.changed)
+		})
+	}
+}
+
+// requireCheckoutChanged asks both readers of git status whether root has
+// uncommitted changes.
+func requireCheckoutChanged(t *testing.T, root string, want bool) {
+	t.Helper()
+	head, err := gitcmd.Output(t.Context(), root, "rev-parse", "HEAD")
+	require.NoError(t, err)
+
+	sha, dirty := repoHeadAndDirty(root)
+	assert.Equal(t, head, sha)
+	assert.Equal(t, want, dirty, "the index's freshness stamp")
+
+	sha, clean, proved := claimedBaseWorkingTreeState(t.Context(), root)
+	assert.Equal(t, head, sha)
+	assert.True(t, proved, "the claimed base could not read git status")
+	assert.Equal(t, want, !clean, "the claimed base")
+}
+
+// Both readers are asked at the moment that matters: after a starting watcher
+// has written its probe file and before it removes it.
+func TestCheckoutStaysCleanWhileTheWatcherStarts(t *testing.T) {
+	root := probeFileCheckout(t)
+	idx := newTestIndexer(graph.New())
+	idx.SetRootPath(root)
+	w, err := NewWatcher(idx, config.WatchConfig{Enabled: false, DebounceMs: 10}, zap.NewNop())
+	require.NoError(t, err)
+	w.startupBarrierMode = startupBarrierProbeConfirm
+
+	var backend *controllableBackend
+	w.newBackendWithReady = func(ready chan struct{}, _ ...fswatcher.WatcherOpt) (fswatcher.Watcher, error) {
+		backend = newControllableBackend(func(ctx context.Context) error {
+			close(ready)
+			<-ctx.Done()
+			return ctx.Err()
+		})
+		return backend, nil
+	}
+	asked := false
+	w.confirmProbeWritten = func(probe string) {
+		if !asked {
+			asked = true
+			status, err := gitcmd.Output(t.Context(), root, "--no-optional-locks", "status", "--porcelain")
+			assert.NoError(t, err)
+			assert.Equal(t, "?? "+filepath.Base(probe), status, "git has to list the probe file here")
+			requireCheckoutChanged(t, root, false)
+		}
+		backend.events <- fswatcher.WatchEvent{Path: probe, Types: []fswatcher.EventType{fswatcher.EventCreate}}
+	}
+
+	require.NoError(t, w.Start([]string{root}))
+	t.Cleanup(func() { _ = w.Stop() })
+	assert.True(t, asked, "the watcher wrote no probe file")
+	assert.Equal(t, WatchModeLive, w.WatchStatus().Mode)
+}
EOF_PATCH
git apply --check "$T/fix.patch" 2>&1 | head -5
git apply "$T/fix.patch" || git apply --ignore-whitespace "$T/fix.patch" || { echo "RESULT $OS, the change applies: FAIL"; exit 1; }
git diff --stat
result() { echo "RESULT $OS, $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -v "${FLAGS[@]}" "$@" > "$T/out.txt" 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' "$T/out.txt")
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' "$T/out.txt") skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed, $((SECONDS-t)) s"; grep -E '^ *--- FAIL|^FAIL|panic:' "$T/out.txt" | head -40; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|^[^ ]+\.go:[0-9]+:[0-9]+:' "$T/out.txt" | cut -c1-600 | head -300; fi
}
red() { # name: the new tests have to compile and at least one has to fail
  go test -v -count=1 "${FLAGS[@]}" $X -run "$NEW" > "$T/out.txt" 2>&1; local rc=$?
  if grep -q '\[build failed\]\|\[setup failed\]' "$T/out.txt"; then result "$1" "FAIL, does not compile"; grep -E '\.go:[0-9]+' "$T/out.txt" | head -10
  elif [ $rc = 0 ]; then result "$1" "FAIL, no test notices it"
  else result "$1" "PASS, noticed by: $(grep -oE -- '--- FAIL: [^ ]+' "$T/out.txt" | cut -c11- | sort -u | tr '\n' ' ')"; fi
}
step "vet"
if [ $OS = Linux ]; then
  for tags in "" "gortex_indexer_sharded gortex_indexer_shard1" "gortex_indexer_sharded gortex_indexer_shard2"; do
    go vet -tags "$tags" $X > "$T/vet.txt" 2>&1 && result "vet [${tags}]" PASS || { result "vet [${tags}]" FAIL; head -40 "$T/vet.txt"; }
  done
else go vet $X > "$T/vet.txt" 2>&1 && result vet PASS || { result vet FAIL; head -40 "$T/vet.txt"; }; fi
step "the new tests"
green "the new tests, five times" 55 -count=5 $X -run "$NEW"
grep -E '^ *--- (PASS|SKIP)' "$T/out.txt" | sort | uniq -c | sort -rn | head -14
step "their neighbours"
green "the neighbours" 60 -count=1 -timeout 60m $X -run 'RepoHeadAndDirty|GitProbe|ClaimedBase|ClaimedDedicated|DedicatedBase|InitialBase|InitialCopy|BaseCopy|IndexState|Provenance|DeferredEnrich|EnrichResume|WatcherStart|StartupBarrier|WatcherProbe|ProbeMarker'
if [ $OS = Linux ]; then
  step "lint"
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout 20m --new-from-rev HEAD $X/... > "$T/lint.txt" 2>&1 && result lint "PASS, $(tail -1 "$T/lint.txt")" || { result lint FAIL; tail -40 "$T/lint.txt"; }
  step "without the change"
  mkdir -p "$T/good"; cp $X/index_state.go $X/builder_dedicated_claimed.go "$T/good/"
  git show HEAD:internal/indexer/index_state.go > $X/index_state.go; git show HEAD:internal/indexer/builder_dedicated_claimed.go > $X/builder_dedicated_claimed.go
  red "without the change the tests fail"
  cat > "$T/change.py" <<'PY'
import pathlib, sys
old_way = """	status, err := gitcmd.Output(%s, "--no-optional-locks", "status", "--porcelain")
	changed := status != ""
"""
changes = {
    'the stamp counts the file again': ('index_state.go', '	changed, err := workingTreeChanged(ctx, rootAbs)\n', old_way % 'ctx, rootAbs'),
    'the claimed base counts the file again': ('builder_dedicated_claimed.go', '	changed, err := workingTreeChanged(probe, rootPath)\n', old_way % 'probe, rootPath'),
    'a directory of that name is left out too': ('index_state.go', '(!untracked || strings.Contains(probe, "/"))', '(!untracked || probe == "never")'),
    'the marker is looked for anywhere in the line': ('index_state.go', 'probe, untracked := strings.CutPrefix(line, "?? "+probeMarker)', 'probe, untracked := "", strings.Contains(line, probeMarker)'),
    'only the first line is read': ('index_state.go', 'for line := range strings.SplitSeq(status, "\\n") {', 'for _, line := range strings.SplitN(status, "\\n", 2)[:1] {'),
    'every untracked file in the root is left out': ('index_state.go', 'strings.CutPrefix(line, "?? "+probeMarker)', 'strings.CutPrefix(line, "?? ")'),
}
if len(sys.argv) == 1:
    print('\n'.join(changes))
    sys.exit()
name, old, new = changes[sys.argv[1]]
path = pathlib.Path('internal/indexer') / name
text = path.read_text()
if text.count(old) != 1:
    sys.exit(f'{sys.argv[1]}: {text.count(old)} places')
path.write_text(text.replace(old, new))
PY
  python3 "$T/change.py" > "$T/names.txt"
  while IFS= read -r name; do
    cp "$T/good/"*.go $X/; python3 "$T/change.py" "$name" && red "deliberate error: $name" || bad=1
  done < "$T/names.txt"
  cp "$T/good/"*.go $X/; git diff --stat | tail -1
fi
step "end, code $bad"; exit $bad
