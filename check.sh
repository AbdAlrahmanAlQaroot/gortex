#!/bin/bash
# Benchmark check for the symbol document counter. Runs in a full clone at the
# branch head (HEAD is the check commit on top of it). It drops one test file
# into the store package and runs four steps, each with its own time limit:
#   1. trigger cost: one repository's symbol documents written with and
#      without the document triggers, alternating, and one save of a file
#      with many symbols;
#   2. count correctness after saves, deletes, generation copies, flattens,
#      a retire, a repair, and writes by a binary without the counter;
#   3. the one-time reseed and the document count, normal size;
#   4. the same at 10x size.
# Run it with one part; the four steps run in order (about 40 minutes in all
# on 4 CPUs and 16 GB).
set -euo pipefail
export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g -fno-strict-aliasing}" CGO_CXXFLAGS="${CGO_CXXFLAGS:--O2 -g -fno-strict-aliasing}"
[ "${PART:-1}" = 1 ] || { echo "one part only; part ${PART} has nothing to do"; exit 0; }
echo "branch head $(git rev-parse HEAD^)"
pkg=internal/graph/store_sqlite
grep -q 'symbolFTSCountsTable' $pkg/row_counters.go || { echo "the branch has no document counter; nothing to check"; exit 1; }
cat > $pkg/zz_check_symbol_doc_counts_test.go <<'GO_EOF'
package store_sqlite

import (
	"bytes"
	"context"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

// Benchmark checks for the symbol document counter. They run only when
// CHECK_PHASE is set: cost, correctness or reseed.

var checkDocTriggers = []string{
	symbolFTSCountsTable + "_insert",
	symbolFTSCountsTable + "_delete",
	symbolFTSCountsTable + "_move",
}

func checkDocEnvInt(name string, fallback int) int {
	if v, err := strconv.Atoi(os.Getenv(name)); err == nil && v > 0 {
		return v
	}
	return fallback
}

func checkDocMedianMS(d []time.Duration) string {
	if len(d) == 0 {
		return "n/a"
	}
	d = append([]time.Duration(nil), d...)
	sort.Slice(d, func(i, j int) bool { return d[i] < d[j] })
	m := d[len(d)/2]
	if len(d)%2 == 0 {
		m = (d[len(d)/2-1] + d[len(d)/2]) / 2
	}
	return strconv.FormatFloat(float64(m)/float64(time.Millisecond), 'f', 2, 64)
}

func checkDocExec(t *testing.T, s *Store, query string, args ...any) {
	t.Helper()
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if _, err := s.writerDB.Exec(query, args...); err != nil {
		t.Fatalf("%s: %v", query, err)
	}
}

// checkDocCountsEqual compares SymbolFTSCount with an exact count at every
// generation that has documents or a counter row, and runs the drift check.
func checkDocCountsEqual(t *testing.T, s *Store, step string) bool {
	t.Helper()
	rows, err := s.db.Query(`SELECT view_gen FROM symbol_fts_rowid GROUP BY view_gen
UNION SELECT view_gen FROM ` + symbolFTSCountsTable)
	if err != nil {
		t.Fatal(err)
	}
	var gens []int64
	for rows.Next() {
		var g int64
		if err := rows.Scan(&g); err != nil {
			t.Fatal(err)
		}
		gens = append(gens, g)
	}
	_ = rows.Close()
	ok := true
	for _, g := range gens {
		var exact int
		if err := s.db.QueryRow(`SELECT count(*) FROM symbol_fts_rowid WHERE view_gen = ?`, g).Scan(&exact); err != nil {
			t.Fatal(err)
		}
		got, err := s.AtGeneration(g).SymbolFTSCount()
		if err != nil {
			t.Fatal(err)
		}
		if got != exact {
			fmt.Printf("MISMATCH %s: generation %d counter %d, exact %d\n", step, g, got, exact)
			ok = false
		}
	}
	check, err := s.CheckRowCounters(context.Background(), false)
	if err != nil {
		t.Fatal(err)
	}
	if !check.Ready || len(check.Drift) > 0 {
		fmt.Printf("MISMATCH %s: ready %t, drift %+v\n", step, check.Ready, check.Drift)
		ok = false
	}
	fmt.Printf("INFO correctness %s: generations %v, counts equal %t\n", step, gens, ok)
	return ok
}

func checkDocNodes(repo string, n, perFile int) []*graph.Node {
	nodes := make([]*graph.Node, n)
	for i := range nodes {
		file := fmt.Sprintf("%s/pkg%03d/file%05d.go", repo, (i/perFile)%300, i/perFile)
		nodes[i] = &graph.Node{ID: file + "::Sym" + strconv.Itoa(i), Kind: graph.KindFunction, Name: "Sym" + strconv.Itoa(i), FilePath: file, RepoPrefix: repo}
	}
	return nodes
}

func checkDocItemsFor(nodes []*graph.Node, tokens string) []graph.SymbolFTSItem {
	items := make([]graph.SymbolFTSItem, len(nodes))
	for i, n := range nodes {
		items[i] = graph.SymbolFTSItem{NodeID: n.ID, Tokens: tokens + " " + strings.ToLower(n.Name)}
	}
	return items
}

func checkDocReplace(t *testing.T, s *Store, repo string, items []graph.SymbolFTSItem) {
	t.Helper()
	err := s.ReplaceSymbolFTS(repo, func(emit func([]graph.SymbolFTSItem) error) error {
		for start := 0; start < len(items); start += 2000 {
			if err := emit(items[start:min(len(items), start+2000)]); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestCheckSymbolDocCounters(t *testing.T) {
	switch os.Getenv("CHECK_PHASE") {
	case "cost":
		checkDocTriggerCost(t)
	case "correctness":
		checkDocCorrectness(t)
	case "reseed":
		checkDocReseed(t)
	default:
		t.Skip("CHECK_PHASE is not set")
	}
}

// checkDocTriggerCost writes the symbol documents of one repository on a fresh
// store with the counter triggers and with them dropped (the trigger set of
// the main base), alternating, and times one save of a file with many symbols.
func checkDocTriggerCost(t *testing.T) {
	t.Setenv("GORTEX_SQLITE_LAZY_INDEXES", "off")
	docs := checkDocEnvInt("CHECK_DOCS", 100_000)
	bigFile := checkDocEnvInt("CHECK_FILE_SYMBOLS", 500)
	rounds := checkDocEnvInt("CHECK_ROUNDS", 8)
	saves := 20
	dir := t.TempDir()
	type arm struct{ full, save, reinsert []time.Duration }
	arms := map[bool]*arm{true: {}, false: {}}
	ok := true
	for r := 0; r < rounds; r++ {
		order := []bool{true, false}
		if r%4 == 1 || r%4 == 2 {
			order = []bool{false, true}
		}
		for _, with := range order {
			path := filepath.Join(dir, fmt.Sprintf("cost-%d-%t.sqlite", r, with))
			s, err := Open(path)
			if err != nil {
				t.Fatal(err)
			}
			nodes := checkDocNodes("repo", docs, 40)
			big := make([]*graph.Node, bigFile)
			for i := range big {
				big[i] = &graph.Node{ID: "repo/big/huge.go::Big" + strconv.Itoa(i), Kind: graph.KindFunction,
					Name: "Big" + strconv.Itoa(i), FilePath: "repo/big/huge.go", RepoPrefix: "repo"}
			}
			s.AddBatch(append(nodes, big...), nil)
			if err := s.EnsureRowCounters(context.Background()); err != nil {
				t.Fatal(err)
			}
			if !with {
				for _, name := range checkDocTriggers {
					checkDocExec(t, s, `DROP TRIGGER `+name)
				}
			}
			a := arms[with]
			start := time.Now()
			checkDocReplace(t, s, "repo", checkDocItemsFor(append(nodes, big...), "first"))
			a.full = append(a.full, time.Since(start))
			for k := 0; k < saves; k++ {
				items := checkDocItemsFor(big, "save"+strconv.Itoa(k))
				start = time.Now()
				if err := s.BatchUpsertSymbolFTS(items); err != nil {
					t.Fatal(err)
				}
				a.save = append(a.save, time.Since(start))
			}
			ids := make([]string, len(big))
			for i, n := range big {
				ids[i] = n.ID
			}
			for k := 0; k < 5; k++ {
				start = time.Now()
				if err := s.BatchDeleteSymbolFTS(ids); err != nil {
					t.Fatal(err)
				}
				if err := s.BatchUpsertSymbolFTS(checkDocItemsFor(big, "again"+strconv.Itoa(k))); err != nil {
					t.Fatal(err)
				}
				a.reinsert = append(a.reinsert, time.Since(start))
			}
			if with && !checkDocCountsEqual(t, s, fmt.Sprintf("cost round %d", r)) {
				ok = false
			}
			if err := s.Close(); err != nil {
				t.Fatal(err)
			}
			_ = os.Remove(path)
			_ = os.Remove(path + "-wal")
			_ = os.Remove(path + "-shm")
		}
	}
	pct := func(with, without []time.Duration) string {
		w, _ := strconv.ParseFloat(checkDocMedianMS(with), 64)
		o, _ := strconv.ParseFloat(checkDocMedianMS(without), 64)
		if o == 0 {
			return "n/a"
		}
		return fmt.Sprintf("%+.1f%%", (w/o-1)*100)
	}
	yes := map[bool]string{true: "yes", false: "no"}[ok]
	fmt.Printf("RESULT trigger cost, write %d documents of one repository: without %s ms, with %s ms (%s), counts equal %s\n",
		docs+bigFile, checkDocMedianMS(arms[false].full), checkDocMedianMS(arms[true].full), pct(arms[true].full, arms[false].full), yes)
	fmt.Printf("RESULT trigger cost, save one file of %d symbols: without %s ms, with %s ms (%s), counts equal %s\n",
		bigFile, checkDocMedianMS(arms[false].save), checkDocMedianMS(arms[true].save), pct(arms[true].save, arms[false].save), yes)
	fmt.Printf("RESULT trigger cost, delete and re-add one file of %d symbols: without %s ms, with %s ms (%s), counts equal %s\n",
		bigFile, checkDocMedianMS(arms[false].reinsert), checkDocMedianMS(arms[true].reinsert), pct(arms[true].reinsert, arms[false].reinsert), yes)
	if !ok {
		t.Fatal("the document counter disagreed with the exact count")
	}
}

// checkDocCorrectness runs the counter through saves, deletes, a generation
// copy, a one-shot and a stepped flatten, a publish and retire, a repair, and
// a store an older binary wrote to while the new triggers were in place.
func checkDocCorrectness(t *testing.T) {
	t.Setenv("GORTEX_SQLITE_LAZY_INDEXES", "off")
	ctx := context.Background()
	ok := true
	step := func(s *Store, name string) {
		if !checkDocCountsEqual(t, s, name) {
			ok = false
		}
	}

	store := openCatalogStore(t)
	seedGenerationZero(t, store, copyFixtureRepo, 400, 800)
	if err := store.EnsureRowCounters(ctx); err != nil {
		t.Fatal(err)
	}
	step(store, "seeded")
	chain := foldChain(t, store, 3000)
	step(store, "chain written")
	oneShot := reservedGeneration(t, store, "one-shot")
	if _, err := store.FlattenGenerationChain(ctx, chain, oneShot); err != nil {
		t.Fatal(err)
	}
	step(store, "one-shot flatten")
	stepped := reservedGeneration(t, store, "stepped")
	smallFoldSteps(t)
	fold, err := store.BeginChainFold(ctx, ChainFoldRequest{Chain: chain, To: stepped, Owner: "check"})
	if err != nil {
		t.Fatal(err)
	}
	runFold(t, fold, nil)
	step(store, "stepped flatten")
	whole := reservedGeneration(t, store, "whole")
	if _, err := store.CopyGenerationPayloadWhole(ctx, chain[0], whole); err != nil {
		t.Fatal(err)
	}
	step(store, "whole copy")
	repoCopy := reservedGeneration(t, store, "repo-copy")
	if _, err := store.CopyPayloadGeneration(ctx, 0, repoCopy, copyFixtureRepo); err != nil {
		t.Fatal(err)
	}
	step(store, "repository copy")
	base := store.AtGeneration(0)
	nodes := checkDocNodes("extra", 300, 30)
	base.AddBatch(nodes, nil)
	if err := base.BatchUpsertSymbolFTS(checkDocItemsFor(nodes, "one")); err != nil {
		t.Fatal(err)
	}
	if err := base.BatchUpsertSymbolFTS(checkDocItemsFor(nodes[:150], "two")); err != nil {
		t.Fatal(err)
	}
	ids := make([]string, 0, 100)
	for _, n := range nodes[100:200] {
		ids = append(ids, n.ID)
	}
	if err := base.BatchDeleteSymbolFTS(ids); err != nil {
		t.Fatal(err)
	}
	checkDocReplace(t, base, "extra", checkDocItemsFor(nodes[:250], "three"))
	step(store, "saves, deletes and a repository rebuild")
	for _, g := range []int64{oneShot, stepped, whole, repoCopy} {
		if err := store.RetirePayloadGeneration(ctx, g, nil); err != nil {
			fmt.Printf("INFO correctness: retire of reserved generation %d refused: %v\n", g, err)
		}
	}
	step(store, "retire of the reserved generations")

	// A published generation with documents, retired.
	pstore, gid, handle := beginManifestGeneration(t)
	if err := pstore.EnsureRowCounters(ctx); err != nil {
		t.Fatal(err)
	}
	gnodes := checkDocNodes("repo", 200, 20)
	handle.AddBatch(gnodes, nil)
	if err := handle.BatchUpsertSymbolFTS(checkDocItemsFor(gnodes, "gen")); err != nil {
		t.Fatal(err)
	}
	step(pstore, "derived generation written")
	if err := pstore.PublishPayloadGeneration(ctx, gid, 7000); err != nil {
		t.Fatal(err)
	}
	if err := pstore.RetirePayloadGeneration(ctx, gid, nil); err != nil {
		t.Fatal(err)
	}
	step(pstore, "published generation retired")

	// Repair through the exact check.
	checkDocExec(t, store, `UPDATE `+symbolFTSCountsTable+` SET docs = docs + 5 WHERE view_gen = 0`)
	check, err := store.CheckRowCounters(ctx, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(check.Drift) == 0 || !check.Repaired {
		fmt.Printf("MISMATCH repair: drift %+v repaired %t\n", check.Drift, check.Repaired)
		ok = false
	}
	step(store, "after repair")

	// An older binary reinstalls only its own triggers and seeds nodes and
	// edges, while the document triggers stay in place, then writes.
	path := filepath.Join(t.TempDir(), "mixed.sqlite")
	mixed, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	mnodes := checkDocNodes("repo", 500, 25)
	mixed.AddBatch(mnodes, nil)
	if err := mixed.BatchUpsertSymbolFTS(checkDocItemsFor(mnodes[:300], "new")); err != nil {
		t.Fatal(err)
	}
	if err := mixed.EnsureRowCounters(ctx); err != nil {
		t.Fatal(err)
	}
	checkDocOlderBinaryReinstall(t, mixed)
	if err := mixed.BatchUpsertSymbolFTS(checkDocItemsFor(mnodes[200:450], "old")); err != nil {
		t.Fatal(err)
	}
	if err := mixed.BatchDeleteSymbolFTS([]string{mnodes[0].ID, mnodes[1].ID, mnodes[400].ID}); err != nil {
		t.Fatal(err)
	}
	if err := mixed.Close(); err != nil {
		t.Fatal(err)
	}
	mixed, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	installed, err := mixed.rowCountersInstalled(ctx)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Printf("INFO correctness: after the older binary the counters are adopted without a reseed: %t\n", installed)
	if err := mixed.EnsureRowCounters(ctx); err != nil {
		t.Fatal(err)
	}
	step(mixed, "older binary wrote, then reopened")
	_ = mixed.Close()

	fmt.Printf("RESULT correctness: counts equal %s\n", map[bool]string{true: "yes", false: "no"}[ok])
	if !ok {
		t.Fatal("the document counter disagreed with the exact count")
	}
}

// checkDocOlderBinaryReinstall does what the install of a binary without the
// document counter does: its own triggers dropped and created again, the node
// and edge counts zeroed and seeded, the shared flag set.
func checkDocOlderBinaryReinstall(t *testing.T, s *Store) {
	t.Helper()
	ctx := context.Background()
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	tx, err := s.writerDB.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback() //nolint:errcheck
	docTrigger := map[string]bool{}
	for _, name := range checkDocTriggers {
		docTrigger[name] = true
	}
	for _, name := range sortedTriggerNames() {
		if docTrigger[name] {
			continue
		}
		if _, err := tx.Exec(`DROP TRIGGER IF EXISTS ` + name); err != nil {
			t.Fatal(err)
		}
		if _, err := tx.Exec(rowCounterTriggers[name]); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := tx.Exec(`DELETE FROM ` + rowCountsTable); err != nil {
		t.Fatal(err)
	}
	seed, err := exactGenerationCounts(ctx, tx)
	if err != nil {
		t.Fatal(err)
	}
	for g, c := range seed {
		c.docs = 0
		seed[g] = c
	}
	if err := addGenerationCountsTx(ctx, tx, seed); err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec(`UPDATE ` + rowCountsState + ` SET seeded = 1 WHERE id = 1`); err != nil {
		t.Fatal(err)
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
}

type checkDocLog struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (l *checkDocLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}

var checkDocSeedCount = regexp.MustCompile(`row counters seeded .* count=(\S+) elapsed=(\S+)`)

// checkDocReseed builds a store, installs the counters, turns it back into a
// store of the main base (no document triggers, table or mark), reopens it
// and times the one-time reseed, and compares the exact document count with
// the counter read.
func checkDocReseed(t *testing.T) {
	t.Setenv("GORTEX_SQLITE_LAZY_INDEXES", "off")
	size := os.Getenv("CHECK_SIZE")
	nodeCount := checkDocEnvInt("CHECK_NODES", 150_000)
	edgeCount := checkDocEnvInt("CHECK_EDGES", 800_000)
	docCount := min(nodeCount, checkDocEnvInt("CHECK_DOCS", 150_000))
	rounds := checkDocEnvInt("CHECK_ROUNDS", 8)
	reseeds := checkDocEnvInt("CHECK_RESEEDS", 3)
	dir := os.Getenv("CHECK_DIR")
	if dir == "" {
		dir = t.TempDir()
	}
	path := filepath.Join(dir, "docs-"+size+".sqlite")
	ctx := context.Background()
	built := time.Now()
	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	const batch = 50_000
	s.BeginBulkLoad()
	for start := 0; start < nodeCount; start += batch {
		var chunk []*graph.Node
		for i := start; i < min(nodeCount, start+batch); i++ {
			file := fmt.Sprintf("r%02d/pkg%03d/file%05d.go", i%20, (i/40)%300, i/40)
			chunk = append(chunk, &graph.Node{ID: file + "::Sym" + strconv.Itoa(i), Kind: graph.KindFunction,
				Name: "Sym" + strconv.Itoa(i), FilePath: file, RepoPrefix: fmt.Sprintf("r%02d", i%20)})
		}
		s.AddBatch(chunk, nil)
	}
	for start := 0; start < edgeCount; start += batch {
		var chunk []*graph.Edge
		for i := start; i < min(edgeCount, start+batch); i++ {
			a, b := i%nodeCount, (i*7919+13)%nodeCount
			fa := fmt.Sprintf("r%02d/pkg%03d/file%05d.go", a%20, (a/40)%300, a/40)
			fb := fmt.Sprintf("r%02d/pkg%03d/file%05d.go", b%20, (b/40)%300, b/40)
			chunk = append(chunk, &graph.Edge{From: fa + "::Sym" + strconv.Itoa(a), To: fb + "::Sym" + strconv.Itoa(b),
				Kind: graph.EdgeCalls, FilePath: fa, Line: i + 1})
		}
		s.AddBatch(nil, chunk)
	}
	if err := s.FlushBulk(); err != nil {
		t.Fatal(err)
	}
	for repo := 0; repo < 20; repo++ {
		prefix := fmt.Sprintf("r%02d", repo)
		var items []graph.SymbolFTSItem
		for i := repo; i < docCount; i += 20 {
			file := fmt.Sprintf("r%02d/pkg%03d/file%05d.go", i%20, (i/40)%300, i/40)
			items = append(items, graph.SymbolFTSItem{NodeID: file + "::Sym" + strconv.Itoa(i), Tokens: "sym" + strconv.Itoa(i) + " file" + strconv.Itoa(i/40)})
		}
		checkDocReplace(t, s, prefix, items)
	}
	fmt.Printf("INFO %s: built %d nodes, %d edges, %d symbol documents in %s\n", size, nodeCount, edgeCount, docCount, time.Since(built).Round(time.Second))

	logs := &checkDocLog{}
	log.SetOutput(logs)
	defer log.SetOutput(os.Stderr)
	start := time.Now()
	if err := s.EnsureRowCounters(ctx); err != nil {
		t.Fatal(err)
	}
	firstInstall := time.Since(start)
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}

	var reseedTimes, seedReads []time.Duration
	for k := 0; k < reseeds; k++ {
		// Back to the main base's shape: its trigger set and no document table.
		s, err = Open(path)
		if err != nil {
			t.Fatal(err)
		}
		for _, name := range checkDocTriggers {
			checkDocExec(t, s, `DROP TRIGGER IF EXISTS `+name)
		}
		checkDocExec(t, s, `DROP TABLE IF EXISTS `+symbolFTSCountsReady)
		checkDocExec(t, s, `DROP TABLE IF EXISTS `+symbolFTSCountsTable)
		checkDocExec(t, s, `PRAGMA wal_checkpoint(TRUNCATE)`)
		if err := s.Close(); err != nil {
			t.Fatal(err)
		}
		s, err = Open(path)
		if err != nil {
			t.Fatal(err)
		}
		logs.mu.Lock()
		logs.buf.Reset()
		logs.mu.Unlock()
		start = time.Now()
		if err := s.EnsureRowCounters(ctx); err != nil {
			t.Fatal(err)
		}
		reseedTimes = append(reseedTimes, time.Since(start))
		logs.mu.Lock()
		if m := checkDocSeedCount.FindStringSubmatch(logs.buf.String()); m != nil {
			if d, err := time.ParseDuration(m[1]); err == nil {
				seedReads = append(seedReads, d)
			}
		}
		logs.mu.Unlock()
		if err := s.Close(); err != nil {
			t.Fatal(err)
		}
	}

	// The document count as main reads it (exact) and as the branch reads it
	// (counter), warm and after a reopen, alternating.
	var exactWarm, counterWarm, exactOpen, counterOpen []time.Duration
	ok := true
	exactDocs := func(s *Store) (int, time.Duration) {
		start := time.Now()
		var n int
		if err := s.db.QueryRow(`SELECT COUNT(*) FROM symbol_fts_rowid WHERE view_gen = ?`, s.viewGen).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n, time.Since(start)
	}
	counterDocs := func(s *Store) (int, time.Duration) {
		start := time.Now()
		n, err := s.SymbolFTSCount()
		if err != nil {
			t.Fatal(err)
		}
		return n, time.Since(start)
	}
	s, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.EnsureRowCounters(ctx); err != nil {
		t.Fatal(err)
	}
	for r := 0; r < rounds; r++ {
		order := []bool{true, false}
		if r%4 == 1 || r%4 == 2 {
			order = []bool{false, true}
		}
		for _, exact := range order {
			for _, reopen := range []bool{false, true} {
				if reopen {
					if err := s.Close(); err != nil {
						t.Fatal(err)
					}
					if s, err = Open(path); err != nil {
						t.Fatal(err)
					}
					if err := s.EnsureRowCounters(ctx); err != nil {
						t.Fatal(err)
					}
				}
				var n int
				var d time.Duration
				if exact {
					n, d = exactDocs(s)
				} else {
					n, d = counterDocs(s)
				}
				if n != docCount {
					fmt.Printf("MISMATCH %s: count %d, want %d (exact path %t)\n", size, n, docCount, exact)
					ok = false
				}
				switch {
				case exact && !reopen:
					exactWarm = append(exactWarm, d)
				case exact:
					exactOpen = append(exactOpen, d)
				case !reopen:
					counterWarm = append(counterWarm, d)
				default:
					counterOpen = append(counterOpen, d)
				}
			}
		}
	}
	_ = s.Close()
	log.SetOutput(os.Stderr)
	fmt.Printf("RESULT %s reseed: first install %s ms, one-time reseed %s ms (read snapshot %s ms), runs %d\n",
		size, checkDocMedianMS([]time.Duration{firstInstall}), checkDocMedianMS(reseedTimes), checkDocMedianMS(seedReads), len(reseedTimes))
	fmt.Printf("RESULT %s document count: old %s ms, new %s ms (reopened: old %s ms, new %s ms), counts equal %s\n",
		size, checkDocMedianMS(exactWarm), checkDocMedianMS(counterWarm), checkDocMedianMS(exactOpen), checkDocMedianMS(counterOpen),
		map[bool]string{true: "yes", false: "no"}[ok])
	if !ok {
		t.Fatal("the document count disagreed")
	}
}
GO_EOF
gofmt -w $pkg/zz_check_symbol_doc_counts_test.go
go version; nproc; (free -g 2>/dev/null || true) | head -2

work=${RUNNER_TEMP:-$(mktemp -d)}/doc-counts
mkdir -p "$work"
go test -c -o "$work/store.test" ./$pkg/

run_step() { # <name> <timeout> <env...>
	local name=$1 limit=$2
	shift 2
	echo "== $name"
	set +e
	env "$@" CHECK_DIR="$work" bash -c 'cd "$1" && shift && exec "$@"' _ "$pkg" \
		"$work/store.test" -test.run '^TestCheckSymbolDocCounters$' -test.v -test.count=1 -test.timeout "$limit" > "$work/$name.log" 2>&1
	local status=$?
	set -e
	grep -E '^(RESULT|INFO|MISMATCH) ' "$work/$name.log" || true
	rm -f "$work"/docs-*.sqlite*
	if [ $status -ne 0 ]; then
		tail -n 40 "$work/$name.log"
		grep -q '^RESULT .*counts equal no' "$work/$name.log" || echo "RESULT $name: failed before a result (exit $status)"
		return 1
	fi
}

fail=0
run_step trigger-cost 8m CHECK_PHASE=cost CHECK_DOCS=100000 CHECK_FILE_SYMBOLS=500 CHECK_ROUNDS=8 || fail=1
run_step correctness 4m CHECK_PHASE=correctness || fail=1
run_step reseed-normal 7m CHECK_PHASE=reseed CHECK_SIZE=normal CHECK_NODES=150000 CHECK_EDGES=800000 CHECK_DOCS=150000 CHECK_ROUNDS=8 CHECK_RESEEDS=3 || fail=1
run_step reseed-large 20m CHECK_PHASE=reseed CHECK_SIZE=large CHECK_NODES=1500000 CHECK_EDGES=8000000 CHECK_DOCS=660000 CHECK_ROUNDS=8 CHECK_RESEEDS=2 || fail=1
exit $fail
