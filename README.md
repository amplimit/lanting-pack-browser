# Lanting Pack Browser

Lanting was called Havn up to its release 0.3.8, and this repository was `havn-pack-browser`. This version works with Lanting 0.4.0 and later; the gateway versions this README names before 0.4.0 are Havn's.

Browser-automation capability pack for [Lanting](https://github.com/amplimit/lanting) agents — adds the
ability to drive Chromium against SPAs, logged-in pages, and any JS-rendered
content that `web_fetch` can't see.

This is a **pack**, not a feature: Lanting ships zero skills (spec §1.5 / §11),
and capabilities like browser automation that don't fit Lanting's
infrastructure-only mandate live in their own repos. Install with two
commands; uninstall by deleting one directory.

## What this is, what it isn't

- ✅ A **bundled skill** (`SKILL.md`) that teaches an agent's LLM how to drive
  Microsoft's [`@playwright/cli`](https://github.com/microsoft/playwright-cli)
  via the `shell` tool the agent already has.
- ✅ A **setup script** that installs Node, `playwright-cli` and
  Playwright's own Chromium build into `/opt/lanting/` once on the host.
  All agents on the host share that one install — no per-agent download,
  no 150 MB-per-agent disk waste.
- ❌ **Not** a lanting-core change. Nothing in `crates/` of the main repo is
  patched. Browser-aware policy flags / Landlock browser profile / cgroup
  bumps are deferred until a concrete user asks for the easy-button
  experience (see "Future" below).

## Why playwright-cli, not Playwright MCP / computer-use

| Path                            | Token cost (30-step flow) | Loop quality     | Setup |
|---------------------------------|--------------------------:|------------------|-------|
| **playwright-cli (this pack)**  |          ~25 K            | DOM-aware, fast  | one script |
| Playwright MCP                  |          ~115 K           | DOM-aware, slow  | MCP server lifecycle |
| computer-use (screenshot/click) |          5–10× MCP        | Visual, fragile  | needs Xvfb + display server |

DOM-text understanding is well ahead of screenshot understanding in 2026
models, and CLI invocations cost ~4× fewer tokens than MCP wraps. Microsoft
themselves recommend the CLI path in the playwright-cli README.

## Prereqs

- Linux host (Debian/Ubuntu tested; setup.sh has notes for adapting other distros).
- `apt-get`: `setup.sh` runs `playwright-cli install-browser --with-deps`,
  which installs Chromium's system libraries (libnss3, libgbm1,
  libasound2t64, ...) with apt-get. Without them `playwright-cli open`
  fails with `Host system is missing dependencies`. On a host without
  apt-get, install those libraries yourself and run `setup.sh` with
  `LANTING_PACK_SKIP_DEPS=1`.
- A Lanting agent whose policy allows `can_use_shell: true` (default).
- ≥ 1 GB free disk for the Chromium download.

## Install

### 1. Run the host installer

```bash
git clone https://github.com/amplimit/lanting-pack-browser /tmp/lanting-pack-browser
cd /tmp/lanting-pack-browser
sudo ./setup.sh                    # installs to /opt/lanting/, idempotent
```

What it puts on the host:

| Path | What |
|------|------|
| `/opt/lanting/node` | Node.js 22 or later: a tarball install, or links to the `node`, `npm` and `npx` already on the host's PATH |
| `/opt/lanting/playwright-cli` | `@playwright/cli` 0.1.27, its launcher `playwright-cli`, the config `cli.config.json`, the settings `settings.conf` (see "Settings"), and under `.browsers` Playwright's `chromium-headless-shell` (what Playwright runs for headless Chromium, and playwright-cli runs headless) and `ffmpeg` (for video recording) |
| `/usr/local/bin/playwright-cli` | a link to the launcher |

The version of `@playwright/cli` is pinned, and with it the Playwright
and Chromium builds; `LANTING_PLAYWRIGHT_CLI_VERSION` installs another
one, at your risk. Without a config, `@playwright/cli` looks for Google
Chrome in `/opt/google/chrome`, which this pack does not install, so the
launcher sets `PLAYWRIGHT_MCP_CONFIG` to `cli.config.json`
(`"browserName": "chromium"`), which `open` and `attach` read. A config
named with `--config`, or a `.playwright/cli.config.json` in the current
directory, takes precedence over it.

### Settings

`/opt/lanting/playwright-cli/settings.conf` holds the operator's
settings for all agents on the host. `setup.sh` writes it only when it
is absent, so a re-run keeps your edits:

```sh
# Browsers one agent may run at once; 0: no limit.
max_browsers=2
# Close a browser left idle this long (minutes); 0: never; at most 35791
# (about 24.8 days), a larger value reads as 35791.
idle_minutes=10
```

The launcher reads it on every command, so an edit applies to the next
command an agent runs, with no restart of the gateway or the agents
(agents see the directory through their read-only mount). Only these two
keys with a whole number count; other lines are ignored, the file is
never run as a script, and a missing file or key takes the default
above. `setup.sh` creates the file with mode 0644, since agents read it
under their own uid; if an agent cannot read it, the launcher says so on
stderr at every command and uses the defaults.

- **A session per chat.** An agent runs its chats concurrently. When a
  command gives no `-s`/`--session`, the launcher names its session after
  the chat it runs for (`$LANTING_CHAT`, which the Lanting gateway sets
  for shell commands, amplimit/lanting#514), so two chats do not drive
  the same page. Without `$LANTING_CHAT` every chat shares the CLI's
  `default` session, as before.
- **`idle_minutes`.** A browser left without a command this long closes
  (the CLI's own default is one hour). `open --idle-timeout=<ms>`
  overrides it for one session. At most 35791 (about 24.8 days): the
  browser's idle timer is a Node `setTimeout`, which fires at once for a
  delay above 2^31-1 ms, so a larger value reads as 35791.
- **`max_browsers`.** Before an `open` that would start a browser, the
  launcher counts the agent's live sessions (those `playwright-cli list
  --all` shows, plus `open`s still starting). At `max_browsers` it starts
  nothing and fails with a message that names the open sessions and tells
  the agent to close one or wait. Reopening a session that is already
  open is not refused. The count and the `open`s starting are kept under
  a lock in the agent's `~/.cache/lanting-playwright-cli`, so chats
  opening together cannot pass the cap.

Sizing: Chromium with one tab takes about 250-300 MB, more on a heavy
page, and all of an agent's browsers count against its `memory_mb` with
the agent's own runtime. Set `memory_mb` to about 300 MB times the
browsers you expect the agent to run at once (at most `max_browsers`),
plus what the agent needs without a browser; see step 2 for the
minimum.

### 2. Wire the install into Lanting config

`setup.sh` only places files on the host. To make Chromium actually
work *inside* an agent's namespace you need to declare two things in
your Lanting gateway config (`$LANTING_CONFIG`, else `~/.config/lanting/config.toml`
of the user the gateway runs as: `/root/.config/lanting/config.toml` under
Lanting's systemd unit). Lanting provides each
of these as a generic primitive — the gateway never knows it's the
browser pack that needs them.

Append this block to your config and restart the gateway:

```toml
# Make the Node / playwright-cli install (Chromium included) visible to
# agents. Mirror-bound at the same absolute path on the host and inside
# the agent namespace.
[[extra_mounts]]
path = "/opt/lanting/node"
mode = "ro"

[[extra_mounts]]
path = "/opt/lanting/playwright-cli"
mode = "ro"

# Chromium uses POSIX shared memory for renderer-process IPC. The
# default agent namespace has no /dev/shm, and Chromium crashes on
# any non-trivial page without it. 1 GiB matches what lanting spec §16
# documents for browser workloads.
[[tmpfs_mounts]]
path = "/dev/shm"
size_mb = 1024
```

The pack needs no seccomp allowance: leave `[seccomp] allow_extra`
alone. Chromium runs without its own sandbox (see "Security notes"), so
it makes none of the calls Lanting's blocklist holds back; tested with
`open` on real sites and Lanting's full blocklist. Earlier versions of
this README asked for `allow_extra = ["pivot_root", "userfaultfd",
"user_namespaces"]`; if you added those for the browser, remove them and
restart the gateway. They opened calls the agents do not need, and
`userfaultfd` and nested user namespaces are common aids to privilege
escalation.

Optionally override the agent DNS servers — defaults to public
resolvers; override for internal DNS / Pi-hole / DoH:

```toml
[network]
agent_dns = ["9.9.9.9", "149.112.112.112"]   # Quad9, for example
# agent_pool_cidr = "10.42.0.0/16"           # only override on CIDR conflicts (VPN / Docker / k8s)
```

Then check the agent's **network access** and raise its **memory
limit**. Chromium with one tab sits at ~250 MiB idle and 700–900 MiB on
a JS-heavy SPA.

Network access is one of three settings, on the agent's settings page
(or `PATCH /agents/{id}/web` with `egress_allowed` and `egress_proxy`):
off; allowed domains, through the gateway's egress proxy; or every
public address. Agents get `[network] default_egress` when they are
created, which is `allowlist` (allowed domains, through the proxy)
unless the operator sets `off` or `all`. Through the proxy, a domain on
neither list waits for the owner's answer in the dashboard chat, and
tools reach the proxy through `HTTP_PROXY`/`HTTPS_PROXY`; a tool that
does not use those variables has no network there (see the Lanting
README's Security Model). In multi-user mode the owner's role must
allow egress (`permissions.can_access_network` and
`network_policy.egress_allowed`). A change applies on the agent's next
start.

The memory limit is `resource_limits.memory_mb` in the agent's policy
(512 by default). 1024 is the minimum; 1536–2048 is comfortable for the
default `max_browsers=2`. Below ~1024 the agent is OOM-killed on the
first big page load.

- **Team roles** (multi-user): `lanting role set-policy <role-id>
  <policy-file>` replaces a team role's whole policy with a JSON file,
  and keys the file leaves out take their defaults. Start from the
  current one, which `lanting role show <role-id>` prints after
  `policy:`, save it to a file, set `"memory_mb": 1536` under
  `resource_limits`, then:

  ```bash
  lanting role set-policy <role-id> ./role.json
  ```

  Team admins can make the same edit on the dashboard's team roles page.
  In multi-user mode an agent's own override cannot go above its role.
- **An agent's own override** (`config.policy`), on a single-user
  gateway, whose users hold no team role (they get the defaults):
  `PATCH /agents/{id}` with `config.policy` replaces the stored override
  as a whole, so send the agent's current `config.policy` (from
  `GET /agents/{id}`) with `resource_limits.memory_mb` added.

### 3. Drop the skill into agents that should use the browser

Agent workspaces are under the gateway's `workspace_root`, by default
`~/.local/share/lanting/agents` of the user the gateway runs as
(`/root/.local/share/lanting/agents` under Lanting's systemd unit). Only root
can enter an agent's directory, and the workspace belongs to the
agent's own uid, so copy as root and hand the skill to that owner:

```bash
# replace <agent-id> with the UUID of the agent you want to enable browser for
WS=/root/.local/share/lanting/agents/<agent-id>/workspace
mkdir -p "$WS/skills/browser"
cp SKILL.md "$WS/skills/browser/SKILL.md"
chown -R --reference="$WS" "$WS/skills/browser"
```

Restart the agent so the runtime indexes the new skill:

```bash
lanting agent stop <agent-id> && lanting agent start <agent-id>
```

The agent's LLM will now see the `browser` skill in its retrieval set
and pull it into context whenever a user asks for something that needs
a real browser.

## Verify

In a webchat session with the enabled agent:

```
You: 请用浏览器去 https://example.com 把页面标题告诉我
Agent: (uses shell to call playwright-cli, snapshots the page, reads the title)
```

If the agent says it can't use a browser, check:

1. The skill file exists at the right path (`workspace/skills/browser/SKILL.md`).
2. The agent's policy has `can_use_shell: true`.
3. `which playwright-cli` returns `/usr/local/bin/playwright-cli` from a
   host shell, a link to `/opt/lanting/playwright-cli/playwright-cli`.

If `playwright-cli open` fails with `Chromium distribution 'chrome' is
not found at /opt/google/chrome/chrome`, the CLI did not get the pack's
config: the install predates it (re-run `setup.sh`), the caller passed
its own `--config`, or the agent's current directory has a
`.playwright/cli.config.json` without `"browserName": "chromium"`. If it
fails with `Host system is missing dependencies`, the host lacks
Chromium's system libraries: re-run `setup.sh` without
`LANTING_PACK_SKIP_DEPS`, or install the libraries the message lists.

## Uninstall

```bash
sudo rm -rf /opt/lanting/node /opt/lanting/playwright-cli /usr/local/bin/playwright-cli
# and remove the SKILL.md from any agent workspaces you copied it into
```

## What lives in this repo

```
SKILL.md            content injected into the agent's system prompt — teaches
                    the LLM when to use browser vs web_fetch + the playwright-
                    cli command surface
setup.sh            host-side installer for Node + playwright-cli + Chromium
launcher.sh         the playwright-cli launcher setup.sh installs: session per
                    chat, idle timeout, cap on browsers, from settings.conf
test/launcher.sh    tests of the launcher with a stand-in for the CLI
                    (bash test/launcher.sh; see the file for what it needs)
README.md           you're reading it
LICENSE             Apache-2.0
```

## How this works under Lanting

lanting-core ships **no** browser-aware code. Two generic primitives
in lanting-core are what make this pack work; the gateway / spawner /
runtime apply them mechanically without knowing they're for a browser.

| Lanting primitive | What this pack uses it for |
|----------------|----------------------------|
| `[[extra_mounts]]` (Lanting spec §4.1) | Bind-mounts `/opt/lanting/{node,playwright-cli}` into the agent namespace so the LLM's `shell` calls find the binaries. A path that does not exist on the host is skipped, not an error. |
| `[[tmpfs_mounts]]` (Lanting spec §16.2) | Mounts a 1 GiB tmpfs at `/dev/shm` so Chromium's renderer-process IPC works on non-trivial pages. |

The pack does not use `[seccomp] allow_extra`: the agent keeps Lanting's
full syscall blocklist.

There is no `can_run_browser` policy bit. There is no per-pack code in
lanting-core. Add a different pack later — same mechanism, no Lanting change.

## Security notes

With `"browserName": "chromium"` and no `chromiumSandbox` setting,
Playwright launches Chromium on Linux with `--no-sandbox`: Chromium's own
renderer sandbox is off. (The agent is uid 0 inside its user namespace,
and Chromium refuses to run as root without `--no-sandbox`, so
`"chromiumSandbox": true` would stop it from starting.) What contains the
browser is the Lanting agent it is launched from: a namespace +
Landlock + seccomp + cgroup envelope (spec §4.1), with the default
seccomp blocklist, the same as for any other tool the agent runs. A page
that exploits the renderer gets the agent's access, its workspace and
network included, not the host's. The composition is fine for
trusted-tenant workloads (the agent's own user driving their own
browser); it is **not** sufficient for adversarial multi-tenant where
you'd want the operator to additionally enforce per-domain allowlists.

If you're driving login-state pages, treat the cookie jar in the agent's
workspace as sensitive — same hygiene as `~/.netrc`.

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE).
