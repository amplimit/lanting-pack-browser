#!/usr/bin/env bash
#
# lanting-pack-browser — host installer
#
# Installs Node.js, @playwright/cli and Playwright's Chromium build into
# /opt/lanting/ once on the host. All lanting agents on the host share the
# install — no per-agent download. Idempotent: re-running installs the
# pinned version in place.
#
# Tested on Debian 12 / Ubuntu 24.04. Other distros: read the comments in
# install_node.

set -euo pipefail

PREFIX="${LANTING_PACK_PREFIX:-/opt/lanting}"
NODE_VERSION="${LANTING_NODE_VERSION:-22}"   # LTS-current
# An exact version: @playwright/cli pins its playwright-core, and that pins
# the Chromium build. Raise it only after `playwright-cli open` works with
# the new version inside an agent.
PLAYWRIGHT_CLI_VERSION="${LANTING_PLAYWRIGHT_CLI_VERSION:-0.1.27}"
PACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '\033[1;36m[pack]\033[0m %s\n' "$*"; }
err() { printf '\033[1;31m[pack]\033[0m %s\n' "$*" >&2; }

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        err "this script writes under $PREFIX — re-run with sudo, or set LANTING_PACK_PREFIX to a writable path"
        exit 1
    fi
}

install_node() {
    if command -v node >/dev/null 2>&1; then
        local installed_major
        installed_major=$(node -v | sed 's/^v//' | cut -d. -f1)
        if [ "$installed_major" -ge "$NODE_VERSION" ]; then
            log "node $(node -v) already on PATH (≥ $NODE_VERSION) — skipping"
            mkdir -p "$PREFIX/node/bin"
            ln -sf "$(command -v node)" "$PREFIX/node/bin/node"
            ln -sf "$(command -v npm)"  "$PREFIX/node/bin/npm"
            ln -sf "$(command -v npx)"  "$PREFIX/node/bin/npx"
            return
        fi
        log "node $(node -v) is older than $NODE_VERSION; installing newer in $PREFIX/node"
    else
        log "node not on PATH; installing in $PREFIX/node"
    fi

    # Tarball install — keeps lanting-pack-browser self-contained, no nodesource repo gunk.
    local arch url tmp
    arch="$(uname -m)"
    case "$arch" in
        x86_64) arch=x64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) err "unsupported arch: $arch"; exit 4 ;;
    esac
    # Resolve "current LTS in series N" — request the well-known latest-vN url
    url="https://nodejs.org/dist/latest-v${NODE_VERSION}.x/$(curl -fsSL "https://nodejs.org/dist/latest-v${NODE_VERSION}.x/" \
        | grep -oE "node-v[0-9.]+-linux-${arch}.tar.xz" | head -1)"
    if [ -z "${url%*/}" ]; then
        err "couldn't resolve Node tarball URL — check your network or set LANTING_NODE_VERSION"
        exit 4
    fi
    tmp="$(mktemp -d)"
    log "fetching $url"
    curl -fsSL "$url" -o "$tmp/node.tar.xz"
    rm -rf "$PREFIX/node"
    mkdir -p "$PREFIX/node"
    tar -xJf "$tmp/node.tar.xz" -C "$PREFIX/node" --strip-components=1
    rm -rf "$tmp"
    log "node $("$PREFIX/node/bin/node" -v) installed at $PREFIX/node"
}

installed_browsers() {
    find "$PREFIX/playwright-cli/.browsers" -mindepth 1 -maxdepth 1 -type d -printf '%f ' 2>/dev/null || true
}

install_playwright_cli() {
    log "installing @playwright/cli ($PLAYWRIGHT_CLI_VERSION) into $PREFIX/playwright-cli"
    mkdir -p "$PREFIX/playwright-cli"
    cd "$PREFIX/playwright-cli"
    cat > package.json <<JSON
{
  "name": "lanting-pack-browser-runtime",
  "private": true,
  "dependencies": {
    "@playwright/cli": "$PLAYWRIGHT_CLI_VERSION"
  }
}
JSON
    # npm starts with `#!/usr/bin/env node`: the node just installed in
    # $PREFIX/node is not on PATH on a host that had none.
    PATH="$PREFIX/node/bin:$PATH" "$PREFIX/node/bin/npm" install --omit=dev --no-fund --no-audit --silent

    # Without a config, @playwright/cli opens the "chrome" channel
    # (/opt/google/chrome), which this pack does not install. This config
    # names Playwright's own Chromium build instead.
    cat > "$PREFIX/playwright-cli/cli.config.json" <<'JSON'
{
  "browser": {
    "browserName": "chromium"
  }
}
JSON

    # The operator's settings, read by the launcher on every command.
    # Written only when absent: re-running setup.sh keeps the operator's
    # edits. Mode 0644 whatever root's umask, as the agents read it under
    # their own uid; the launcher warns when it cannot.
    if [ ! -e "$PREFIX/playwright-cli/settings.conf" ]; then
        cat > "$PREFIX/playwright-cli/settings.conf" <<'CONF'
# lanting-pack-browser settings. The playwright-cli launcher reads this
# file on every command, so an edit applies to the next command, with no
# restart. Only these keys with a whole number count; other lines are
# ignored, and a key that is missing takes its default.

# Browsers one agent may run at once; 0: no limit.
max_browsers=2
# Close a browser left idle this long (minutes); 0: never; at most 35791
# (about 24.8 days), a larger value reads as 35791.
idle_minutes=10
CONF
        chmod 0644 "$PREFIX/playwright-cli/settings.conf"
        log "wrote $PREFIX/playwright-cli/settings.conf"
    else
        log "kept $PREFIX/playwright-cli/settings.conf"
    fi

    # The launcher (launcher.sh in this repo, which says what it sets up):
    # runs @playwright/cli with the node in $PREFIX/node, a session per
    # chat, the idle timeout and the cap on browsers from settings.conf.
    install -m 0755 "$PACK_DIR/launcher.sh" "$PREFIX/playwright-cli/playwright-cli"

    # playwright-cli runs the browser headless, and Playwright drives
    # chromium-headless-shell for headless Chromium, so the full Chromium
    # build is not installed. --with-deps installs the system libraries it
    # needs (libnss3, libgbm1, ...) with apt-get; on hosts without apt-get,
    # install them yourself and set LANTING_PACK_SKIP_DEPS=1.
    local deps=(--with-deps)
    if [ "${LANTING_PACK_SKIP_DEPS:-0}" = 1 ]; then
        deps=()
        log "installing chromium-headless-shell and ffmpeg (system libraries skipped)"
    else
        log "installing chromium-headless-shell, ffmpeg and their system libraries"
    fi
    "$PREFIX/playwright-cli/playwright-cli" install-browser "${deps[@]}" --only-shell chromium >/dev/null
    log "installed under $PREFIX/playwright-cli/.browsers: $(installed_browsers)"

    # Put the launcher on PATH. Agents see /usr/local/bin, but the link
    # points into $PREFIX/playwright-cli, so the gateway config still has
    # to mount $PREFIX/playwright-cli and $PREFIX/node (README step 2).
    ln -sf "$PREFIX/playwright-cli/playwright-cli" /usr/local/bin/playwright-cli
    log "symlinked $PREFIX/playwright-cli/playwright-cli → /usr/local/bin/playwright-cli"
}

verify() {
    log "verifying"
    local node_v cli_version
    node_v="$("$PREFIX/node/bin/node" -v)"
    cli_version="$("$PREFIX/playwright-cli/playwright-cli" --version 2>&1 | head -1 || true)"
    log "  node:           $node_v"
    log "  playwright-cli: ${cli_version:-(no output — check install)}"
    log "  browsers:       $(installed_browsers)"
    log "  settings:       $PREFIX/playwright-cli/settings.conf"

    cat <<NEXT

Done. Next, as in the README:

1. Add the [[extra_mounts]] for $PREFIX/node and $PREFIX/playwright-cli,
   the /dev/shm tmpfs and the seccomp names to the gateway config, then
   restart the gateway.

2. For each agent that should use the browser, as root (this path is the
   default workspace_root under Lanting's systemd unit):

  WS=/root/.local/share/lanting/agents/<agent-id>/workspace
  mkdir -p "\$WS/skills/browser"
  cp "$PACK_DIR/SKILL.md" "\$WS/skills/browser/SKILL.md"
  chown -R --reference="\$WS" "\$WS/skills/browser"
  lanting agent stop <agent-id> && lanting agent start <agent-id>

Then in a webchat, ask the agent to use a browser for a page web_fetch can't
read. The agent's LLM picks up the SKILL.md from its workspace at session
start and knows what to do.
NEXT
}

main() {
    require_root
    log "lanting-pack-browser setup → $PREFIX"
    install_node
    # @playwright/cli's `install-browser chromium` step (run inside
    # install_playwright_cli) downloads Playwright's vendored
    # chromium-headless-shell — that's what the CLI actually drives.
    # No system Chromium needed; pulling apt's chromium on Ubuntu 24+
    # gets a snap-shim that doesn't work in agent namespaces anyway.
    install_playwright_cli
    verify
}

main "$@"
