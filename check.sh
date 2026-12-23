#!/bin/bash
# Checks two changes: a rebind waits out the store's own index build, and a
# startup resolve pass is repeated right after a refused write.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
BASE=746e96d19785d982e2910d4c55bfa7d06675ab7d
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
STORE=internal/graph/store_sqlite
OUT=$RUNNER_TEMP/out; mkdir -p "$OUT"
failed=0
say() { echo "RESULT $*"; }
clock() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }
# passes <what> <command...>: the command has to succeed.
passes() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "ok   $what ($(clock)): $(grep -c '^ *--- PASS' "$OUT/last.txt") passed, $(tail -n 1 "$OUT/last.txt" | cut -c1-120)"
  else say "BAD  $what ($(clock))"; failed=1; grep -nE '^ *--- FAIL|^panic|DATA RACE|_test.go:[0-9]+:|\.go:[0-9]+:[0-9]+:' "$OUT/last.txt" | head -n 40; echo ...; tail -n 60 "$OUT/last.txt" | cut -c1-600; fi
}
# breaks <what> <command...>: the command has to fail in a test, not in the build.
breaks() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "BAD  $what ($(clock)): passes without it"; failed=1
  elif grep -q '^ *--- FAIL' "$OUT/last.txt"; then say "ok   $what ($(clock)): fails without it"
  else say "BAD  $what ($(clock)): no test failed"; failed=1; tail -n 40 "$OUT/last.txt"; fi
  grep -E '^ *--- (FAIL|PASS)' "$OUT/last.txt" | sort | uniq -c | head -n 30
}

compile_and_store() {
  local files; mapfile -t files < <(git diff --name-only --diff-filter=d "$BASE" HEAD -- '*.go')
  printf 'changed: %s\n' "${files[@]}"
  local unformatted; unformatted=$(gofmt -s -l "${files[@]}")
  if [ -z "$unformatted" ]; then say "ok   gofmt"; else say "BAD  gofmt $unformatted"; gofmt -s -d "${files[@]}"; failed=1; fi

  passes "the new store test, 30 times" go test "${RACE[@]}" -v -count=30 -timeout=20m -run '^TestRebindOutlastsTheStoresOwnIndexBuild$' ./$STORE
  sed -i 's/if err == nil || !outlastIndexBuild || g.indexBuildUntil.Load() < started {/if err == nil || !outlastIndexBuild || started > 0 {/' $STORE/write_gate.go
  git diff --stat; breaks "the longer wait" go test "${RACE[@]}" -v -count=1 -run '^TestRebindOutlastsTheStoresOwnIndexBuild$' ./$STORE; git checkout -q -- $STORE
  for file in lazy_graph_indexes.go dense_index_repair.go bulk_load.go; do
    sed -i '/defer s.writeMu.beginIndexBuild()()/d' $STORE/$file
    git diff --stat; breaks "the mark in $file" go test "${RACE[@]}" -v -count=1 -run '^TestRebindOutlastsTheStoresOwnIndexBuild$' ./$STORE; git checkout -q -- $STORE
  done
  passes "related store tests" go test "${RACE[@]}" -v -count=1 -timeout=40m -run 'Reindex|LazyIndex|LazyGraph|KindGeneration|FileGeneration|DenseIndex|Bulk|WriteGate|WriterGate|Busy|Planner|Maintenance|Checkpoint|GoModule' ./$STORE
  for half in 1 2; do
    passes "indexer half $half compiles" go test "${RACE[@]}" -tags "gortex_indexer_sharded,gortex_indexer_shard$half" -c -o "$OUT/indexer$half.test" ./internal/indexer/
  done
  passes "go vet" go vet "${RACE[@]}" ./$STORE ./internal/resolver ./cmd/gortex
  for half in 1 2; do
    passes "go vet, indexer half $half" go vet "${RACE[@]}" -tags "gortex_indexer_sharded,gortex_indexer_shard$half" ./internal/indexer/
  done
  local url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
  (mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
    grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
  GOFLAGS="${RACE[*]}" passes "golangci-lint" "$OUT/lint/golangci-lint" run --timeout=20m ./$STORE/ ./cmd/gortex/
  for half in 1 2; do
    passes "refused writes in the indexer, half $half" bash -c "cd internal/indexer && '$OUT/indexer$half.test' -test.v -test.timeout=25m -test.run 'Refus|RetryBacklog|PreEnrich|PendingRetry|StartupResolve|PointRetry|PerRepoIndexerResolver|LazyIndex|IndexBuild'"
  done
}

daemon() {
  passes "the daemon's tests compile" go test "${RACE[@]}" -c -o "$OUT/daemon.test" ./cmd/gortex
  passes "the new daemon tests, 5 times" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.count=5 -test.timeout=20m -test.run '^(TestRefusedStartupWriteLeavesTheSameGraph|TestWarmupCompletionAfterResolveFailure)$'"
  cp "$WORK"/every_refusal_test.go cmd/gortex/every_refusal_for_check_test.go
  passes "every single batch refused once" go test "${RACE[@]}" -v -count=1 -timeout=40m -run '^TestEveryRefusalForCheck$' ./cmd/gortex
  grep -E 'REFUSAL|only in' "$OUT/last.txt" | cut -c1-400 | head -n 400
  rm cmd/gortex/every_refusal_for_check_test.go
  python3 - <<'EOF'
p = 'cmd/gortex/daemon_warmup_completion.go'
s = open(p).read()
assert s.count('\treturn pass(ctx)\n') == 1
open(p, 'w').write(s.replace('\treturn pass(ctx)\n', '\treturn err\n'))
EOF
  git diff --stat; breaks "the repeated pass" go test "${RACE[@]}" -v -count=1 -timeout=20m -run '^(TestRefusedStartupWriteLeavesTheSameGraph|TestWarmupCompletionAfterResolveFailure)$' ./cmd/gortex
  grep -A12 'Error:' "$OUT/last.txt" | cut -c1-700 | head -n 60; git checkout -q -- cmd/gortex
  passes "related daemon tests" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.timeout=40m -test.run 'Warmup|Startup|Refused|DaemonHealth|Readiness'"
  passes "related resolver tests" go test "${RACE[@]}" -v -count=1 -timeout=30m -run 'Refus|Retry|Guard|Placeholder|Reindex' ./internal/resolver
}

# compare <name> <a> <b>: nodes and links that only one of two starts has.
compare() {
  local what=$1 a=$OUT/$2/graph.txt b=$OUT/$3/graph.txt
  LC_ALL=C comm -23 "$a" "$b" >"$OUT/only-a.txt"; LC_ALL=C comm -13 "$a" "$b" >"$OUT/only-b.txt"
  say "$what: $(wc -l <"$a") lines and $(wc -l <"$b"), only in $2: $(wc -l <"$OUT/only-a.txt"), only in $3: $(wc -l <"$OUT/only-b.txt")"
  for side in a b; do
    echo "  only in $([ $side = a ] && echo "$2" || echo "$3"), by kind and origin:"
    awk -F'\t' '{print $1, $2, $7}' "$OUT/only-$side.txt" | sort | uniq -c | sort -rn | head -n 25
    shuf -n 12 --random-source=<(yes) "$OUT/only-$side.txt" | cut -c1-420
  done
}

large_module() {
  local module repo; module=$(go list -m -f '{{.Dir}}' golang.org/x/tools); [ -d "$module" ] || { go mod download golang.org/x/tools; module=$(go list -m -f '{{.Dir}}' golang.org/x/tools); }
  repo=$RUNNER_TEMP/repo/tools; mkdir -p "$(dirname "$repo")"; cp -r "$module" "$repo"; chmod -R u+w "$repo"; (cd "$repo" && go mod download && go build ./... 2>&1 | tail -n 3)
  echo "repository: $(find "$repo" -name '*.go' | wc -l) Go files"
  cp "$WORK"/cold_start_test.go cmd/gortex/cold_start_for_check_test.go
  passes "build with the change" go test "${RACE[@]}" -c -o "$OUT/new.test" ./cmd/gortex
  git worktree add -q "$RUNNER_TEMP/base" "$BASE"; cp "$WORK"/cold_start_test.go "$RUNNER_TEMP/base/cmd/gortex/cold_start_for_check_test.go"
  passes "build without the change" bash -c "cd '$RUNNER_TEMP/base' && go test ${RACE[*]} -c -o '$OUT/old.test' ./cmd/gortex"
  start() { # <name> <binary> <refused batch>
    (cd cmd/gortex && CHECK_REPO=$repo CHECK_OUT=$OUT/$1 CHECK_REFUSE=$3 "$OUT/$2.test" -test.v -test.timeout=60m -test.run '^TestColdStartForCheck$') >"$OUT/$1.txt" 2>&1 || { say "BAD  start $1"; failed=1; tail -n 40 "$OUT/$1.txt"; }
    grep '^RESULT' "$OUT/$1.txt" | sed "s/^RESULT/RESULT $1 ($(clock)):/"
    LC_ALL=C sort -o "$OUT/$1/graph.txt" "$OUT/$1/graph.txt"
  }
  start normal new 0
  start normal-again new 0
  compare "two normal starts" normal normal-again
  local ready; ready=$(sed -n 's/.* ready_batches=\([0-9]*\).*/\1/p' "$OUT/normal.txt" | head -n 1)
  start refused new $((ready / 2))
  compare "refused in the middle, with the change" normal refused
  start refused-old old $((ready / 2))
  compare "refused in the middle, without the change" normal refused-old
  start refused-first new 1
  compare "first batch refused, with the change" normal refused-first
  for name in normal refused refused-old; do
    echo "steps of $name"
    jq -r 'select(.msg | test("warmup phase done|warmup step complete|master.ResolveAll|cross-repo|dataflow|refused|retry|incomplete|enrichment complete|backlog|refus|end_batch|released mutation")) | [(.ts|tostring), .msg, (.phase // .step // ""), ((.elapsed // .held // "")|tostring), ((.pending_scanned // "")|tostring), (.error // "")] | @tsv' "$OUT/$name/log.json" | awk -F'\t' '$4 == "" || $4 > 0.3' | cut -c1-260 | head -n 60
  done
}

WORK=$RUNNER_TEMP/work; mkdir -p "$WORK"
cat >"$WORK/cold_start_test.go" <<'EOF'
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/contracts"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/graph/store_sqlite"
	"github.com/zzet/gortex/internal/indexer"
	"github.com/zzet/gortex/internal/parser"
	"github.com/zzet/gortex/internal/parser/languages"
	"github.com/zzet/gortex/internal/semantic"
	"github.com/zzet/gortex/internal/semantic/goanalysis"
)

type oneRefusalStore struct {
	*store_sqlite.Store
	refuse  int64
	scanned atomic.Bool
	batches atomic.Int64
}

func (s *oneRefusalStore) BeginUnresolvedEdgeScan(ctx context.Context) (graph.UnresolvedEdgeScan, error) {
	s.scanned.Store(true)
	return s.Store.BeginUnresolvedEdgeScan(ctx)
}

func (s *oneRefusalStore) ReindexEdges(batch []graph.EdgeReindex) { s.ReindexEdgesApplied(batch) }

func (s *oneRefusalStore) ReindexEdgesApplied(batch []graph.EdgeReindex) bool {
	return s.ReindexEdgesTryApplied(batch, 0)
}

func (s *oneRefusalStore) ReindexEdgesTryApplied(batch []graph.EdgeReindex, maxWait time.Duration) bool {
	if len(batch) > 0 && s.scanned.Load() && s.batches.Add(1) == s.refuse {
		return false
	}
	return s.Store.ReindexEdgesTryApplied(batch, maxWait)
}

// One cold start with the compiler check, as the daemon runs it, and with the
// later retry when the startup resolve failed.
func TestColdStartForCheck(t *testing.T) {
	repo, out := os.Getenv("CHECK_REPO"), os.Getenv("CHECK_OUT")
	if repo == "" || out == "" {
		t.Skip("CHECK_REPO and CHECK_OUT are not set")
	}
	refuse, _ := strconv.ParseInt(os.Getenv("CHECK_REFUSE"), 10, 64)
	t.Setenv("GORTEX_PARSER_ISOLATION", "0")
	require.NoError(t, os.MkdirAll(out, 0o755))
	logFile, err := os.Create(filepath.Join(out, "log.json"))
	require.NoError(t, err)
	defer func() { _ = logFile.Close() }()
	logger := zap.New(zapcore.NewCore(zapcore.NewJSONEncoder(zap.NewProductionEncoderConfig()), zapcore.AddSync(logFile), zap.InfoLevel))

	dir := t.TempDir()
	backend, err := store_sqlite.Open(filepath.Join(dir, "store.sqlite"))
	require.NoError(t, err)
	defer func() { require.NoError(t, backend.Close()) }()
	store := &oneRefusalStore{Store: backend, refuse: refuse}
	cm, err := config.NewConfigManager(filepath.Join(dir, "config.yaml"))
	require.NoError(t, err)
	require.NoError(t, cm.Global().AddRepo(config.RepoEntry{Path: repo}))
	reg := parser.NewRegistry()
	languages.RegisterAll(reg)
	idx := indexer.New(store, reg, config.Default().Index, logger)
	mi := indexer.NewMultiIndexer(store, reg, idx.Search(), cm, logger)
	defer func() { require.NoError(t, mi.Close(context.Background())) }()
	manager := semantic.NewManager(semantic.Config{Enabled: true, TimeoutSeconds: 3600}, logger)
	provider := goanalysis.NewProvider(goanalysis.ModeTypeCheck, false, logger)
	require.True(t, provider.Available())
	manager.RegisterProvider(provider)
	contracts.SetBindingResolver(provider)
	mi.SetSemanticManager(manager)

	state := &daemonState{graph: store, indexer: idx, multiIndexer: mi, configManager: cm}
	controller := &realController{graph: store}
	started := time.Now()
	var ready time.Duration
	var readyBatches int64
	mw, warmup := warmupDaemonState(state, logger, sync.OnceFunc(func() {
		ready, readyBatches = time.Since(started), store.batches.Load()
	}))
	total := time.Since(started)
	require.NotNil(t, warmup)
	if mw != nil {
		require.NoError(t, mw.Stop())
	}
	late := time.Duration(0)
	startErr := warmup.resolveErr
	if startErr != nil {
		began := time.Now()
		retryWarmupCatchup(context.Background(), state, controller, logger, warmup, started, []time.Duration{0})
		late = time.Since(began)
		require.True(t, controller.IsEnriched(), "the later retry must succeed")
	}
	fmt.Printf("RESULT refused_batch=%d ready_batches=%d batches=%d ready=%s start=%s resolve=%s enrich=%s global_resolve=%s end_batch=%s late_retry=%s startup_error=%v\n",
		refuse, readyBatches, store.batches.Load(), ready.Round(time.Millisecond), total.Round(time.Millisecond), warmup.resolve.Round(time.Millisecond),
		warmup.enrich.Round(time.Millisecond), warmup.globalResolve.Round(time.Millisecond), warmup.endBatch.Round(time.Millisecond), late.Round(time.Millisecond), startErr)

	file, err := os.Create(filepath.Join(out, "graph.txt"))
	require.NoError(t, err)
	w := bufio.NewWriterSize(file, 1<<20)
	meta := func(m map[string]any) string {
		b, err := json.Marshal(m)
		if err != nil {
			return fmt.Sprint(m)
		}
		return string(b)
	}
	for _, n := range store.AllNodes() {
		fmt.Fprintf(w, "node\t%s\t%s\t%s\t%s\t%d\t%d\t%s\n", n.Kind, n.ID, n.Name, n.FilePath, n.StartLine, n.EndLine, meta(n.Meta))
	}
	for _, e := range store.AllEdges() {
		fmt.Fprintf(w, "link\t%s\t%s\t%s\t%s\t%d\t%s\t%g\t%s\t%t\t%s\n", e.Kind, e.From, e.To, e.FilePath, e.Line, e.Origin, e.Confidence, e.ConfidenceLabel, e.CrossRepo, meta(e.Meta))
	}
	require.NoError(t, w.Flush())
	require.NoError(t, file.Close())
}
EOF
cat >"$WORK/every_refusal_test.go" <<'EOF'
package main

import (
	"fmt"
	"testing"

	"github.com/stretchr/testify/require"
)

// Refuses every batch of a small start once, one start per batch.
func TestEveryRefusalForCheck(t *testing.T) {
	t.Setenv("GORTEX_PARSER_ISOLATION", "0")
	t.Setenv("GORTEX_RESOLVE_CHUNK_SIZE", "16")
	repo := writeShelfRepository(t)
	want := runColdStart(t, repo, 0)
	require.NoError(t, want.warmup.resolveErr)
	fmt.Printf("REFUSAL none: %d lines, references queryable after %d batches\n", len(want.graph), want.readyBatches)
	const repeating = "daemon: the store refused a write of a startup resolve pass; repeating the pass"
	quiet := 0
	for refuse := int64(1); quiet < 8 && refuse < 200; refuse++ {
		got := runColdStart(t, repo, refuse)
		repeats := got.logs.FilterMessage(repeating).Len()
		missing, extra := onlyIn(want.graph, got.graph), onlyIn(got.graph, want.graph)
		fmt.Printf("REFUSAL %d: repeated %d, missing %d, extra %d, error %v\n", refuse, repeats, len(missing), len(extra), got.warmup.resolveErr)
		for i, line := range missing {
			if i < 6 {
				fmt.Printf("  only in the normal start: %s\n", line)
			}
		}
		for i, line := range extra {
			if i < 6 {
				fmt.Printf("  only in the refused start: %s\n", line)
			}
		}
		if repeats == 0 {
			quiet++
		} else {
			quiet = 0
		}
		if len(missing)+len(extra) > 0 || got.warmup.resolveErr != nil {
			t.Errorf("batch %d: the graph differs", refuse)
		}
	}
}
EOF

case $PART in
1) compile_and_store ;;
2) daemon ;;
3) large_module ;;
esac
say "end of part $PART after $(clock), failed=$failed"
exit $failed
