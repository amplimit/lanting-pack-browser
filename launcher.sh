#!/usr/bin/env bash
#
# lanting-pack-browser — the playwright-cli launcher
#
# setup.sh installs this file as /opt/lanting/playwright-cli/playwright-cli
# and links it from /usr/local/bin. It runs @playwright/cli's entry
# (playwright-cli.js at the package root) with the node installed with it,
# both in the runtime that the link `current`, beside this file, points at
# when the command starts, after setting up:
#
# - PLAYWRIGHT_BROWSERS_PATH: the browsers installed with the cli, not
#   the calling user's $HOME cache.
# - PLAYWRIGHT_MCP_CONFIG: cli.config.json, which names Playwright's own
#   Chromium build; `open` and `attach` read it (the browser daemon they
#   start inherits it). A config given with --config, or a
#   .playwright/cli.config.json in the current directory, takes
#   precedence over it.
# - NO_UPDATE_NOTIFIER: the version is pinned by setup.sh, and agents
#   cannot `npm install -g` over it.
# - PLAYWRIGHT_CLI_SESSION: a session per chat. The CLI uses this name
#   when the command gives no -s/--session, in whatever spelling its own
#   parser accepts. It is $LANTING_CHAT, the chat the command runs for,
#   reduced to [A-Za-z0-9_-]; without it the CLI keeps its `default`.
# - PLAYWRIGHT_MCP_IDLE_TIMEOUT: idle_minutes from settings.conf. The
#   browser daemon reads it when it starts, below an --idle-timeout given
#   to `open` or `attach`.
#
# And it refuses an `open` that would start more than max_browsers
# browsers at once (see open_within_limit).
#
# settings.conf, beside this file, is read on every call, as key=value
# lines; only the two keys below with a whole number count, anything else
# is ignored. It is never sourced. idle_minutes above 35791 reads as
# 35791 (about 24.8 days): the browser daemon's idle timer is a Node
# setTimeout, which fires at once for a delay above 2^31-1 ms, and would
# close the browser after every command.

set -u

here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
runtime="$(readlink -f "$here/current")"
node="$runtime/node/bin/node"
cli="$runtime/node_modules/@playwright/cli/playwright-cli.js"
settings="$here/settings.conf"
place=""
lock_fd=""

max_browsers=2
idle_minutes=10
idle_minutes_max=35791

read_settings() {
    local line key value
    [ -e "$settings" ] || return 0
    if [ ! -r "$settings" ]; then
        printf 'playwright-cli: cannot read %s, so the defaults apply (max_browsers=%s, idle_minutes=%s); the operator should make it readable (chmod 0644).\n' \
            "$settings" "$max_browsers" "$idle_minutes" >&2
        return 0
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        [[ $line =~ ^[[:space:]]*([a-z_]+)[[:space:]]*=[[:space:]]*([0-9]{1,6})[[:space:]]*$ ]] || continue
        key="${BASH_REMATCH[1]}"
        value="$((10#${BASH_REMATCH[2]}))"
        case "$key" in
            max_browsers) max_browsers="$value" ;;
            idle_minutes) idle_minutes="$value" ;;
        esac
    done < "$settings"
    if [ "$idle_minutes" -gt "$idle_minutes_max" ]; then
        idle_minutes="$idle_minutes_max"
    fi
}

close_lock() {
    if [ -n "$lock_fd" ]; then
        exec {lock_fd}>&-
        lock_fd=""
    fi
}

chat_session() {
    local LC_ALL=C
    local name="${LANTING_CHAT//[^A-Za-z0-9_-]/-}"
    printf '%s' "${name:0:100}"
}

# Field 22 of /proc/<pid>/stat, the process's start time: a pid and its
# start time name one process, even after the pid is reused.
start_time() {
    local stat fields
    [ -r "/proc/$1/stat" ] || return 1
    IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
    read -r -a fields <<< "${stat##*) }"
    [ -n "${fields[19]:-}" ] || return 1
    printf '%s' "${fields[19]}"
}

# Prints, for an `open`, the session it opens, then `live` or `new`, then
# the names of the other live sessions, one per line; nothing for any
# other command. It parses the arguments with @playwright/cli's own
# parser, and counts sessions the way `playwright-cli list --all` does:
# a session is a <name>.session file under the CLI's daemon directory
# ($XDG_CACHE_HOME, else ~/.cache, then ms-playwright/daemon/<workspace
# hash>/), and it is live when its daemon's socket accepts a connection.
read -r -d '' sessions_js <<'JS'
const path = require('path');
const { createRequire } = require('module');
const [entry, ...argv] = process.argv.slice(1);
const cliRequire = createRequire(entry);
const { parseArgs } = cliRequire('playwright-core/lib/tools/cli-client/program');
const lib = path.join(path.dirname(cliRequire.resolve('playwright-core/package.json')), 'lib', 'tools', 'cli-client');
const { Registry, clientKey, createClientInfo, resolveSessionName } = require(path.join(lib, 'registry.js'));
const { Session } = require(path.join(lib, 'session.js'));
const printable = text => String(text).replace(/[\x00-\x1f\x7f]/g, '?');
(async () => {
  let args;
  try {
    args = parseArgs(argv);
  } catch {
    return;
  }
  if (args._[0] !== 'open' || args.help || args.h || args.version || args.v)
    return;
  const clientInfo = createClientInfo();
  const name = printable(resolveSessionName(args.session));
  const own = clientKey(clientInfo);
  const registry = await Registry.load();
  let live = false;
  const others = [];
  for (const [key, entries] of registry.entryMap()) {
    for (const sessionEntry of entries) {
      if (!await new Session(sessionEntry).canConnect())
        continue;
      if (key === own && printable(sessionEntry.config.name) === name)
        live = true;
      else
        others.push(printable(sessionEntry.config.name));
    }
  }
  process.stdout.write([name, live ? 'live' : 'new', ...others].join('\n') + '\n');
})().catch(error => {
  process.stderr.write(String(error && error.message || error) + '\n');
  process.exit(1);
});
JS

# Refuses the `open` when max_browsers sessions are live or being opened,
# and otherwise runs it, holding a place for its session until it returns.
#
# Chats of one agent run their commands concurrently: two `open`s could
# both count one browser and start the second and third. So the count and
# the place are taken under flock(1) on a lock file, and the place is a
# file in opening/ named by this process's pid and holding its start time
# and the session name; an `open` running counts as a browser until it
# returns, by which time its session is live. A place whose process is
# gone (killed before it could remove the file) is dropped. The places are
# read before the live sessions: an `open` removes its place when it
# returns, without the lock, so read the other way round a session that
# went live meanwhile would be in neither list; read this way it is in
# one or both, and is counted once. The lock is
# held only for the count, not for the `open`, so opens do not queue
# behind a slow page; and its descriptor is closed before node starts the
# CLI, as the browser daemon the CLI leaves running would inherit it and
# hold the lock for as long as the browser runs.
#
# These files are kept beside the CLI's own session files, under
# $XDG_CACHE_HOME or ~/.cache: what shares that directory shares the
# sessions being counted, and the agent can write there, as the CLI does.
open_within_limit() {
    local state report status name state_of_name
    local -a lines others=() pending=()
    local -A seen=()
    local file pid start pending_name own_start item list count

    state="${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/lanting-playwright-cli"
    if mkdir -p "$state/opening" 2>/dev/null && : 2>/dev/null >> "$state/lock"; then
        exec {lock_fd}>> "$state/lock"
        if command -v flock > /dev/null 2>&1; then
            flock -w 30 "$lock_fd" || true
        fi
    else
        state=""
    fi

    if [ -n "$state" ]; then
        for file in "$state"/opening/*; do
            [ -f "$file" ] || continue
            pid="${file##*/}"
            pending_name=""
            start=""
            { IFS=' ' read -r start pending_name < "$file"; } 2>/dev/null || true
            if [[ $pid =~ ^[0-9]+$ ]] && [ "$pid" != "$$" ] && [ -n "$start" ] \
                && [ "$(start_time "$pid")" = "$start" ]; then
                pending+=("$pending_name")
            else
                rm -f "$file"
            fi
        done
    fi

    report="$(close_lock; "$node" -e "$sessions_js" -- "$cli" "$@")"
    status=$?
    if [ "$status" -ne 0 ]; then
        close_lock
        printf 'playwright-cli: could not count the open browser sessions, so max_browsers is not enforced for this command.\n' >&2
        exec "$node" "$cli" "$@"
    fi
    if [ -z "$report" ]; then
        close_lock
        exec "$node" "$cli" "$@"
    fi

    mapfile -t lines <<< "$report"
    name="${lines[0]}"
    state_of_name="${lines[1]:-new}"
    others=("${lines[@]:2}")

    if [ "$state_of_name" != live ]; then
        for item in "${pending[@]}"; do
            [ "$item" = "$name" ] && state_of_name=live
        done
    fi

    if [ "$state_of_name" != live ]; then
        list=""
        count=0
        for item in "${others[@]}"; do
            [ -n "$item" ] || continue
            [ -z "${seen[$item]:-}" ] || continue
            seen[$item]=1
            count=$((count + 1))
            list="${list:+$list, }'$item'"
        done
        for item in "${pending[@]}"; do
            [ -n "$item" ] || continue
            [ "$item" != "$name" ] || continue
            [ -z "${seen[$item]:-}" ] || continue
            seen[$item]=1
            count=$((count + 1))
            list="${list:+$list, }'$item' (opening)"
        done
        if [ "$count" -ge "$max_browsers" ]; then
            close_lock
            refuse "$name" "$count" "$list"
            exit 1
        fi
    fi

    if [ -n "$state" ] && own_start="$(start_time "$$")"; then
        place="$state/opening/$$"
        printf '%s %s\n' "$own_start" "$name" > "$place"
        trap 'rm -f "$place"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
    fi
    close_lock

    "$node" "$cli" "$@"
    exit $?
}

refuse() {
    local name="$1" count="$2" list="$3" wait_text
    if [ "$idle_minutes" -gt 0 ]; then
        wait_text="or wait and try again: a session closes by itself after $idle_minutes minutes without a command"
    else
        wait_text="or wait for one to close and try again"
    fi
    printf "playwright-cli: did not open browser session '%s': this agent already runs %s browsers at once (%s), the most the operator allows (max_browsers in %s), as each one holds about 300 MB of the agent's memory. Nothing was started. Close a session you no longer need with \`playwright-cli -s=<name> close\` (\`playwright-cli list --all\` lists them; leave a session another chat is still using), %s.\n" \
        "$name" "$count" "$list" "$settings" "$wait_text" >&2
}

read_settings

export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-$runtime/browsers}"
export PLAYWRIGHT_MCP_CONFIG="${PLAYWRIGHT_MCP_CONFIG:-$here/cli.config.json}"
export NO_UPDATE_NOTIFIER="${NO_UPDATE_NOTIFIER:-1}"
export PLAYWRIGHT_MCP_IDLE_TIMEOUT="${PLAYWRIGHT_MCP_IDLE_TIMEOUT:-$((idle_minutes * 60000))}"
if [ -z "${PLAYWRIGHT_CLI_SESSION:-}" ] && [ -n "${LANTING_CHAT:-}" ]; then
    session="$(chat_session)"
    if [ -n "$session" ]; then
        export PLAYWRIGHT_CLI_SESSION="$session"
    fi
fi

if [ "$max_browsers" -gt 0 ]; then
    for arg in "$@"; do
        if [ "$arg" = open ]; then
            open_within_limit "$@"
        fi
    done
fi

exec "$node" "$cli" "$@"
