#!/usr/bin/env bash
# One client keeps asking for fresh callers while another keeps saving the file
# the answer comes from, or other files. Compares three versions of the code:
# how often one read starts over, what it costs, and what the saves and their
# publication take.
#   old = at most two attempts, new = until the caller's wait ends,
#   pace = the same with a pause as long as the last attempt worked
set -euo pipefail

old=1986bbc427107ec18191b23eee754ba4cd82dbea

# saves, saves per second (0 = no pause), callers, pause between reads in ms (- = nobody reads)
cells='
none 0 20 250
none 0 1000 250
tool 8 20 -
tool 8 20 250
tool 0 20 -
tool 0 20 250
disk 20 20 250
every 0 20 0
tool 0 1000 250
every 0 1000 0
others 32 20 -
others 32 20 250
others 32 1000 -
others 32 1000 250
'

main() {
  local new pace out version round=0 saves rate callers pause
  pace=$(git rev-parse HEAD^)
  new=$(git rev-parse HEAD^^)
  out=$(mktemp -d)
  nproc; free -m | sed -n 1,2p
  write_test > internal/mcp/save_load_test.go
  for version in pace new old; do
    echo "== build $version ${!version} $(date -u +%T)"
    git checkout -q --detach "${!version}"
    go test -c -o "$out/$version.test" -tags=gortex_mcp_sharded,gortex_mcp_shard1 ./internal/mcp
  done
  cd internal/mcp
  mkdir -p "$out/h" "$out/t"
  for version in old new pace pace new old; do
    round=$((round + 1))
    while read -r saves rate callers pause; do
      [ -n "$saves" ] || continue
      [ "$pause" != - ] || pause=
      HOME=$out/h TMPDIR=$out/t SAVES=$saves RATE=$rate CALLERS=$callers PAUSE=$pause LENGTH=10 \
        timeout 100 "$out/$version.test" -test.run '^TestFreshCallersWhileTheFileIsSaved$' -test.timeout=90s \
        > "$out/log" 2>&1 < /dev/null || { echo "FAILED $version $saves $rate $callers $pause"; tail -n 60 "$out/log"; }
      sed -n "s/^CELL /CELL $version $saves $rate $callers ${pause:--} $(cut -d' ' -f1 /proc/loadavg) /p" "$out/log" | tee -a "$out/cells"
    done <<< "$cells"
  done
  date -u +%T
  report "$out/cells"
}

report() {
  python3 - "$1" <<'PY'
import collections, json, sys
rows = collections.defaultdict(list)
for line in open(sys.argv[1]):
    _, version, saves, rate, callers, pause, load, body = line.split(' ', 7)
    rows[(saves, int(rate), int(callers), pause, version)].append((float(load), json.loads(body)))
order = []
for key in rows:
    if key[:4] not in order:
        order.append(key[:4])
mean = lambda values: sum(values) / len(values)
print('Each line is the mean of the runs of one version. cpu = processors in use by the whole test program.')
for cell in order:
    saves, rate, callers, pause = cell
    print(f"\nTABLE saves={saves} per second={rate or 'no pause'} callers={callers} "
          f"reads={'none' if pause == '-' else 'pause ' + pause + ' ms'}")
    for version in ('old', 'new', 'pace'):
        runs = rows.get(cell + (version,), [])
        if not runs:
            continue
        outcomes = collections.Counter()
        for _, body in runs:
            outcomes.update(body['outcomes'])
        get = lambda name, part: mean([body[name][part] for _, body in runs])
        print(f"  {version}: cpu {mean([b['cpu_seconds'] / b['seconds'] for _, b in runs]):.2f}, load {mean([l for l, _ in runs]):.1f}; "
              f"saves {sum(b['save_ms']['n'] for _, b in runs):.0f}, ms p50 {get('save_ms', 'p50'):.1f} p95 {get('save_ms', 'p95'):.1f} max {get('save_ms', 'max'):.0f}; "
              f"published after ms p50 {get('publish_ms', 'p50'):.0f} p95 {get('publish_ms', 'p95'):.0f} max {get('publish_ms', 'max'):.0f}")
        if pause != '-':
            print(f"       reads {sum(b['read_ms']['n'] for _, b in runs):.0f}, ms p50 {get('read_ms', 'p50'):.0f} p95 {get('read_ms', 'p95'):.0f} max {get('read_ms', 'max'):.0f}; "
                  f"attempts per read p50 {get('attempts', 'p50'):.1f} p95 {get('attempts', 'p95'):.1f} max {max(b['attempts']['max'] for _, b in runs):.0f}; {dict(outcomes)}")
PY
}

write_test() {
  cat <<'GO'
//go:build gortex_mcp_shard1

package mcp

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	mcplib "github.com/mark3labs/mcp-go/mcp"
	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/indexer"
)

// One client asks for fresh callers again and again while another one saves the
// file the answer comes from. Prints how often a read starts over, what it
// costs, and how long the saves and their publication take.
//
//	SAVES    none, tool (edit_file), disk (written by another program), others
//	         (edit_file on eight files that do not call the target) or every
//	         (one edit during each attempt: no attempt can succeed)
//	RATE     saves per second, 0 = without a pause
//	PAUSE    milliseconds between two reads, empty = nobody reads
//	CALLERS  how many functions of the file call the target
//	LENGTH   seconds
func TestFreshCallersWhileTheFileIsSaved(t *testing.T) {
	number := func(name string, fallback int) int {
		if n, err := strconv.Atoi(os.Getenv(name)); err == nil {
			return n
		}
		return fallback
	}
	saves, reader := os.Getenv("SAVES"), os.Getenv("PAUSE") != ""
	pause := time.Duration(number("PAUSE", 0)) * time.Millisecond
	rate, callers := number("RATE", 0), number("CALLERS", 20)
	length := time.Duration(number("LENGTH", 12)) * time.Second
	t.Setenv("GORTEX_QUERY_LOG", filepath.Join(t.TempDir(), "query-log.jsonl"))
	t.Setenv(batchTransactionDirEnv, filepath.Join(t.TempDir(), "transactions"))

	f := newSharedReceiptFixture(t)
	path := filepath.Join(f.root, "main.go")
	source := func(version int) []byte {
		var b strings.Builder
		b.WriteString("package main\n\nfunc Target() {}\n")
		for i := range callers - 1 {
			fmt.Fprintf(&b, "\nfunc Caller%d() int {\n\tTarget()\n\treturn %d\n}\n", i, i)
		}
		fmt.Fprintf(&b, "\nfunc Edited() int {\n\tTarget()\n\treturn %d // edited\n}\n", version)
		return []byte(b.String())
	}
	const others = 8
	for i := range others {
		require.NoError(t, os.WriteFile(filepath.Join(f.root, fmt.Sprintf("other%d.go", i)),
			fmt.Appendf(nil, "package main\n\nfunc Other%d() int {\n\treturn 0 // edited\n}\n", i), 0o600))
	}
	require.NoError(t, os.WriteFile(path, source(0), 0o600))
	require.Eventually(t, func() bool {
		for i := range others {
			if f.server.graph.GetNode(fmt.Sprintf("other%d.go::Other%d", i, i)) == nil {
				return false
			}
		}
		return f.server.graph.GetNode("main.go::Edited") != nil
	}, 15*time.Second, 5*time.Millisecond)

	var (
		mu                   sync.Mutex
		saveTook, publishing []time.Duration
		waiting              sync.WaitGroup
		saved                int
		versions             [others]int // of each edited file
		attempts             atomic.Int64
		measuring            atomic.Bool
	)
	add := func(to *[]time.Duration, took time.Duration) {
		mu.Lock()
		defer mu.Unlock()
		*to = append(*to, took)
	}
	save := func() error {
		saved++
		if saves == "disk" {
			content := source(saved)
			started := time.Now()
			err := os.WriteFile(path+".new", content, 0o600)
			if err == nil {
				err = os.Rename(path+".new", path)
			}
			add(&saveTook, time.Since(started))
			return err
		}
		file, turn := "main.go", 0
		if saves == "others" {
			turn = saved % others
			file = fmt.Sprintf("other%d.go", turn)
		}
		versions[turn]++
		offer := &sharedReceiptOffer{ticket: make(chan *indexer.MutationTicket, 1), started: time.Now()}
		ctx := context.WithValue(f.contexts[0], sharedReceiptOfferKey{}, offer)
		body, err := sharedReceiptJSON(f.server, ctx, 1000+saved, "edit_file", map[string]any{
			"path":       file,
			"old_string": fmt.Sprintf("return %d // edited", versions[turn]-1), "new_string": fmt.Sprintf("return %d // edited", versions[turn]),
			"expected_occurrences": 1, "format": "json", "max_bytes": 0,
		})
		add(&saveTook, time.Since(offer.started))
		if err != nil {
			return err
		}
		if err := json.Unmarshal(body["mutation_receipt"], &offer.receipt); err != nil {
			return err
		}
		waiting.Add(1)
		go func() {
			defer waiting.Done()
			var ticket *indexer.MutationTicket
			select {
			case ticket = <-offer.ticket:
			case <-ctx.Done():
				return
			}
			record, found := f.server.mutationCommits.byReceipt(offer.receipt)
			if !found {
				return
			}
			record.mu.RLock()
			publication := record.publicationReceipt
			record.mu.RUnlock()
			value, _ := f.server.mutationReceipts.Load(publication)
			receipt, _ := value.(*mutationReceipt)
			if receipt == nil {
				return
			}
			select {
			case <-receipt.done:
			case <-ctx.Done():
				return
			}
			if at := ticket.TierState().RelationsAt; !at.IsZero() {
				add(&publishing, at.Sub(offer.started))
			}
		}()
		return nil
	}

	freshReadReplaceProbe = func() { attempts.Add(1) }
	t.Cleanup(func() { freshReadReplaceProbe = nil })
	if saves == "every" {
		captured, found := f.server.facades.legacy("get_callers")
		require.True(t, found)
		f.server.addTool(captured.tool, func(ctx context.Context, req mcplib.CallToolRequest) (*mcplib.CallToolResult, error) {
			result, err := captured.handler(ctx, req)
			if measuring.Load() {
				if err := save(); err != nil {
					t.Error(err)
				}
			}
			return result, err
		})
	}

	outcomes := map[string]int{}
	var readTook, tries []time.Duration // tries counts attempts, one "nanosecond" each
	read := func(id int) string {
		before, started := attempts.Load(), time.Now()
		result, err := externalVersionRegisteredCall(f.server, f.contexts[1], id, "get_callers", sharedReceiptCallersArguments())
		if measuring.Load() {
			readTook = append(readTook, time.Since(started))
			tries = append(tries, time.Duration(attempts.Load()-before))
		}
		if err != nil {
			return err.Error()
		}
		if result.IsError {
			var refusal struct {
				Code string `json:"error_code"`
			}
			if json.Unmarshal([]byte(resultText(result)), &refusal) == nil && refusal.Code != "" {
				return "refused: " + refusal.Code
			}
			return "refused without a code: " + resultText(result)[:min(60, len(resultText(result)))]
		}
		body, err := sharedReceiptJSONBody(result)
		if err != nil {
			return err.Error()
		}
		var edges []struct{ From, To, Kind string }
		if err := json.Unmarshal(body["edges"], &edges); err != nil {
			return err.Error()
		}
		found := 0
		for _, edge := range edges {
			if edge.To == "main.go::Target" && edge.Kind == "calls" {
				found++
			}
		}
		// Longer lists are cut to the default limit.
		if found == 0 || callers <= 40 && found != callers {
			return fmt.Sprintf("wrong: %d of %d callers", found, callers)
		}
		return "answered"
	}
	require.Equal(t, "answered", read(1))

	measuring.Store(true)
	var before, after syscall.Rusage
	require.NoError(t, syscall.Getrusage(syscall.RUSAGE_SELF, &before))
	begin := time.Now()
	end := begin.Add(length)
	var writing sync.WaitGroup
	if saves == "tool" || saves == "disk" || saves == "others" {
		writing.Add(1)
		go func() {
			defer writing.Done()
			for n := 0; time.Now().Before(end); n++ {
				if rate > 0 {
					time.Sleep(time.Until(begin.Add(time.Duration(n) * time.Second / time.Duration(rate))))
				}
				if err := save(); err != nil {
					t.Error(err)
					return
				}
			}
		}()
	}
	if reader {
		for id := 2; time.Now().Before(end); id++ {
			outcomes[read(id)]++
			time.Sleep(pause)
		}
	}
	writing.Wait()
	elapsed := time.Since(begin)
	if rest := time.Until(end); rest > 0 {
		time.Sleep(rest)
		elapsed = length
	}
	require.NoError(t, syscall.Getrusage(syscall.RUSAGE_SELF, &after))
	measuring.Store(false)
	waiting.Wait()

	spent := func(r syscall.Rusage) time.Duration { return time.Duration(r.Utime.Nano() + r.Stime.Nano()) }
	percentile := func(values []time.Duration, p float64, unit time.Duration) float64 {
		if len(values) == 0 {
			return 0
		}
		sorted := slices.Sorted(slices.Values(values))
		return float64(sorted[min(len(sorted)-1, int(p*float64(len(sorted))))]) / float64(unit)
	}
	summary := func(values []time.Duration, unit time.Duration) map[string]float64 {
		return map[string]float64{"n": float64(len(values)), "p50": percentile(values, .5, unit), "p95": percentile(values, .95, unit), "max": percentile(values, 1, unit)}
	}
	raw, err := json.Marshal(map[string]any{
		"seconds": elapsed.Seconds(), "cpu_seconds": (spent(after) - spent(before)).Seconds(), "outcomes": outcomes,
		"attempts": summary(tries, 1), "read_ms": summary(readTook, time.Millisecond),
		"save_ms": summary(saveTook, time.Millisecond), "publish_ms": summary(publishing, time.Millisecond),
	})
	require.NoError(t, err)
	fmt.Printf("CELL %s\n", raw)
}
GO
}

main
exit
