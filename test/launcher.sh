#!/usr/bin/env bash
#
# Tests of launcher.sh: settings, a session per chat, the idle timeout,
# the cap on browsers and concurrent opens. Run: bash test/launcher.sh
#
# The launcher runs from a copy in a temporary $PREFIX whose node is a
# stand-in: it runs the launcher's inline script with a real node and
# @playwright/cli, so sessions are counted by the CLI's own code, and it
# stands in for the CLI, writing down the session, idle timeout and
# arguments it gets. Its `open` makes the session live: a session file and
# a listening socket, as a browser daemon leaves.
#
# Needs bash, flock(1) and /proc, and:
# - a real node: $NODE, else /opt/lanting/node/bin/node, else node on PATH;
# - @playwright/cli: $PLAYWRIGHT_CLI_DIR, a directory holding
#   node_modules/@playwright/cli, else /opt/lanting/playwright-cli (what
#   setup.sh installs), else npm installs the version setup.sh pins into
#   the temporary directory (needs npm and the network).
#
# The checks are strings eval'd by check(), so they are single-quoted.
# shellcheck disable=SC2016,SC2034

set -u

repo="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"

if [ -n "${NODE:-}" ]; then
    real_node="$NODE"
elif [ -x /opt/lanting/node/bin/node ]; then
    real_node=/opt/lanting/node/bin/node
else
    real_node="$(command -v node)" || { echo "test: no node; set NODE" >&2; exit 2; }
fi
command -v flock > /dev/null || { echo "test: needs flock(1)" >&2; exit 2; }
[ -r /proc/$$/stat ] || { echo "test: needs /proc" >&2; exit 2; }

tmp="$(mktemp -d)"
daemon_pids="$tmp/daemon-pids"
: > "$daemon_pids"
stop_daemons() {
    local pid
    while read -r pid; do kill "$pid" 2> /dev/null; done < "$daemon_pids"
    : > "$daemon_pids"
}
trap 'stop_daemons; cd /; rm -rf "$tmp"' EXIT

# A path as node sees it (Windows' Git Bash hands node C:/... paths).
native() {
    if command -v cygpath > /dev/null; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

if [ -n "${PLAYWRIGHT_CLI_DIR:-}" ]; then
    cli_dir="$PLAYWRIGHT_CLI_DIR"
elif [ -d /opt/lanting/playwright-cli/node_modules/@playwright/cli ]; then
    cli_dir=/opt/lanting/playwright-cli
else
    version="$(sed -n 's/^PLAYWRIGHT_CLI_VERSION="${LANTING_PLAYWRIGHT_CLI_VERSION:-\(.*\)}"$/\1/p' "$repo/setup.sh")"
    cli_dir="$tmp/cli"
    echo "test: installing @playwright/cli@$version into $cli_dir"
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm install --prefix "$cli_dir" --no-audit --no-fund --silent \
        "@playwright/cli@$version" > /dev/null || { echo "test: npm install failed" >&2; exit 2; }
fi
[ -d "$cli_dir/node_modules/@playwright/cli" ] || { echo "test: no @playwright/cli in $cli_dir" >&2; exit 2; }

prefix="$tmp/prefix"
mkdir -p "$prefix/node/bin" "$prefix/playwright-cli"
ln -s "$cli_dir/node_modules" "$prefix/playwright-cli/node_modules"
cp "$repo/launcher.sh" "$prefix/playwright-cli/playwright-cli"
chmod +x "$prefix/playwright-cli/playwright-cli"
launcher="$prefix/playwright-cli/playwright-cli"
conf="$prefix/playwright-cli/settings.conf"

cat > "$prefix/node/bin/node" <<'STUB'
#!/usr/bin/env bash
# Stand-in for node: the launcher's inline script runs with the real node;
# anything else is the CLI, written down here.
if [ "$1" = -e ]; then
    [ -z "${STUB_HELPER_FAIL:-}" ] || exit 1
    exec "$REAL_NODE" "$@"
fi
cli="$1"; shift
parsed="$("$REAL_NODE" -e '
const path = require("path");
const r = require("module").createRequire(process.argv[1]);
const { parseArgs } = r("playwright-core/lib/tools/cli-client/program");
const lib = path.join(path.dirname(r.resolve("playwright-core/package.json")), "lib/tools/cli-client");
const { resolveSessionName } = require(path.join(lib, "registry.js"));
const a = parseArgs(process.argv.slice(2));
console.log(a._[0] + " " + resolveSessionName(a.session));
' -- "$cli" "$@")"
cmd="${parsed%% *}"
session="${parsed#* }"
lock_fds=0
for fd in /proc/$$/fd/*; do
    case "$(readlink "$fd" 2> /dev/null)" in
        *lanting-playwright-cli/lock) lock_fds=$((lock_fds + 1)) ;;
    esac
done
printf 'RUN cmd=%s session=%s idle=%s lockfds=%s args=%s\n' \
    "$cmd" "$session" "${PLAYWRIGHT_MCP_IDLE_TIMEOUT:-}" "$lock_fds" "$*" >> "$LOG"
if [ "$cmd" = open ]; then
    sleep "${OPEN_DELAY:-0}"
    "$FAKE_DAEMON" "$session"
fi
STUB
chmod +x "$prefix/node/bin/node"

# Makes session $1 live: a session file naming a socket that listens.
cat > "$tmp/fake-daemon" <<'DAEMON'
#!/usr/bin/env bash
name="$1"
case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) socket="\\\\.\\pipe\\launcher-test-$name-$$" ;;
    *) socket="$SOCKET_DIR/$name-$$.sock" ;;
esac
dir="$SESSION_DIR/abcdef0123456789"
mkdir -p "$dir"
# From /, so that the test can remove the directory it was started in.
(cd / && exec "$REAL_NODE" -e 'require("net").createServer(c => c.destroy()).listen(process.argv[1], () => console.log("up"));' \
    "$socket") > "$dir/$name.up" 2>&1 &
echo $! >> "$DAEMON_PIDS"
for _ in $(seq 100); do grep -q up "$dir/$name.up" 2> /dev/null && break; sleep 0.05; done
workspace="$PWD"
if command -v cygpath > /dev/null; then workspace="$(cygpath -w "$PWD")"; fi
SOCKET="$socket" NAME="$name" WORKSPACE="$workspace" "$REAL_NODE" -e '
const e = process.env;
process.stdout.write(JSON.stringify({ name: e.NAME, socketPath: e.SOCKET, version: "0.1.27", workspaceDir: e.WORKSPACE, cli: {} }));
' > "$dir/$name.session"
DAEMON
chmod +x "$tmp/fake-daemon"

export REAL_NODE="$real_node"
export FAKE_DAEMON="$tmp/fake-daemon"
export DAEMON_PIDS="$daemon_pids"
export SOCKET_DIR="$tmp/sock"
export LOG="$tmp/run/log"
ERR="$tmp/run/err"

pass=0
fail=0
check() {
    if eval "$2"; then
        pass=$((pass + 1)); echo "ok   $1"
    else
        fail=$((fail + 1)); echo "FAIL $1"
        echo "     log: $(cat "$LOG" 2> /dev/null)"
        echo "     err: $(cat "$ERR" 2> /dev/null)"
    fi
}
reset() {
    stop_daemons
    cd "$tmp" || exit 2
    rm -rf "${tmp:?}/run" "${SOCKET_DIR:?}"
    mkdir -p "$tmp/run/work/.playwright" "$tmp/run/cache" "$SOCKET_DIR"
    export SESSION_DIR="$tmp/run/daemon"
    PWTEST_DAEMON_SESSION_DIR="$(native "$SESSION_DIR")"
    export PWTEST_DAEMON_SESSION_DIR
    export XDG_CACHE_HOME="$tmp/run/cache"
    unset LANTING_CHAT PLAYWRIGHT_CLI_SESSION PLAYWRIGHT_MCP_IDLE_TIMEOUT STUB_HELPER_FAIL OPEN_DELAY
    rm -f "$conf"
    : > "$LOG"
    : > "$ERR"
    cd "$tmp/run/work" || exit 2
}
run() { "$launcher" "$@" 2>> "$ERR"; }
opening="$tmp/run/cache/lanting-playwright-cli/opening"

# Settings
reset; run snapshot
check "no settings.conf: idle 10 min" 'grep -q "idle=600000 " "$LOG"'
reset
printf '# comment\r\nmax_browsers = 3\r\nidle_minutes=007\nidle_minutes=abc\nmax_browsers=$(touch %s/pwned)\nunknown=5\n  idle_minutes =  8  ' "$tmp/run" > "$conf"
run snapshot
check "settings parsed: CRLF, spaces, leading zeros, last line without newline" 'grep -q "idle=480000 " "$LOG"'
check "settings never run" '[ ! -e "$tmp/run/pwned" ]'
reset; printf 'idle_minutes=0\n' > "$conf"; run snapshot
check "idle_minutes=0 passes 0 (never)" 'grep -q "idle=0 " "$LOG"'
reset; printf 'idle_minutes=35791\n' > "$conf"; run snapshot
check "idle_minutes=35791 kept" 'grep -q "idle=2147460000 " "$LOG"'
reset; printf 'idle_minutes=999999\n' > "$conf"; run snapshot
check "idle_minutes above 35791 reads as 35791" 'grep -q "idle=2147460000 " "$LOG"'
reset; printf 'idle_minutes=3\n' > "$conf"; chmod 000 "$conf"
if [ -r "$conf" ]; then
    echo "skip settings.conf unreadable (this user reads it anyway)"
else
    run snapshot
    check "settings.conf unreadable: warns, defaults" 'grep -q "cannot read" "$ERR" && grep -q "idle=600000 " "$LOG"'
fi
chmod 644 "$conf"
reset; export PLAYWRIGHT_MCP_IDLE_TIMEOUT=1234; run snapshot
check "caller PLAYWRIGHT_MCP_IDLE_TIMEOUT kept" 'grep -q "idle=1234 " "$LOG"'
reset; run open --idle-timeout=5000 https://example.com
check "--idle-timeout passed through untouched" 'grep -q "args=open --idle-timeout=5000 https://example.com" "$LOG"'

# Session per chat
reset; run snapshot
check "no LANTING_CHAT: CLI default" 'grep -q "session=default " "$LOG"'
reset; export LANTING_CHAT='webchat:ab/1 x'; run snapshot
check "LANTING_CHAT sanitised" 'grep -q "session=webchat-ab-1-x " "$LOG"'
reset; export LANTING_CHAT='会话1'; run snapshot
check "non-ASCII chat id becomes hyphens" 'grep -qE "session=-+1 " "$LOG"'
reset; LANTING_CHAT="$(printf 'a%.0s' $(seq 150))"; export LANTING_CHAT; run snapshot
check "long chat id cut to 100" 'grep -qE "session=a{100} " "$LOG"'
reset; export LANTING_CHAT=chat1 PLAYWRIGHT_CLI_SESSION=mine; run snapshot
check "caller PLAYWRIGHT_CLI_SESSION kept" 'grep -q "session=mine " "$LOG"'
for spelling in "-s=foo" "-s foo" "--session=foo" "--session foo"; do
    reset; export LANTING_CHAT=chat1
    # shellcheck disable=SC2086
    run $spelling snapshot
    check "caller $spelling wins over the chat" 'grep -q "session=foo " "$LOG"'
done

# The cap
reset; export LANTING_CHAT=c3; "$FAKE_DAEMON" a; "$FAKE_DAEMON" b
run open https://example.com; status=$?
check "at the cap: open refused, exit 1" '[ "$status" = 1 ] && ! grep -q RUN "$LOG"'
check "refusal names the sessions and the setting" \
    'grep -q "did not open browser session '\''c3'\''" "$ERR" && grep -q "already runs 2 browsers" "$ERR" && grep -q "'\''a'\'', '\''b'\''" "$ERR" && grep -q "max_browsers in" "$ERR" && grep -q "10 minutes" "$ERR"'
: > "$ERR"; run --session=a open; status=$?
check "reopening a live session is not refused" '[ "$status" = 0 ] && grep -q "cmd=open session=a " "$LOG"'
check "the CLI does not get the lock's descriptor" 'grep -q "cmd=open session=a .*lockfds=0 " "$LOG"'
: > "$LOG"; run snapshot
check "other commands pass at the cap" 'grep -q "cmd=snapshot" "$LOG"'
: > "$LOG"; run fill e1 open
check "an argument that is the word open is not an open" 'grep -q "cmd=fill" "$LOG"'
: > "$LOG"; run open --help
check "open --help passes" 'grep -q "cmd=open" "$LOG"'
printf 'max_browsers=3\n' > "$conf"; : > "$LOG"; run open
check "an edit applies to the next command: max 3 allows it" 'grep -q "cmd=open session=c3 " "$LOG"'
printf 'max_browsers=0\n' > "$conf"; : > "$LOG"; LANTING_CHAT=c9 run open
check "max_browsers=0: no limit" 'grep -q "cmd=open session=c9 " "$LOG"'
printf 'max_browsers=2\n' > "$conf"; : > "$LOG"; : > "$ERR"; STUB_HELPER_FAIL=1 LANTING_CHAT=c10 run open
check "count fails: warns, does not block" 'grep -q "cmd=open session=c10 " "$LOG" && grep -q "could not count" "$ERR"'

reset; export LANTING_CHAT=c3
mkdir -p "$SESSION_DIR/abcdef0123456789"
printf '{"name":"dead","socketPath":"%s","version":"0.1.27"}' "$(native "$SOCKET_DIR")/none.sock" \
    > "$SESSION_DIR/abcdef0123456789/dead.session"
"$FAKE_DAEMON" a
run open; status=$?
check "a session file without a daemon does not count" '[ "$status" = 0 ] && grep -q "cmd=open session=c3 " "$LOG"'

reset; export LANTING_CHAT=c3; "$FAKE_DAEMON" a
mkdir -p "$opening"
echo "1 ghost" > "$opening/99999999"
run open; status=$?
check "a place left by a dead process is dropped" '[ "$status" = 0 ] && [ ! -e "$opening/99999999" ]'
check "the place of a finished open is removed" '[ -z "$(ls "$opening")" ]'

reset; export LANTING_CHAT=c3; "$FAKE_DAEMON" a
sleep 30 &
holder=$!
mkdir -p "$opening"
stat="$(cat "/proc/$holder/stat")"
read -r -a fields <<< "${stat##*) }"
printf '%s other\n' "${fields[19]}" > "$opening/$holder"
run open; status=$?
check "an open still starting counts" '[ "$status" = 1 ] && grep -q "'\''other'\'' (opening)" "$ERR"'
kill "$holder" 2> /dev/null; wait "$holder" 2> /dev/null

# Concurrent opens: five chats at once, cap 2, none open yet
reset; export OPEN_DELAY=2
for i in 1 2 3 4 5; do
    ( LANTING_CHAT="chat$i" run open https://example.com; echo "exit chat$i $?" >> "$tmp/run/exits" ) &
done
wait
started=$(grep -c "cmd=open" "$LOG"); refused=$(grep -c "exit chat. 1" "$tmp/run/exits")
check "concurrent opens: exactly 2 started, 3 refused (started $started, refused $refused)" '[ "$started" = 2 ] && [ "$refused" = 3 ]'
: > "$ERR"; LANTING_CHAT=chat9 OPEN_DELAY=0 run open; status=$?
check "after they are live, the next open is refused" '[ "$status" = 1 ]'
read -r first < "$daemon_pids"; kill "$first" 2> /dev/null
sleep 0.5; : > "$LOG"; LANTING_CHAT=chat9 OPEN_DELAY=0 run open; status=$?
check "after one closes, an open is allowed" '[ "$status" = 0 ] && grep -q "session=chat9" "$LOG"'

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
