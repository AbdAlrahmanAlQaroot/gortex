#!/bin/bash
# A program can start `gortex mcp` for another project than its own folder. The session has to stay in that
# project until the program itself changes its folder.
# The real program in three versions.
set -uo pipefail
new=$(git rev-parse HEAD^) base=$(git rev-parse HEAD^^)
W=$RUNNER_TEMP/w; mkdir -p "$W"
for v in v0.64.14 "$base" "$new"; do
  git worktree add -q --detach "$W/src-$v" "$v" && (cd "$W/src-$v" && go build -o "$W/gortex-$v" ./cmd/gortex) || exit 1
done
cat > "$W/session.py" <<'PY'
import json, os, pathlib, queue, subprocess, sys, threading, time

binary, root = sys.argv[1], pathlib.Path(sys.argv[2])
root.mkdir()
root = root.resolve()
for d in ('home', 'tmp', 'host', 'project'):
    (root / d).mkdir()
env = {k: v for k, v in os.environ.items() if not k.startswith(('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_', 'PWD', 'OLDPWD'))}
env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'), GORTEX_DAEMON_LOGFILE=str(root / 'log'),
           GORTEX_POTION_DOWNLOAD='0', GORTEX_TOOLS='full', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
(root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[init]\n\tdefaultBranch = main\n')


def run(*a, cwd=root):
    r = subprocess.run(a, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    if r.returncode:
        print(*a, 'exit code', r.returncode, r.stdout[-600:], r.stderr[-600:], flush=True)
    return r


def repo(name):
    p = root / name
    (p / 'go.mod').write_text(f'module example.com/{name}\n\ngo 1.22\n')
    (p / f'{name}.go').write_text(f'package {name}\n\nfunc OnlyIn{name.title()}() int {{ return 1 }}\n')
    run('git', 'init', '-q', cwd=p)
    run('git', 'add', '.', cwd=p)
    run('git', 'commit', '-qm', 'start', cwd=p)
    return p


def track(p):
    """A daemon that has just started refuses for a moment, and the command itself does not wait."""
    for n in range(1, 61):
        r = subprocess.run([binary, 'track', str(p)], cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        if r.returncode == 0:
            print(f'indexed {p.name} at attempt {n}', flush=True)
            return
        time.sleep(1)
    print(f'RESULT BAD {p.name} could not be indexed: exit code {r.returncode} {r.stderr[-600:]}', flush=True)
    sys.exit(1)


class Session:
    def __init__(self, cwd):
        self.n, self.replies = 0, queue.Queue()
        self.p = subprocess.Popen([binary, 'mcp'], cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'folder-check', 'version': '1'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        for text in self.p.stdout:
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                self.replies.put(m)

    def send(self, m):
        self.p.stdin.write(json.dumps(m) + '\n')
        self.p.stdin.flush()

    def rpc(self, method, params):
        self.n += 1
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            m = self.replies.get(timeout=120)
            if m['id'] == self.n:
                return m

    def sees(self):
        """Which of the three functions the session finds, or the error."""
        found = []
        for name in ('OnlyInHost', 'OnlyInProject', 'OnlyInWorktree'):
            m = self.rpc('tools/call', {'name': 'search_symbols', 'arguments': {'query': name, 'format': 'json'}})
            text = json.dumps(m.get('error') or m['result'])
            if 'error' in m or m['result'].get('isError'):
                return text.replace(str(root), '')[:260]
            if f'func {name}' in text or f'::{name}' in text:
                found.append(name)
        return found


def wait(what, ask, want, limit=120):
    start, got = time.time(), None
    while time.time() - start < limit:
        got = ask()
        if got == want:
            break
        time.sleep(2)
    print(f'RESULT {"ok " if got == want else "BAD"} {what}: {got}' + ('' if got == want else f', expected {want}'), flush=True)


host, project = repo('host'), repo('project')
worktree = root / 'worktree'
run('git', 'worktree', 'add', '-q', '-b', 'feature', str(worktree), cwd=project)
(worktree / 'more.go').write_text('package project\n\nfunc OnlyInWorktree() int { return 2 }\n')
print(run(binary, 'version').stdout.strip().split('\n')[0], flush=True)
run(binary, 'daemon', 'start', '--detach')
track(project)
os.chdir(project)
s = Session(project)
wait('started in the project by a program that is there too', s.sees, ['OnlyInProject'])
os.chdir(host)
s = Session(project)
wait('started for the project by a program in another folder, which is not indexed', s.sees, ['OnlyInProject'], 20)
track(host)
h = Session(host)
wait('started in the other folder, now indexed too', h.sees, ['OnlyInHost'])
s = Session(project)
wait('started for the project by a program in that folder', s.sees, ['OnlyInProject'], 20)
os.chdir(worktree)
wait('after the program went into a worktree of the project', s.sees, ['OnlyInProject', 'OnlyInWorktree'])
os.chdir(host)
wait('after the program went back', s.sees, ['OnlyInProject'], 20)
run(binary, 'daemon', 'stop')
PY
for v in v0.64.14 "$base" "$new"; do
  echo; echo "== $v"
  python3 "$W/session.py" "$W/gortex-$v" "$W/r-${v:0:8}" 2>&1 | tee "$W/out"
  [ "${PIPESTATUS[0]}" = 0 ] || { echo "RESULT BAD script failed"; tail -5 "$W/r-${v:0:8}/log"; }
done
# "$W/out" now holds the lines of the tested version: every one of its six steps has to be right.
good=$(grep -c '^RESULT ok' "$W/out") bad=$(grep -c '^RESULT BAD' "$W/out")
echo "RESULT tested version: $good steps right, $bad wrong"
[ "$good" = 6 ] && [ "$bad" = 0 ]
