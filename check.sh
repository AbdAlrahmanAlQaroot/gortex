#!/usr/bin/env bash
# v0.64.14 indexes a small project. A newer version opens that store, which measures its index statistics while it is still
# small, and then indexes a large project in it. Do lookups walk whole generations until the statistics are measured again?
# main, pull request 2802 with three small changes merged with that main, and the same with the index named in two
# statements. Each load prints its time, the daemon's processor time, and every change of the edge statistics with the plan
# of a lookup by target that names no index.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
main=137d7a34c55fbf0129f9d00a1cfa6cd587e1294d
release=9c9e5c224a63a3d6104ede376fc38ddbf76a17e2
changed=fc65f9c19dc5412690a8de521040a4f9b1d8fd35
named=9264e9dec110183f75da6d26fd63d6cf6ba1f508
work=${RUNNER_TEMP:-/tmp}/grown
mkdir -p "$work"
for c in $release $main $changed $named; do git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }; done
git clone -q . "$work/repo" && git -C "$work/repo" checkout -q --detach $main || exit 1
mkdir -p "$work/small" && git -C "$work/small" init -q || exit 1
printf 'module example.com/small\n\ngo 1.24\n' > "$work/small/go.mod"
for i in $(seq 8); do
	{ echo "package small"; for k in $(seq 6); do printf '\n// F%d_%d calls the next one.\nfunc F%d_%d(n int) int {\n\tif n <= 0 {\n\t\treturn 0\n\t}\n\treturn F%d_%d(n-1) + 1\n}\n' $i $k $i $k $((i % 8 + 1)) $k; done; } > "$work/small/f$i.go"
done
git -C "$work/small" add . && git -C "$work/small" -c user.name=check -c user.email=check@example.com commit -q -m small || exit 1
cat > "$work/watch.py" <<'PY'
import sqlite3,sys,time
file,start,last=sys.argv[1],time.time(),None
while True:
    try:
        c=sqlite3.connect('file:'+file+'?mode=ro',uri=True,timeout=1)
        rows=c.execute("SELECT idx, stat FROM sqlite_stat1 WHERE idx IN ('edges_by_from_line_kind','edges_by_kind','edges_by_to') ORDER BY idx").fetchall()
        newest=c.execute('SELECT max(id) FROM edges').fetchone()[0]
        if rows!=last:
            key='to_key IN (SELECT key FROM symbol_ids WHERE text IN (?,?,?))' if c.execute("SELECT 1 FROM sqlite_master WHERE name='symbol_ids'").fetchone() else 'to_id IN (?,?,?)'
            plan=[r[3] for r in c.execute(f'EXPLAIN QUERY PLAN DELETE FROM edges WHERE {key} AND view_gen=?',('a','b','c',0)) if ' edges' in r[3]]
            print(f'    {time.time()-start:6.0f} s, highest edge row {newest}: '+', '.join(f'{i} {s}' for i,s in rows)+f'; {plan}',flush=True); last=rows
        c.close()
    except sqlite3.Error: pass
    time.sleep(.5)
PY
run() { # <side> <command>: with folders of its own for each load
	local side=$1; shift
	env -i PATH="$PATH" HOME="$work/$side.home" XDG_CONFIG_HOME="$work/$side.home" XDG_CACHE_HOME="$work/$side.home" XDG_DATA_HOME="$work/$side.home" XDG_RUNTIME_DIR="$work/$side.home" TMPDIR="$work/$side.tmp" \
		GOCACHE="$(go env GOCACHE)" GOMODCACHE="$(go env GOMODCACHE)" GOPATH="$(go env GOPATH)" GORTEX_DAEMON_SOCKET="$work/$side.sock" GORTEX_DAEMON_PIDFILE="$work/$side.pid" GORTEX_DAEMON_LOGFILE="$work/$side.daemon.log" GORTEX_POTION_DOWNLOAD=0 "$@"
}
ticks() { awk '{print $14 + $15}' "/proc/$1/stat" 2>/dev/null; }
quiet() { # <pid>: until the daemon uses less than a fifth of a processor for 20 s and has no child
	local still=0 last=0 now end=$((SECONDS + 2700))
	while [ $still -lt 20 ] && [ $SECONDS -lt $end ]; do
		sleep 1; now=$(ticks "$1") || break
		if [ $((now - last)) -gt 20 ] || pgrep -P "$1" > /dev/null; then still=0; else still=$((still + 1)); fi
		last=$now
	done
}
begin() { # <side> <version>: starts a daemon on the side's store and sets pid
	run "$1" "$work/$2/gortex" daemon start --backend-path "$work/$1.sqlite" --http-addr 127.0.0.1:7701 >> "$work/$1.out" 2>&1 &
	for _ in $(seq 300); do curl -fsS -m 3 -o /dev/null http://127.0.0.1:7701/v1/health 2>/dev/null && break; sleep 1; done
	pid=$(pgrep -f "daemon start --backend-path $work/$1.sqlite" | tail -1)
}
finish() { # <side> <version>
	(cd "$work/repo" && run "$1" "$work/$2/gortex" daemon stop) > /dev/null 2>&1
	for _ in $(seq 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
}
load() { # <version> <number>
	local version=$1 side=$1$2 pid start before
	mkdir -p "$work/$side.home" "$work/$side.tmp"
	echo "=== $version ${!version}"; df -BG --output=avail "$work" | tail -1
	begin "$side" release
	(cd "$work/small" && run "$side" "$work/release/gortex" track --loading-wait 10m "$work/small") > "$work/$side.track" 2>&1 || { tail -n 30 "$work/$side.track" "$work/$side.out"; return 1; }
	quiet "$pid"; finish "$side" release
	echo "    -- small project indexed by v0.64.14; the newer version opens the store"
	: > "$work/$side.out"; rm -f "$work/$side.daemon.log"
	begin "$side" "$version"; quiet "$pid"
	python3 "$work/watch.py" "$work/$side.sqlite" & local watch=$!
	sleep 2
	start=$SECONDS before=$(ticks "$pid"); echo "    -- the large project now"
	(cd "$work/repo" && run "$side" "$work/$version/gortex" track --loading-wait 40m "$work/repo") > "$work/$side.track" 2>&1 || { tail -n 30 "$work/$side.track" "$work/$side.out"; return 1; }
	local tracked=$((SECONDS - start)); quiet "$pid"
	echo "RESULT ok   $version: usable after $tracked s, quiet after $((SECONDS - start - 20)) s, $(( ($(ticks "$pid") - before) / 100 )) s of processor time"
	grep -hE 'planner stats' "$work/$side.out" "$work/$side.daemon.log" 2>/dev/null | cut -c1-260 | tail -8
	finish "$side" "$version"
	kill "$watch"; wait "$watch" 2>/dev/null; rm -rf "$work/$side".*
}
bad=0
for side in release main changed named; do
	git worktree add -q --detach "$work/$side" "${!side}" && (cd "$work/$side" && go build -o gortex ./cmd/gortex) || { echo "RESULT BAD  $side does not build"; exit 1; }
done
order='main changed named'; [ "${PART:-1}" = 1 ] || order='named changed main'
for version in $order; do load $version 1 || bad=1; done
[ $bad = 0 ] || echo 'RESULT BAD  a load failed'
exit $bad
