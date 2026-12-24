#!/usr/bin/env bash
# Pull request 2802 stores the edges with whole numbers instead of texts, so a statement that still names a text column of the
# edges fails, and only when it runs. This looks for such statements in the merge with the next version.
# Parts 1 to 5: the Linux test suite of a pull request, with a record of every statement that SQLite refuses to compile, also
# where the program or the test goes on without a word. For the record, three functions of database/sql are wrapped in the build.
# Part 6: vet of the store package for Windows, and the calls to the database in the store package that no test of the graph, indexer, resolver, analysis, query, server
# and command packages reaches.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
git log -1 --format='tested commit %H %s' HEAD^
work=${RUNNER_TEMP:-/tmp}/statements
mkdir -p "$work"

if [ "$PART" = 6 ]; then
	# The store package needs a C compiler for Windows, because it imports the parsers.
	if sudo apt-get install -y -q gcc-mingw-w64-x86-64 > "$work/apt.txt" 2>&1; then
		if CGO_ENABLED=1 GOOS=windows GOARCH=amd64 CC=x86_64-w64-mingw32-gcc CXX=x86_64-w64-mingw32-g++ go vet ./internal/graph/store_sqlite > "$work/windows.txt" 2>&1; then echo 'RESULT ok   vet for Windows'; else echo 'RESULT BAD  vet for Windows'; tail -n 40 "$work/windows.txt" | cut -c1-300; fi
	else echo 'RESULT BAD  no C compiler for Windows'; tail -n 5 "$work/apt.txt"; fi
	go test -count=1 -timeout 80m -covermode=set -coverpkg=./internal/graph/store_sqlite -coverprofile="$work/cover.txt" ./internal/graph/... ./internal/indexer/... ./internal/resolver/... ./internal/analysis/... ./internal/reach/... ./internal/query/... ./internal/mcp/... ./cmd/gortex/... > "$work/test.txt" 2>&1
	echo "tests: exit $?"; grep -E '^\s*--- FAIL|^panic|^FAIL' "$work/test.txt" | sort | uniq -c | head -40
	python3 - "$work/cover.txt" <<'PY'
import collections, re, subprocess, sys
hit = collections.defaultdict(int)
for line in open(sys.argv[1]):
    m = re.match(r'(\S+):(\d+)\.(\d+),(\d+)\.(\d+) \d+ (\d+)', line)
    if m:
        hit[m[1], int(m[2]), int(m[4])] = max(hit[m[1], int(m[2]), int(m[4])], int(m[6]))
root = subprocess.run(['go', 'list', '-m'], capture_output=True, text=True).stdout.strip() + '/'
call = re.compile(r'\b(Query|QueryRow|Exec|Prepare)(Context)?\(|\b(schemaProbe|readIndexed|queryEdgesOf|countEdgeWrite|countNodeWrite|streamScoped\w*|scanPage|execStep)\(')
blocks = collections.Counter(bool(n) for n in hit.values())
print(f'{blocks[True]} blocks reached, {blocks[False]} not')
found = 0
for (name, a, b), n in sorted(hit.items()):
    if n:
        continue
    lines = open(name.removeprefix(root)).read().split('\n')
    calls = [(i, lines[i - 1].strip()) for i in range(a, b + 1) if call.search(lines[i - 1])]
    # only what the block itself holds, not a block inside it that was reached
    inner = [(x, y) for (other, x, y), k in hit.items() if other == name and k and a <= x and y <= b]
    calls = [(i, t) for i, t in calls if not any(x <= i <= y for x, y in inner)]
    if calls:
        f = next((re.match(r'func (?:\(\w+ \*?(\w+)\) )?(\w+)', l)[2] for l in reversed(lines[:a]) if l.startswith('func ')), '?')
        for i, t in calls:
            found += 1
            print(f'NOT REACHED {name.rsplit("/", 1)[1]}:{i} {f}: {t[:200]}')
print(f'RESULT ok   {found} calls to the database are reached by no test')
PY
	exit 0
fi

src="$(go env GOROOT)/src/database/sql/ctxutil.go"
sed -E 's/^func (ctxDriver(Prepare|Exec|Query|StmtExec|StmtQuery))\(/func \10(/; s/^import \($/import (\n\t"os"\n\t"runtime"\n\t"strings"\n\t"sync"/' "$src" > "$work/ctxutil.go"
cat >> "$work/ctxutil.go" <<'GO'

var statementTexts sync.Map

func noteStatement(query string, err error) {
	if err == nil {
		return
	}
	text := err.Error()
	for _, part := range []string{"no such column", "no such table", "no such index", "no query solution", "ambiguous column", "syntax error", "has no column", "misuse of"} {
		if !strings.Contains(text, part) {
			continue
		}
		pcs := make([]uintptr, 32)
		frames := runtime.CallersFrames(pcs[:runtime.Callers(3, pcs)])
		where := ""
		for n := 0; n < 3; {
			f, more := frames.Next()
			if !strings.HasPrefix(f.Function, "database/sql.") && f.Function != "" {
				where += " < " + f.Function[strings.LastIndex(f.Function, "/")+1:]
				n++
			}
			if !more {
				break
			}
		}
		if out, openErr := os.OpenFile(os.Getenv("STATEMENT_RECORD"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644); openErr == nil {
			q := strings.Join(strings.Fields(query), " ")
			_, _ = out.WriteString(text + " |" + where + " | " + q[:min(len(q), 700)] + "\n")
			_ = out.Close()
		}
		return
	}
}

func ctxDriverPrepare(ctx context.Context, ci driver.Conn, query string) (driver.Stmt, error) {
	stmt, err := ctxDriverPrepare0(ctx, ci, query)
	noteStatement(query, err)
	if err == nil && stmt != nil {
		statementTexts.Store(stmt, query)
	}
	return stmt, err
}

func ctxDriverExec(ctx context.Context, execerCtx driver.ExecerContext, execer driver.Execer, query string, nvdargs []driver.NamedValue) (driver.Result, error) {
	result, err := ctxDriverExec0(ctx, execerCtx, execer, query, nvdargs)
	noteStatement(query, err)
	return result, err
}

func ctxDriverQuery(ctx context.Context, queryerCtx driver.QueryerContext, queryer driver.Queryer, query string, nvdargs []driver.NamedValue) (driver.Rows, error) {
	rows, err := ctxDriverQuery0(ctx, queryerCtx, queryer, query, nvdargs)
	noteStatement(query, err)
	return rows, err
}

func ctxDriverStmtExec(ctx context.Context, si driver.Stmt, nvdargs []driver.NamedValue) (driver.Result, error) {
	result, err := ctxDriverStmtExec0(ctx, si, nvdargs)
	if err != nil {
		query, _ := statementTexts.Load(si)
		text, _ := query.(string)
		noteStatement(text, err)
	}
	return result, err
}

func ctxDriverStmtQuery(ctx context.Context, si driver.Stmt, nvdargs []driver.NamedValue) (driver.Rows, error) {
	rows, err := ctxDriverStmtQuery0(ctx, si, nvdargs)
	if err != nil {
		query, _ := statementTexts.Load(si)
		text, _ := query.(string)
		noteStatement(text, err)
	}
	return rows, err
}
GO
printf '{"Replace": {"%s": "%s"}}\n' "$src" "$work/ctxutil.go" > "$work/overlay.json"
export GOFLAGS="${GOFLAGS:-} -overlay=$work/overlay.json" STATEMENT_RECORD="$work/refused.txt"
: > "$STATEMENT_RECORD"
cat > /tmp/refused_test.go <<'GO'
package store_sqlite

import "testing"

// The record must see a refused statement, also a prepared one.
func TestRefusedStatementIsRecorded(t *testing.T) {
	s, err := Open(t.TempDir() + "/s.sqlite")
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	_, _ = s.db.Query(`SELECT refused_one FROM edges`)
	if stmt, err := s.db.Prepare(`SELECT refused_two FROM edges`); err == nil {
		_, _ = stmt.Query()
	}
}
GO
cp /tmp/refused_test.go internal/graph/store_sqlite/refused_test.go
go test -count=1 -run '^TestRefusedStatementIsRecorded$' ./internal/graph/store_sqlite > "$work/try.txt" 2>&1; rm internal/graph/store_sqlite/refused_test.go
if [ "$(grep -c 'refused_one\|refused_two' "$STATEMENT_RECORD")" -ge 2 ]; then echo 'RESULT ok   the record sees refused statements'; else echo 'RESULT BAD  the record does not work'; tail -20 "$work/try.txt"; cat "$STATEMENT_RECORD"; exit 1; fi
: > "$STATEMENT_RECORD"
groups=(indexer:1/2 indexer:2/2 mcp store rest)
group=${groups[$((PART - 1))]}
TEST_RACE=true GORTEX_TEST_DEEP=1 go run ./scripts/ci-test --partition "$group" > "$work/test.txt" 2>&1
code=$?
echo "== refused statements in $group: $(wc -l < "$STATEMENT_RECORD"), by error, place and text"
sort "$STATEMENT_RECORD" | uniq -c | sort -rn | cut -c1-900 | head -120
grep -iE 'edges|from_id|to_id|file_path' "$STATEMENT_RECORD" | grep -vE 'refused_(one|two)' | sort -u | cut -c1-900 > "$work/edges.txt"
echo "RESULT $([ -s "$work/edges.txt" ] && echo LOOK || echo 'ok  ')  $(wc -l < "$work/edges.txt") different refused statements name the edges or a file path"
grep -vE 'store_sqlite: |^=== (RUN|PAUSE|CONT)|"level":"(debug|info)"' "$work/test.txt" | grep -B 40 -A 6 -- '--- FAIL' | cut -c1-600 | tail -n 300
if [ $code = 0 ]; then echo "RESULT ok   $group, $(grep -c -- '--- PASS' "$work/test.txt") tests"
else echo "RESULT BAD  $group: $(grep -oE -- '--- FAIL: [^ ]+' "$work/test.txt" | sort -u | cut -c11- | tr '\n' ' ')"; tail -n 20 "$work/test.txt" | cut -c1-300; fi
exit $code
