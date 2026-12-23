#!/usr/bin/env bash
# Times FileNodeIdentitiesSeq before and after "read base file identities
# from the covering index" on the same store, in the same process, and checks
# that both reads return the same rows in the same order.
#
#   old: the paged keyset read the function used before the change
#   new: FileNodeIdentitiesSeq as changed (covering index on the base view)
#
# Steps: equality test (normal-size store), then timing at the normal size
# (7,000 files, about 150,000 nodes), then timing at ten times that. Each size
# has its own time limit, so the normal size reports even when the large one
# cannot finish. PART=2 runs the large size only.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 1
PART=${PART:-1}
START=$(date +%s)
LOGS=$(mktemp -d)
PKG=./internal/graph/store_sqlite/
SRC=internal/graph/store_sqlite/pr2819_check_test.go

echo "== environment"
echo "commit $(git rev-parse HEAD)  part $PART"
go version
echo "cpus $(nproc)"
free -m | head -2
df -h . | tail -1
CC_BIN=$(go env CC)
echo "CGO_ENABLED=$(go env CGO_ENABLED) CC=$CC_BIN: $({ "$CC_BIN" --version 2>/dev/null || echo 'not found'; } | head -1)"

cat > "$SRC" <<'PR2819_GO_SOURCE'
package store_sqlite

// Measurement for "read base file identities from the covering index".
//
// Both reads run on the same store in the same process:
//   - old: the paged keyset read FileNodeIdentitiesSeq used before the change,
//     built from resolverNodeProjectionSeq with the same kind, columns and scan;
//   - new: FileNodeIdentitiesSeq itself, which reads nodes_repo_files on the
//     base generation and falls back to the paged read when the census is
//     larger than fileLocationCensusCap or the statement cannot run.
//
// TestPR2819Equal checks rows and order. TestPR2819Timing times both reads
// (PR2819_SIZE=normal or large); it is skipped unless PR2819_SIZE is set.

import (
	"database/sql"
	"fmt"
	"hash/fnv"
	"iter"
	"math/rand/v2"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/zzet/gortex/internal/graph"
)

// pr2819OldSeq is FileNodeIdentitiesSeq as it was before the change: the
// paged read for every generation, with the arguments the change keeps in its
// `paged` value.
func pr2819OldSeq(s *Store, repoPrefixes []string) iter.Seq[graph.FileNodeIdentity] {
	return resolverNodeProjectionSeq(
		s, []graph.NodeKind{graph.KindFile}, repoPrefixes,
		`id, file_path, repo_prefix, workspace_id, language`,
		func(rows *sql.Rows) (graph.FileNodeIdentity, string, error) {
			var row graph.FileNodeIdentity
			err := rows.Scan(&row.ID, &row.FilePath, &row.RepoPrefix, &row.WorkspaceID, &row.Language)
			return row, row.ID, err
		},
	)
}

type pr2819Arm struct {
	name string
	read func(s *Store, repos []string) []graph.FileNodeIdentity
}

var (
	pr2819Old = pr2819Arm{"old", func(s *Store, repos []string) []graph.FileNodeIdentity {
		return slices.Collect(pr2819OldSeq(s, repos))
	}}
	pr2819New = pr2819Arm{"new", func(s *Store, repos []string) []graph.FileNodeIdentity {
		return slices.Collect(s.FileNodeIdentitiesSeq(repos))
	}}
	// pr2819NoCap is the new read with the census cap lifted. It is NOT what
	// the change ships; it shows what the covering read costs at a census the
	// shipped cap sends back to the paged read.
	pr2819NoCap = pr2819Arm{"new-nocap", func(s *Store, repos []string) []graph.FileNodeIdentity {
		prev := fileLocationCensusCap
		fileLocationCensusCap = 1 << 30
		defer func() { fileLocationCensusCap = prev }()
		return slices.Collect(s.FileNodeIdentitiesSeq(repos))
	}}
)

// ---------------------------------------------------------------- fixture

type pr2819Repo struct {
	prefix string
	files  int
}

type pr2819Layout struct {
	name  string
	repos []pr2819Repo
}

type pr2819Scope struct {
	name  string
	repos []string
}

var (
	pr2819Tops  = []string{"cmd", "internal", "pkg", "web/src", "api", "tools", "scripts", "docs"}
	pr2819Words = strings.Fields(`the a an resolver index graph node edge file path repository workspace
		language import package symbol type method function field value returns error context reads
		writes when if unless every each first last cache page row query store generation layer base
		view covering partial order identity directory module build test caller callee target source
		handle open close stream batch commit request response client server config option default`)
	pr2819Kinds = []graph.NodeKind{
		graph.KindFunction, graph.KindFunction, graph.KindFunction, graph.KindFunction,
		graph.KindMethod, graph.KindMethod, graph.KindMethod,
		graph.KindType, graph.KindType, graph.KindInterface,
		graph.KindVariable, graph.KindConstant,
		graph.KindField, graph.KindField,
		graph.KindImport, graph.KindImport,
	}
)

func pr2819Seed(prefix string) uint64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte(prefix))
	return h.Sum64()
}

func pr2819Text(rng *rand.Rand, n int) string {
	var b strings.Builder
	b.Grow(n + 16)
	for b.Len() < n {
		if b.Len() > 0 {
			b.WriteByte(' ')
		}
		b.WriteString(pr2819Words[rng.IntN(len(pr2819Words))])
	}
	return b.String()
}

func pr2819Hex(rng *rand.Rand, n int) string {
	const digits = "0123456789abcdef"
	buf := make([]byte, n)
	for i := range buf {
		buf[i] = digits[rng.IntN(len(digits))]
	}
	return string(buf)
}

// pr2819RelPath spreads files over nested directories, about 14 per
// directory; most are code, some are config and docs.
func pr2819RelPath(f int) (rel, lang string, code bool) {
	d := f / 14
	ext := ".go"
	lang, code = "go", true
	switch f % 20 {
	case 14, 15:
		ext, lang = ".ts", "typescript"
	case 16:
		ext, lang = ".py", "python"
	case 17:
		ext, lang, code = ".yaml", "yaml", false
	case 18:
		ext, lang, code = ".md", "markdown", false
	case 19:
		ext = "_test.go"
	}
	rel = fmt.Sprintf("%s/mod%03d/part%d/file_%06d%s", pr2819Tops[d%len(pr2819Tops)], d/len(pr2819Tops), f%3, f, ext)
	return rel, lang, code
}

func pr2819FilePath(prefix string, f int) string {
	rel, _, _ := pr2819RelPath(f)
	if prefix == "" {
		return rel
	}
	return prefix + "/" + rel
}

// pr2819FileNodes returns one file node and its symbols, about 21 nodes per
// file on average, with Meta of realistic width: about a third of the rows
// carry a long doc comment, so many rows do not fit a 4 KiB page's local
// payload and spill to overflow pages. variant 1 is the content after an
// edit: other Meta, other symbols, and for odd files another language.
func pr2819FileNodes(prefix string, f, variant int) []*graph.Node {
	rel, lang, code := pr2819RelPath(f)
	path := rel
	if prefix != "" {
		path = prefix + "/" + rel
	}
	rng := rand.New(rand.NewPCG(pr2819Seed(prefix)^(uint64(f)*0x9E3779B97F4A7C15), uint64(variant)+0x2819))
	if variant == 1 && f%2 == 1 {
		lang += "-edited"
	}
	pkg := fmt.Sprintf("mod%03d", (f/14)/len(pr2819Tops))
	imports := make([]any, 4+rng.IntN(20))
	for i := range imports {
		imports[i] = fmt.Sprintf("example.com/project/%s/mod%03d/part%d", pr2819Tops[rng.IntN(len(pr2819Tops))], rng.IntN(400), rng.IntN(3))
	}
	fileMeta := map[string]any{
		"package":   pkg,
		"imports":   imports,
		"loc":       40 + rng.IntN(1500),
		"sha256":    pr2819Hex(rng, 64),
		"doc":       pr2819Text(rng, 200+rng.IntN(1800)),
		"generated": rng.IntN(20) == 0,
	}
	symbols := rng.IntN(4)
	if code {
		symbols = 9 + rng.IntN(28)
	}
	out := make([]*graph.Node, 0, symbols+1)
	out = append(out, &graph.Node{
		ID: path, Kind: graph.KindFile, Name: filepath.Base(rel), FilePath: path,
		Language: lang, Meta: fileMeta, RepoPrefix: prefix, WorkspaceID: prefix, ProjectID: prefix,
	})
	line := 1 + rng.IntN(20)
	for i := 0; i < symbols; i++ {
		kind := pr2819Kinds[rng.IntN(len(pr2819Kinds))]
		name := fmt.Sprintf("%s%s%03d", strings.ToUpper(string(kind)[:1]), string(kind)[1:], i)
		qual := pkg + "." + name
		if kind == graph.KindMethod || kind == graph.KindField {
			qual = fmt.Sprintf("%s.Recv%02d.%s", pkg, rng.IntN(6), name)
		}
		docLen := 40 + rng.IntN(460)
		if rng.IntN(10) < 3 {
			docLen = 900 + rng.IntN(1700)
		}
		params := make([]any, rng.IntN(5))
		for p := range params {
			params[p] = map[string]any{"name": fmt.Sprintf("p%d", p), "type": pr2819Words[rng.IntN(len(pr2819Words))]}
		}
		span := 3 + rng.IntN(60)
		out = append(out, &graph.Node{
			ID: path + "::" + name, Kind: kind, Name: name, QualName: qual, FilePath: path,
			StartLine: line, EndLine: line + span, Language: lang, RepoPrefix: prefix, WorkspaceID: prefix, ProjectID: prefix,
			Meta: map[string]any{
				"signature":  "func " + name + "(ctx context.Context, " + pr2819Text(rng, 30+rng.IntN(100)) + ") error",
				"doc":        pr2819Text(rng, docLen),
				"exported":   rng.IntN(3) > 0,
				"complexity": 1 + rng.IntN(30),
				"params":     params,
				"body_hash":  pr2819Hex(rng, 16),
			},
		})
		line += span + 1 + rng.IntN(8)
	}
	return out
}

// pr2819Open opens a store with its background checkpoint loop and
// maintenance lane stopped, so no background pass runs during a timed read.
func pr2819Open(t *testing.T, path string) (*Store, time.Duration) {
	t.Helper()
	start := time.Now()
	s, err := Open(path)
	if err != nil {
		t.Fatalf("open %s: %v", filepath.Base(path), err)
	}
	s.stopCheckpointLoop()
	s.stopMaintenanceLane()
	return s, time.Since(start)
}

// pr2819Build bulk-loads a fresh store the way a first index does
// (BeginBulkLoad, AddBatchChecked in large batches, FlushBulk), refreshes the
// planner statistics as the store benchmarks do, and closes it. ok is false
// when the deadline passed during the load.
func pr2819Build(t *testing.T, dir, size string, layout pr2819Layout, deadline time.Time) (string, bool) {
	t.Helper()
	path := filepath.Join(dir, layout.name+".sqlite")
	start := time.Now()
	s, err := Open(path)
	if err != nil {
		t.Fatalf("open new store: %v", err)
	}
	s.BeginBulkLoad()
	const batch = 40000
	chunk := make([]*graph.Node, 0, batch+64)
	written := 0
	aborted := false
	write := func() {
		if len(chunk) == 0 {
			return
		}
		if err := s.AddBatchChecked(chunk, nil); err != nil {
			t.Fatalf("add batch: %v", err)
		}
		written += len(chunk)
		chunk = make([]*graph.Node, 0, batch+64)
	}
load:
	for _, repo := range layout.repos {
		for f := 0; f < repo.files; f++ {
			chunk = append(chunk, pr2819FileNodes(repo.prefix, f, 0)...)
			if len(chunk) >= batch {
				write()
				if time.Now().After(deadline) {
					aborted = true
					break load
				}
			}
		}
	}
	if !aborted {
		write()
	}
	loaded := time.Since(start)
	if err := s.FlushBulk(); err != nil {
		t.Fatalf("flush bulk: %v", err)
	}
	if aborted {
		_ = s.Close()
		fmt.Printf("PR2819BUILD size=%s variant=%s aborted after %d nodes in %s: time limit\n", size, layout.name, written, time.Since(start).Round(time.Second))
		return path, false
	}
	if repaired, reason := healPlannerStats(s.writerDB); !repaired {
		fmt.Printf("note: planner statistics repair reported: %s\n", reason)
	}
	if _, err := s.writerDB.Exec(`ANALYZE sqlite_schema`); err != nil {
		fmt.Printf("note: ANALYZE sqlite_schema: %v\n", err)
	}
	recycleStatsReadPool(s.db, s.writerDB)
	var nodes, files int
	if err := s.db.QueryRow(`SELECT count(*), coalesce(sum(kind = 'file'), 0) FROM nodes WHERE view_gen = 0`).Scan(&nodes, &files); err != nil {
		t.Fatalf("count nodes: %v", err)
	}
	for _, name := range []string{"nodes_by_kind", "nodes_by_repo_kind", "nodes_repo_files"} {
		var n int
		if err := s.db.QueryRow(`SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name = ?`, name).Scan(&n); err != nil || n != 1 {
			t.Errorf("index %s is missing after the load (err %v): the timings would not be the shipped plans", name, err)
		}
	}
	// The wide part of a row: Meta plus the doc and signature columns the
	// store promotes out of it. Best effort; 0 when a column is absent.
	var avgRow float64
	_ = s.db.QueryRow(`SELECT avg(coalesce(length(meta), 0) + coalesce(length(doc), 0) + coalesce(length(signature), 0) + coalesce(length(search_doc), 0))
FROM (SELECT meta, doc, signature, search_doc FROM nodes WHERE view_gen = 0 LIMIT 20000)`).Scan(&avgRow)
	if err := s.Close(); err != nil {
		t.Fatalf("close after load: %v", err)
	}
	var mb float64
	if fi, err := os.Stat(path); err == nil {
		mb = float64(fi.Size()) / (1 << 20)
	}
	total := time.Since(start)
	fmt.Printf("PR2819BUILD size=%s variant=%s nodes=%d files=%d db_mb=%.0f wide_bytes_avg=%.0f load=%s total=%s nodes_per_s=%.0f\n",
		size, layout.name, nodes, files, mb, avgRow, loaded.Round(time.Millisecond), total.Round(time.Millisecond), float64(nodes)/loaded.Seconds())
	return path, true
}

// pr2819Save edits files through the store's normal write path: five files
// are replaced with new content (ReplaceFiles), one is evicted (EvictFile)
// and two new files are written (ReplaceFiles). The repository gains one
// file.
func pr2819Save(t *testing.T, s *Store, prefix string, files int) {
	t.Helper()
	for _, f := range []int{1, 17, files / 2, files - 3, files - 1} {
		nodes := pr2819FileNodes(prefix, f, 1)
		if _, err := s.ReplaceFiles(FileReplacement{Paths: []string{nodes[0].FilePath}, Nodes: nodes}); err != nil {
			t.Fatalf("replace %s: %v", nodes[0].FilePath, err)
		}
	}
	if removed, _ := s.EvictFile(pr2819FilePath(prefix, 5)); removed == 0 {
		t.Fatalf("evict %s removed nothing", pr2819FilePath(prefix, 5))
	}
	for _, f := range []int{files, files + 1} {
		nodes := pr2819FileNodes(prefix, f, 0)
		if _, err := s.ReplaceFiles(FileReplacement{Paths: []string{nodes[0].FilePath}, Nodes: nodes}); err != nil {
			t.Fatalf("add %s: %v", nodes[0].FilePath, err)
		}
	}
}

// pr2819Plan reports which statements a read ran: the covering read alone,
// the covering read followed by the paged fallback, or the paged read alone.
func pr2819Plan(read func()) (kind, text string) {
	var mu sync.Mutex
	var seen []string
	readStatementObserver = func(q string) { mu.Lock(); seen = append(seen, q); mu.Unlock() }
	read()
	readStatementObserver = nil
	covering, paged := 0, 0
	for _, q := range seen {
		switch {
		case strings.Contains(q, "INDEXED BY nodes_repo_files"):
			covering++
		case strings.Contains(q, "FROM nodes"):
			paged++
		}
	}
	switch {
	case covering > 0 && paged == 0:
		return "covering", fmt.Sprintf("covering index only, %d statement(s)", covering)
	case covering > 0:
		return "fallback", fmt.Sprintf("covering index census above the cap of %d rows or failed, then the paged read (%d paged statements)", fileLocationCensusCap, paged)
	default:
		return "paged", fmt.Sprintf("paged read only, %d statements", paged)
	}
}

func pr2819Diff(want, got []graph.FileNodeIdentity) string {
	if slices.Equal(want, got) {
		return ""
	}
	n := min(len(want), len(got))
	for i := 0; i < n; i++ {
		if want[i] != got[i] {
			return fmt.Sprintf("first difference at row %d (old %d rows, new %d rows): old %+v, new %+v", i, len(want), len(got), want[i], got[i])
		}
	}
	if len(want) > len(got) {
		return fmt.Sprintf("new is missing rows: old %d rows, new %d rows; first missing %+v", len(want), len(got), want[n])
	}
	return fmt.Sprintf("new has extra rows: old %d rows, new %d rows; first extra %+v", len(want), len(got), got[n])
}

// ---------------------------------------------------------------- equality

type pr2819Equality struct {
	t        *testing.T
	checks   int
	failures int
}

func (e *pr2819Equality) same(label string, want, got []graph.FileNodeIdentity) {
	e.t.Helper()
	e.checks++
	if d := pr2819Diff(want, got); d != "" {
		e.failures++
		fmt.Printf("PR2819MISMATCH %s: %s\n", label, d)
		e.t.Errorf("rows differ, %s: %s", label, d)
	}
}

func (e *pr2819Equality) count(label string, rows []graph.FileNodeIdentity, want int) {
	e.t.Helper()
	e.checks++
	if len(rows) != want {
		e.failures++
		fmt.Printf("PR2819MISMATCH %s: %d rows, want %d\n", label, len(rows), want)
		e.t.Errorf("%s: %d rows, want %d", label, len(rows), want)
	}
}

func pr2819First(seq iter.Seq[graph.FileNodeIdentity], n int) []graph.FileNodeIdentity {
	var out []graph.FileNodeIdentity
	for row := range seq {
		out = append(out, row)
		if len(out) == n {
			break
		}
	}
	return out
}

// TestPR2819Equal builds the normal-size store with two repositories and a
// few unowned files, plus a layer generation that shares IDs with the base,
// and checks that old and new return the same rows in the same order: for
// every scope, at and around the census cap, when the consumer stops early,
// after a save and after a reopen.
func TestPR2819Equal(t *testing.T) {
	dir := t.TempDir()
	const appFiles, libFiles, unowned = 7000, 2000, 300
	layout := pr2819Layout{name: "equal", repos: []pr2819Repo{{"app", appFiles}, {"lib", libFiles}, {"", unowned}}}
	path, ok := pr2819Build(t, dir, "equal", layout, time.Now().Add(time.Hour))
	if !ok {
		t.Fatal("store build did not finish")
	}
	s, _ := pr2819Open(t, path)
	defer func() { _ = s.Close() }()

	// A layer generation: the same IDs with another language, plus one row
	// of its own. The base read must not see any of it.
	var layer []*graph.Node
	for f := 0; f < 300; f++ {
		n := pr2819FileNodes("app", f, 0)[0]
		n.Language = "layer-only"
		layer = append(layer, n)
	}
	layer = append(layer, &graph.Node{ID: "app/layer_only.go", Kind: graph.KindFile, FilePath: "app/layer_only.go", Language: "go", RepoPrefix: "app", WorkspaceID: "app"})
	if err := s.AtGeneration(7).AddBatchChecked(layer, nil); err != nil {
		t.Fatalf("write layer generation: %v", err)
	}

	eq := &pr2819Equality{t: t}
	coveringOK := true
	finished := false
	defer func() {
		result := "pass"
		switch {
		case eq.failures > 0:
			result = "fail"
		case !finished:
			result = "incomplete"
		}
		covering := "yes"
		if !coveringOK {
			covering = "no"
		}
		fmt.Printf("PR2819EQUALITY result=%s checks=%d failures=%d covering_read_used=%s\n", result, eq.checks, eq.failures, covering)
	}()
	scopes := []pr2819Scope{
		{"global", nil}, {"empty", []string{}}, {"app", []string{"app"}}, {"lib", []string{"lib"}},
		{"unowned", []string{""}}, {"app+lib", []string{"app", "lib"}}, {"lib,app,lib", []string{"lib", "app", "lib"}},
		{"unowned+app", []string{"", "app"}}, {"absent", []string{"absent"}}, {"absent+lib", []string{"absent", "lib"}},
	}
	all := func(phase string, h *Store, extra int) {
		want := map[string]int{
			"global": appFiles + libFiles + unowned + extra, "empty": 0, "app": appFiles + extra, "lib": libFiles,
			"unowned": unowned, "app+lib": appFiles + libFiles + extra, "lib,app,lib": appFiles + libFiles + extra,
			"unowned+app": unowned + appFiles + extra, "absent": 0, "absent+lib": libFiles,
		}
		for _, sc := range scopes {
			old := pr2819Old.read(h, sc.repos)
			label := phase + "/" + sc.name
			eq.same(label, old, pr2819New.read(h, sc.repos))
			eq.count(label+" (old)", old, want[sc.name])
			for _, row := range old {
				if row.Language == "layer-only" || row.ID == "app/layer_only.go" {
					eq.failures++
					t.Errorf("%s: base read returned a layer row %+v", label, row)
					break
				}
			}
		}
		for _, sc := range []pr2819Scope{scopes[0], scopes[2]} {
			kind, text := pr2819Plan(func() { pr2819New.read(h, sc.repos) })
			fmt.Printf("PR2819COVERING phase=%s scope=%s plan=%s (%s)\n", phase, sc.name, kind, text)
			if kind != "covering" {
				coveringOK = false
				t.Errorf("%s/%s: the new read did not use the covering index: %s", phase, sc.name, text)
			}
		}
	}

	all("base", s, 0)

	layerView := s.AtGeneration(7)
	for _, sc := range []pr2819Scope{scopes[0], scopes[2], scopes[5]} {
		eq.same("layer generation/"+sc.name, pr2819Old.read(layerView, sc.repos), pr2819New.read(layerView, sc.repos))
	}

	for _, sc := range []pr2819Scope{scopes[0], scopes[5], scopes[7]} {
		eq.same("stops early/"+sc.name, pr2819First(pr2819OldSeq(s, sc.repos), 3), pr2819First(s.FileNodeIdentitiesSeq(sc.repos), 3))
	}

	// At the cap the covering read serves the census; one row below it the
	// read falls back. Both must return the paged rows.
	func() {
		prev := fileLocationCensusCap
		defer func() { fileLocationCensusCap = prev }()
		for _, sc := range []pr2819Scope{scopes[0], scopes[2]} {
			old := pr2819Old.read(s, sc.repos)
			for _, c := range []struct {
				capRows int
				plan    string
			}{{len(old), "covering"}, {len(old) - 1, "fallback"}} {
				fileLocationCensusCap = c.capRows
				label := fmt.Sprintf("cap %d/%s", c.capRows, sc.name)
				eq.same(label, old, pr2819New.read(s, sc.repos))
				if kind, text := pr2819Plan(func() { pr2819New.read(s, sc.repos) }); kind != c.plan {
					t.Errorf("%s: plan %s, want %s", label, text, c.plan)
				}
			}
		}
	}()

	pr2819Save(t, s, "app", appFiles)
	all("after save", s, 1)

	_ = s.Close()
	s, _ = pr2819Open(t, path)
	all("after save and reopen", s, 1)
	finished = true
}

// ---------------------------------------------------------------- timing

type pr2819Key struct{ variant, scope, mode, arm string }

type pr2819Results struct {
	size    string
	equal   bool
	checks  int
	keys    []pr2819Key
	samples map[pr2819Key][]time.Duration
	opens   []time.Duration
	notes   []string
}

func (r *pr2819Results) add(k pr2819Key, d time.Duration) {
	if _, ok := r.samples[k]; !ok {
		r.keys = append(r.keys, k)
	}
	r.samples[k] = append(r.samples[k], d)
}

func pr2819Median(ds []time.Duration) time.Duration {
	if len(ds) == 0 {
		return 0
	}
	c := slices.Clone(ds)
	slices.Sort(c)
	if len(c)%2 == 1 {
		return c[len(c)/2]
	}
	return (c[len(c)/2-1] + c[len(c)/2]) / 2
}

func pr2819Ms(d time.Duration) float64 { return float64(d.Nanoseconds()) / 1e6 }

func pr2819Order(arms []pr2819Arm, round int) []pr2819Arm {
	order := slices.Clone(arms)
	if round%2 == 1 {
		slices.Reverse(order)
	}
	return order
}

func pr2819Timed(read func() []graph.FileNodeIdentity) ([]graph.FileNodeIdentity, time.Duration) {
	runtime.GC()
	start := time.Now()
	rows := read()
	return rows, time.Since(start)
}

func pr2819EnvInt(name string, def int) int {
	if v, err := strconv.Atoi(os.Getenv(name)); err == nil && v > 0 {
		return v
	}
	return def
}

// pr2819Measure times every arm on one store. Warm rounds reuse one open
// store; reopened rounds close and reopen it before every single read, so
// SQLite's page cache starts empty (the OS page cache stays warm).
func pr2819Measure(t *testing.T, res *pr2819Results, path string, v pr2819Layout, scopes []pr2819Scope, rounds int, deadline time.Time) {
	t.Helper()
	s, _ := pr2819Open(t, path)
	defer func() {
		if s != nil {
			_ = s.Close()
		}
	}()
	eq := &pr2819Equality{t: t}
	defer func() {
		res.checks += eq.checks
		if eq.failures > 0 {
			res.equal = false
		}
	}()
	refs := map[string][]graph.FileNodeIdentity{}
	arms := []pr2819Arm{pr2819Old, pr2819New}
	noCap := false
	for _, sc := range scopes {
		refs[sc.name] = pr2819Old.read(s, sc.repos)
		kind, text := pr2819Plan(func() { pr2819New.read(s, sc.repos) })
		fmt.Printf("PR2819PLAN size=%s variant=%s scope=%s rows=%d new_read=%s (%s)\n", res.size, v.name, sc.name, len(refs[sc.name]), kind, text)
		if kind == "fallback" {
			noCap = true
		}
	}
	if noCap {
		arms = append(arms, pr2819NoCap)
		res.notes = append(res.notes, fmt.Sprintf("%s/%s: a census is above the cap of %d rows, so the new read runs the covering statement and then the paged read; new-nocap lifts the cap to show the covering read alone (not shipped behaviour)", res.size, v.name, fileLocationCensusCap))
	}
	check := func(label string, scope string, got []graph.FileNodeIdentity) {
		eq.same(label, refs[scope], got)
	}
	for range 2 { // warm-up, not timed
		for _, sc := range scopes {
			for _, a := range arms {
				check(fmt.Sprintf("%s/%s/warm-up/%s/%s", res.size, v.name, sc.name, a.name), sc.name, a.read(s, sc.repos))
			}
		}
	}
	for _, mode := range []string{"warm", "reopened"} {
		for r := 0; r < rounds; r++ {
			if r > 0 && time.Now().After(deadline) {
				res.notes = append(res.notes, fmt.Sprintf("%s/%s/%s: stopped after %d of %d rounds (time limit)", res.size, v.name, mode, r, rounds))
				break
			}
			for _, sc := range scopes {
				for _, a := range pr2819Order(arms, r) {
					if mode == "reopened" {
						_ = s.Close()
						s = nil
						var od time.Duration
						s, od = pr2819Open(t, path)
						res.opens = append(res.opens, od)
					}
					rows, d := pr2819Timed(func() []graph.FileNodeIdentity { return a.read(s, sc.repos) })
					check(fmt.Sprintf("%s/%s/%s/round %d/%s/%s", res.size, v.name, mode, r+1, sc.name, a.name), sc.name, rows)
					res.add(pr2819Key{v.name, sc.name, mode, a.name}, d)
					fmt.Printf("round size=%s variant=%s mode=%s round=%d scope=%s arm=%s rows=%d ms=%.3f\n", res.size, v.name, mode, r+1, sc.name, a.name, len(rows), pr2819Ms(d))
				}
			}
		}
	}

	// A save through the normal write path, then the base view again.
	pr2819Save(t, s, "app", v.repos[0].files)
	for _, sc := range scopes {
		old := pr2819Old.read(s, sc.repos)
		want := len(refs[sc.name])
		if slices.Contains(sc.repos, "app") || sc.repos == nil {
			want++
		}
		eq.count(fmt.Sprintf("%s/%s/after save/%s (old)", res.size, v.name, sc.name), old, want)
		for _, a := range arms[1:] {
			eq.same(fmt.Sprintf("%s/%s/after save/%s/%s", res.size, v.name, sc.name, a.name), old, a.read(s, sc.repos))
		}
	}
	_ = s.Close()
	s, _ = pr2819Open(t, path)
	for _, sc := range scopes {
		old := pr2819Old.read(s, sc.repos)
		for _, a := range arms[1:] {
			eq.same(fmt.Sprintf("%s/%s/after save and reopen/%s/%s", res.size, v.name, sc.name, a.name), old, a.read(s, sc.repos))
		}
	}
	fmt.Printf("PR2819VARIANT size=%s variant=%s equality_checks=%d failures=%d\n", res.size, v.name, eq.checks, eq.failures)
}

func (r *pr2819Results) summary() {
	fmt.Printf("\nPR2819SUMMARY size=%s (milliseconds per full read; median and min over rounds)\n", r.size)
	fmt.Printf("PR2819SUMMARY %-10s %-6s %-9s %-10s %6s %10s %10s\n", "variant", "scope", "mode", "arm", "rounds", "median", "min")
	for _, k := range r.keys {
		ds := r.samples[k]
		fmt.Printf("PR2819SUMMARY %-10s %-6s %-9s %-10s %6d %10.3f %10.3f\n", k.variant, k.scope, k.mode, k.arm, len(ds), pr2819Ms(pr2819Median(ds)), pr2819Ms(slices.Min(ds)))
	}
	for _, k := range r.keys {
		if k.arm == "old" {
			continue
		}
		base := r.samples[pr2819Key{k.variant, k.scope, k.mode, "old"}]
		if len(base) == 0 {
			continue
		}
		fmt.Printf("PR2819RATIO size=%s variant=%s scope=%s mode=%s %s/old median=%.3f min=%.3f\n", r.size, k.variant, k.scope, k.mode, k.arm,
			float64(pr2819Median(r.samples[k]))/float64(pr2819Median(base)), float64(slices.Min(r.samples[k]))/float64(slices.Min(base)))
	}
	if len(r.opens) > 0 {
		fmt.Printf("PR2819SUMMARY store reopen (not part of any read time): median %.1f ms over %d opens\n", pr2819Ms(pr2819Median(r.opens)), len(r.opens))
	}
	for _, n := range r.notes {
		fmt.Printf("PR2819NOTE %s\n", n)
	}
}

// TestPR2819Timing times old and new on a store of PR2819_SIZE: normal is
// 7,000 files and about 150,000 nodes in one repository, large is ten times
// that. Each size runs a one-repository store and a store with a second
// repository (2,000 files at normal size). PR2819_BUDGET_MIN bounds the time
// this size may take; work that would start after it is skipped and said so.
func TestPR2819Timing(t *testing.T) {
	size := os.Getenv("PR2819_SIZE")
	if size == "" {
		t.Skip("set PR2819_SIZE=normal or large")
	}
	scale := 1
	rounds := pr2819EnvInt("PR2819_ROUNDS", 12)
	if size == "large" {
		scale = 10
		rounds = pr2819EnvInt("PR2819_ROUNDS", 8)
	} else if size != "normal" {
		t.Fatalf("PR2819_SIZE=%q: want normal or large", size)
	}
	started := time.Now()
	deadline := started.Add(time.Duration(pr2819EnvInt("PR2819_BUDGET_MIN", 10)) * time.Minute)
	res := &pr2819Results{size: size, equal: true, samples: map[pr2819Key][]time.Duration{}}
	skip := ""
	defer func() {
		res.summary()
		equal := "yes"
		if !res.equal {
			equal = "no"
		} else if res.checks == 0 {
			equal = "unknown"
		}
		head := func(mode, arm string) []time.Duration {
			return res.samples[pr2819Key{"one_repo", "global", mode, arm}]
		}
		if len(head("warm", "old")) > 0 && len(head("warm", "new")) > 0 && len(head("reopened", "old")) > 0 && len(head("reopened", "new")) > 0 {
			fmt.Printf("PR2819HEADLINE size=%s old_ms=%.2f new_ms=%.2f old_reopened_ms=%.2f new_reopened_ms=%.2f equal=%s\n", size,
				pr2819Ms(pr2819Median(head("warm", "old"))), pr2819Ms(pr2819Median(head("warm", "new"))),
				pr2819Ms(pr2819Median(head("reopened", "old"))), pr2819Ms(pr2819Median(head("reopened", "new"))), equal)
		} else {
			if skip == "" {
				skip = "the one-repository measurement did not complete"
			}
			fmt.Printf("PR2819SKIP size=%s equal=%s reason=%q\n", size, equal, skip)
		}
		fmt.Printf("PR2819DONE size=%s elapsed=%s\n", size, time.Since(started).Round(time.Second))
	}()

	var version string
	fmt.Printf("PR2819ENV size=%s cpus=%d gomaxprocs=%d go=%s rounds=%d budget_until=%s census_cap=%d\n", size, runtime.NumCPU(), runtime.GOMAXPROCS(0), runtime.Version(), rounds, deadline.Format(time.TimeOnly), fileLocationCensusCap)

	layouts := []pr2819Layout{
		{name: "one_repo", repos: []pr2819Repo{{"app", 7000 * scale}}},
		{name: "two_repos", repos: []pr2819Repo{{"app", 7000 * scale}, {"lib", 2000 * scale}}},
	}
	var firstTook time.Duration
	for i, v := range layouts {
		if i > 0 {
			// The second store is about 1.3 times the first; skip it rather
			// than overrun the time limit.
			if left := time.Until(deadline); left < firstTook*14/10 {
				res.notes = append(res.notes, fmt.Sprintf("%s/%s skipped: %s left, the one-repository store took %s", size, v.name, left.Round(time.Second), firstTook.Round(time.Second)))
				continue
			}
		}
		vStart := time.Now()
		dir, err := os.MkdirTemp(t.TempDir(), v.name)
		if err != nil {
			t.Fatal(err)
		}
		path, ok := pr2819Build(t, dir, size, v, deadline)
		if !ok {
			skip = "store build did not finish within the time limit"
			_ = os.RemoveAll(dir)
			return
		}
		if version == "" {
			if s, _ := pr2819Open(t, path); s != nil {
				_ = s.db.QueryRow(`SELECT sqlite_version()`).Scan(&version)
				_ = s.Close()
				fmt.Printf("PR2819ENV sqlite=%s reader cache_size=-32768 (32 MiB per connection), mmap_size=256 MiB unless GORTEX_SQLITE_MMAP_MB is set\n", version)
			}
		}
		scopes := []pr2819Scope{{"global", nil}, {"app", []string{"app"}}}
		if len(v.repos) > 1 {
			scopes = append(scopes, pr2819Scope{"lib", []string{"lib"}})
		}
		pr2819Measure(t, res, path, v, scopes, rounds, deadline)
		_ = os.RemoveAll(dir)
		if i == 0 {
			firstTook = time.Since(vStart)
		}
	}
}
PR2819_GO_SOURCE
if [ -n "$(gofmt -l "$SRC")" ]; then echo "note: $SRC is not gofmt-clean"; fi

elapsed_min() { echo $(( ($(date +%s) - START) / 60 )); }

# run <name> <timeout> <test regex> [VAR=value ...]
run() {
  local name=$1 timeout=$2 regex=$3 t0 rc
  shift 3
  echo
  echo "== $name (timeout $timeout)"
  t0=$(date +%s)
  env "$@" go test -count=1 -v -timeout "$timeout" -run "$regex" "$PKG" 2>&1 | tee "$LOGS/$name.log"
  rc=${PIPESTATUS[0]}
  echo "== $name: exit $rc after $(( $(date +%s) - t0 )) s"
  return "$rc"
}

echo
echo "== compile the test binary (not timed against any size)"
t0=$(date +%s)
go test -count=1 -run '^$' "$PKG" > "$LOGS/compile.log" 2>&1
CRC=$?
if [ "$CRC" = 0 ]; then tail -n 3 "$LOGS/compile.log"; else tail -n 80 "$LOGS/compile.log"; fi
echo "== compile: exit $CRC after $(( $(date +%s) - t0 )) s"

EQ_RC=skipped NORMAL_RC=skipped LARGE_RC=skipped
if [ "$PART" != 2 ]; then
  run equal 20m '^TestPR2819Equal'; EQ_RC=$?
  run normal 15m '^TestPR2819Timing$' PR2819_SIZE=normal PR2819_BUDGET_MIN=8; NORMAL_RC=$?
fi
# The large size gets what is left of about 40 minutes, at least 10.
LARGE_BUDGET=$(( 38 - $(elapsed_min) ))
[ "$LARGE_BUDGET" -lt 10 ] && LARGE_BUDGET=10
run large "$(( LARGE_BUDGET + 10 ))m" '^TestPR2819Timing$' PR2819_SIZE=large PR2819_BUDGET_MIN="$LARGE_BUDGET"; LARGE_RC=$?

# result <size> <label> <test exit> <extra equality: yes|no|n/a>
FAIL=0
result() {
  local size=$1 label=$2 rc=$3 extra=$4 log="$LOGS/$1.log" h s eq reason
  if [ "$rc" = skipped ]; then
    echo "RESULT $label size: not run (part $PART runs the large size only)"
    return
  fi
  h=$(grep -a "^PR2819HEADLINE size=$size " "$log" 2>/dev/null | tail -1)
  s=$(grep -a "^PR2819SKIP size=$size " "$log" 2>/dev/null | tail -1)
  get() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<<"$2"; }
  if [ -n "$h" ]; then
    eq=$(get equal "$h")
    [ "$eq" = yes ] || eq=no
    [ "$extra" = no ] && eq=no
    [ "$eq" = no ] && FAIL=1
    [ "$rc" != 0 ] && FAIL=1
    echo "RESULT $label size: old $(get old_ms "$h") ms, new $(get new_ms "$h") ms (reopened: old $(get old_reopened_ms "$h") ms, new $(get new_reopened_ms "$h") ms), rows equal $eq"
    return
  fi
  if [ -n "$s" ] && grep -q 'time limit' <<<"$s"; then
    reason="time limit"
  elif grep -aq 'panic: test timed out' "$log" 2>/dev/null; then
    reason="time limit"
  else
    reason="failed, see the log above"
    FAIL=1
  fi
  if [ -n "$s" ] && [ "$(get equal "$s")" = no ]; then
    FAIL=1
    echo "RESULT $label size: not run ($reason), rows equal no"
  else
    echo "RESULT $label size: not run ($reason)"
  fi
}

echo
echo "================================================================ summary"
echo "old = the paged read FileNodeIdentitiesSeq used before the change; new = FileNodeIdentitiesSeq at this commit."
echo "new-nocap = the new read with the census cap lifted; not shipped behaviour, shown only where the cap sends the new read back to the paged read."
echo "warm = one open store, read again and again; reopened = the store is closed and reopened before every read, so SQLite's page cache"
echo "starts empty. The OS page cache stays warm, and readers map the first 256 MiB of the file, so for a small store a reopened read"
echo "differs from a warm one mostly by connection and schema setup. Times exclude the reopen itself. Arm order alternates each round."
echo "Headline: one repository, global read (all files), median over rounds."
for f in equal normal large; do
  [ -f "$LOGS/$f.log" ] || continue
  grep -a -E '^PR2819(ENV|BUILD|PLAN|COVERING|EQUALITY|VARIANT|SUMMARY|RATIO|NOTE|SKIP|DONE)' "$LOGS/$f.log"
done
MISMATCH=$(cat "$LOGS"/*.log 2>/dev/null | grep -a -c '^PR2819MISMATCH')
echo "row mismatches: $MISMATCH"
cat "$LOGS"/*.log 2>/dev/null | grep -a '^PR2819MISMATCH' | head -20

EQ_EXTRA=n/a
if [ "$EQ_RC" != skipped ]; then
  if grep -aq '^PR2819EQUALITY result=pass' "$LOGS/equal.log"; then EQ_EXTRA=yes; else EQ_EXTRA=no; fi
  EQ_LINE=$(grep -a '^PR2819EQUALITY' "$LOGS/equal.log" | tail -1)
  echo "equality test: exit $EQ_RC, ${EQ_LINE:-no result line (it did not finish)}"
  [ "$EQ_RC" != 0 ] && FAIL=1
fi
echo "total $(elapsed_min) min"
echo
result normal normal "$NORMAL_RC" "$EQ_EXTRA"
result large large "$LARGE_RC" n/a
exit "$FAIL"
