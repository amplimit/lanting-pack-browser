#!/usr/bin/env bash
#
# lanting-pack-browser — the installer `lanting pack` runs, as root
#
# Installs into /opt/lanting/playwright-cli, once for all agents on the host:
#   runtime/<version>  Node.js, @playwright/cli and Playwright's Chromium
#                      (headless shell) and ffmpeg
#   current            a link to the runtime in use
#   playwright-cli     the launcher (launcher.sh), linked from /usr/local/bin
#   cli.config.json    the config the launcher gives @playwright/cli
#   settings.conf      the operator's settings, written only when absent
#   node_modules       a link into current: where SKILL.md says the CLI's
#                      own documentation is
#
# A runtime is made aside, run once, and only then switched to, so an
# install that fails (no network, a full disk) leaves the one before
# working. The directory itself stays the same across updates: agents that
# are running have it mounted and use the new runtime from their next
# command. The browsers they have open on the runtime before are closed.
#
# Versions are pinned here and in runtime/package-lock.json. Node.js is
# checked against its SHA-256, the npm packages against the lock file.
# Chromium and ffmpeg are not checked beyond HTTPS: Playwright downloads
# them from its own servers and publishes no checksums.

set -euo pipefail

# From https://nodejs.org/dist/v24.24.0/SHASUMS256.txt.
NODE_VERSION=24.24.0
NODE_SHA256_X64=dde10a3a9dc4b3a942ecd0aef322dd9ed3ad869eebe7988cfba8101efd6ea937
NODE_SHA256_ARM64=b6f6681e3560e4d61ffbcd6686e25640624276f4b6b28015647bbeee0fb9a5a8

PACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET=/opt/lanting/playwright-cli
COMMAND=/usr/local/bin/playwright-cli
# Room for the downloads and a runtime beside the one in use.
NEEDED_MB=1500
WORK=""

# shellcheck source=browsers.sh
. "$PACK_DIR/browsers.sh"

log() { printf '[browser] %s\n' "$*"; }
err() { printf '[browser] %s\n' "$*" >&2; }
cleanup() { if [ -n "$WORK" ]; then rm -rf "$WORK"; fi; }

# Runs a command quietly; its output is shown when it fails.
quietly() {
    if ! "$@" > "$WORK/log" 2>&1; then
        tail -n 40 "$WORK/log" >&2
        err "failed: $*"
        return 1
    fi
}

check_host() {
    local tool
    if [ "$(id -u)" -ne 0 ]; then
        err "run it as root: sudo lanting pack install browser"
        exit 1
    fi
    for tool in curl tar gzip sha256sum timeout; do
        if ! command -v "$tool" > /dev/null; then
            err "$tool is missing: install it first"
            exit 1
        fi
    done
    case "$(uname -m)" in
        x86_64) node_arch=x64 node_sha256="$NODE_SHA256_X64" ;;
        aarch64 | arm64) node_arch=arm64 node_sha256="$NODE_SHA256_ARM64" ;;
        *) err "no Node.js and Chromium for $(uname -m): x86_64 and aarch64 only"; exit 1 ;;
    esac
    # Agents would run whatever is there instead of the launcher.
    if [ -e "$COMMAND" ] || [ -L "$COMMAND" ]; then
        if [ "$(readlink "$COMMAND")" != "$TARGET/playwright-cli" ]; then
            err "$COMMAND is not this pack's: move it away first"
            exit 1
        fi
    fi
    mkdir -p "$TARGET"
}

check_space() {
    local available
    available="$(df -Pm "$TARGET" | awk 'NR == 2 {print $4}')"
    if [ "$available" -lt "$NEEDED_MB" ]; then
        err "$available MB free in $TARGET; the install needs $NEEDED_MB MB"
        exit 1
    fi
}

# Whether the Chromium of the runtime $1 starts on this host and shows a page.
browser_runs() {
    local shell
    shell="$(find "$1/browsers" -type f -name 'chrome-headless-shell' 2> /dev/null | head -n 1)"
    [ -n "$shell" ] || { err "no Chromium in $1"; return 1; }
    timeout 60 "$shell" --headless --no-sandbox --disable-gpu --user-data-dir="$WORK/profile" \
        --dump-dom 'data:text/html,<title>ready</title>' > "$WORK/page" 2> "$WORK/log" \
        && grep -q '<title>ready</title>' "$WORK/page"
}

# The system libraries and fonts Chromium needs, with apt-get and only when
# one is missing. needrestart, where the host has it, restarts no service.
install_libraries() {
    local node="$1/node/bin/node" playwright="$1/node_modules/playwright-core/cli.js" package missing=()
    if ! command -v apt-get > /dev/null; then
        log "no apt-get on this host: Chromium's system libraries are not installed"
        return
    fi
    if "$node" "$playwright" install-deps --dry-run chromium-headless-shell > "$WORK/log" 2>&1; then
        return
    fi
    # The dry run lists what apt would install or upgrade.
    while read -r package; do
        if [ "$(dpkg-query -W -f='${Status}' "$package" 2> /dev/null)" != 'install ok installed' ]; then
            missing+=("$package")
        fi
    done < <(sed -n 's/^  \([a-z0-9][a-z0-9.+-]*\)$/\1/p' "$WORK/log")
    if grep -q '^Missing system dependencies' "$WORK/log" && [ "${#missing[@]}" -eq 0 ]; then
        return
    fi
    log "installing Chromium's system libraries and fonts with apt-get"
    # Another apt or dpkg (unattended-upgrades, say) is waited for, five
    # minutes at most: apt-get install waits for its lock by this option,
    # which holds for this run only; apt-get update has none for its own.
    echo 'DPkg::Lock::Timeout "300";' > "$WORK/apt.conf"
    for _ in $(seq 30); do
        if env APT_CONFIG="$WORK/apt.conf" DEBIAN_FRONTEND=noninteractive \
            NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 \
            "$node" "$playwright" install-deps chromium-headless-shell > "$WORK/log" 2>&1; then
            return
        fi
        grep -q 'Could not get lock /var/lib/apt/lists/lock' "$WORK/log" || break
        sleep 10
    done
    tail -n 40 "$WORK/log" >&2
    err "Chromium's system libraries could not be installed (apt-get's output is above)"
    return 1
}

# Makes the runtime in $1, an empty directory.
make_runtime() {
    local runtime="$1" name="node-v$NODE_VERSION-linux-$node_arch"
    local url="https://nodejs.org/dist/v$NODE_VERSION/$name.tar.gz"
    log "downloading Node.js $NODE_VERSION"
    curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 --connect-timeout 20 \
        "$url" -o "$WORK/node.tar.gz"
    if ! echo "$node_sha256  $WORK/node.tar.gz" | sha256sum -c --status; then
        err "$url is not the file this pack was made with (SHA-256 $node_sha256)"
        return 1
    fi
    tar -xzf "$WORK/node.tar.gz" -C "$WORK" --no-same-owner
    rm "$WORK/node.tar.gz"

    log "installing @playwright/cli"
    cp "$PACK_DIR/runtime/package.json" "$PACK_DIR/runtime/package-lock.json" "$runtime/"
    (
        cd "$runtime"
        PATH="$WORK/$name/bin:$PATH" quietly npm ci --omit=dev --ignore-scripts \
            --no-fund --no-audit --cache "$WORK/npm"
    )
    # npm is not needed any more: only node itself is kept.
    install -D -m 0755 "$WORK/$name/bin/node" "$runtime/node/bin/node"
    install -m 0644 "$WORK/$name/LICENSE" "$runtime/node/LICENSE"

    log "downloading Chromium"
    quietly env PLAYWRIGHT_BROWSERS_PATH="$runtime/browsers" \
        "$runtime/node/bin/node" "$runtime/node_modules/@playwright/cli/playwright-cli.js" \
        install-browser --only-shell chromium
    chmod -R u=rwX,go=rX "$runtime"
}

# Removes the directory $1 of an earlier runtime, its browsers closed.
# @playwright/cli finds a session by the path it is itself installed at, so
# no command of another runtime reaches them: left open they would keep
# their memory and count towards max_browsers until they time out.
retire() {
    close_browsers "$1"
    rm -rf "$1"
}

# Puts the file $1 at $2, mode $3, in one rename.
place() {
    install -m "$3" "$1" "$WORK/placed"
    mv -T "$WORK/placed" "$2"
}

# Points the link $2 at $1 in one rename.
point() {
    ln -s "$1" "$WORK/link"
    mv -T "$WORK/link" "$2"
}

write_defaults() {
    cat > "$WORK/cli.config.json" <<'JSON'
{
  "browser": {
    "browserName": "chromium"
  }
}
JSON
    cat > "$WORK/settings.conf" <<'CONF'
# lanting-pack-browser settings, for all agents on this host: set them on
# the dashboard's packs page or here. The launcher reads this file on every
# command, so an edit applies to the next command, with no restart. Only
# these keys with a whole number count; other lines are ignored, and a key
# that is missing takes its default.

# Browsers one agent may run at once; 0: no limit.
max_browsers=2
# Minutes without a command after which a browser closes; 0: never; at most
# 35791 (about 24.8 days), a larger value reads as 35791.
idle_minutes=10
CONF
}

main() {
    local node_arch="" node_sha256="" version runtime old
    umask 022
    check_host
    # What a run that was killed left.
    rm -rf "$TARGET"/.work.*
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    WORK="$(mktemp -d "$TARGET/.work.XXXXXX")"
    mkdir -p "$WORK/tmp" "$TARGET/runtime"
    export TMPDIR="$WORK/tmp" NO_UPDATE_NOTIFIER=1

    version="$( (echo "$node_sha256"; cat "$PACK_DIR/runtime/package-lock.json") | sha256sum | cut -c 1-12)"
    runtime="$TARGET/runtime/$version"
    if [ -d "$runtime" ] && browser_runs "$runtime"; then
        log "Node.js $NODE_VERSION, @playwright/cli and Chromium are installed already"
    else
        check_space
        mkdir "$WORK/runtime"
        make_runtime "$WORK/runtime"
        install_libraries "$WORK/runtime"
        if ! browser_runs "$WORK/runtime"; then
            cat "$WORK/log" >&2
            err "Chromium does not start on this host (its output is above)"
            exit 1
        fi
        # One that is there does not run.
        rm -rf "$runtime"
        mv -T "$WORK/runtime" "$runtime"
    fi

    # Nothing in use was changed up to here; from here on nothing is
    # downloaded.
    write_defaults
    if [ ! -e "$TARGET/settings.conf" ]; then
        place "$WORK/settings.conf" "$TARGET/settings.conf" 0644
    fi
    place "$WORK/cli.config.json" "$TARGET/cli.config.json" 0644
    point "runtime/$version" "$TARGET/current"
    place "$PACK_DIR/launcher.sh" "$TARGET/playwright-cli" 0755
    # Up to 0.1.0, setup.sh installed right in $TARGET. Each of its files is
    # seen to on its own, so a run after one that was stopped here goes on.
    if [ -d "$TARGET/node_modules" ] && [ ! -L "$TARGET/node_modules" ]; then
        mv -T "$TARGET/node_modules" "$WORK/node_modules"
        log "took over the install made by setup.sh of 0.1.0"
        if [ -e /opt/lanting/node ]; then
            log "/opt/lanting/node, which that setup.sh made, is not used by this pack any more: it is left for whatever else uses it"
        fi
    fi
    if [ -d "$TARGET/.browsers" ]; then
        retire "$TARGET/.browsers"
    fi
    rm -f "$TARGET/package.json" "$TARGET/package-lock.json"
    point current/node_modules "$TARGET/node_modules"
    point "$TARGET/playwright-cli" "$COMMAND"

    for old in "$TARGET"/runtime/*; do
        if [ "$old" != "$runtime" ]; then
            retire "$old"
        fi
    done
    log "installed: playwright-cli $("$TARGET/playwright-cli" --version) in $TARGET"
}

main
