# Lanting Pack Browser

The browser pack of [Lanting](https://github.com/amplimit/lanting): with it an
agent drives a headless Chromium, for pages `web_fetch` cannot read (single-page
apps, logins, pages that need clicks or forms).

It installs Microsoft's
[`@playwright/cli`](https://github.com/microsoft/playwright-cli), which the
agent runs with its `shell` tool, and a skill (`SKILL.md`) that says when and
how to use it. The page reaches the model as text, not screenshots, and each
action is one short command: for a flow of 30 steps, about 25,000 tokens, where
Playwright's MCP server takes about 115,000.

## Install

Needs Lanting 0.4.4 or later on x86_64 or aarch64, 1.5 GB of free disk during
the install (about 450 MB of it stays), and network access to nodejs.org,
registry.npmjs.org and Playwright's download servers. On Debian and Ubuntu it
installs Chromium's system libraries and fonts with apt-get when some are
missing; on other systems install them yourself first.

```bash
sudo lanting pack install browser
```

Then enable it, as the operator, for each agent that should use it: the
agent's settings page, **More**, **packs**. That places the skill in the agent's
workspace, raises its limits to 1024 MB of memory and 256 processes where they
are lower, and restarts it. A role that allows less has to be raised first.
Neither step restarts the gateway.

The agent needs network access and the `shell` tool. With access to allowed
domains only (the default), the browser goes through the gateway's proxy, and
the owner is asked about a domain that is on no list, for each host a page
loads from.

To check, ask the agent to open `https://example.com` in the browser and tell
you the title.

`sudo lanting pack update browser` installs a newer release. The settings are
kept, and running agents use it from their next command. One that brings another
Chromium closes the browsers that are open; the agents open them again. An
update that fails leaves the installed version working.

## Settings

On the dashboard's packs page, or in
`/opt/lanting/playwright-cli/settings.conf`, for all agents of the host. A
change applies to the next command.

| Setting | Default | What |
|---------|---------|------|
| `max_browsers` | 2 | Browsers one agent may run at once; 0: no limit |
| `idle_minutes` | 10 | Minutes without a command after which a browser closes; 0: never |

Chromium takes about 300 MB with one tab and 700-900 MB on a heavy page, all
counted in the agent's memory limit. 1024 MB is the least; 1536-2048 is
comfortable for two browsers. Each also adds 50 or more to the agent's
processes: raise `pids_max` above 256 with `max_browsers`.

Each chat has a browser session of its own, so two chats of an agent do not
drive the same page. An `open` beyond `max_browsers` starts nothing and tells
the agent which sessions are open.

## Remove

```bash
sudo lanting pack remove browser
```

Disable the pack for its agents too, which takes the skill out of their
workspaces. The system libraries stay.

## From an install made by setup.sh

Before 0.2.0 this pack was installed with `sudo ./setup.sh`, mounts written in
`config.toml` and `SKILL.md` copied by hand. To hand such an install to
`lanting pack`:

1. `sudo lanting pack install browser`. It takes over
   `/opt/lanting/playwright-cli` and keeps `settings.conf`. It closes the
   browsers open at that moment; the agents open them again.
2. For each agent that has the skill, remove the skill `browser` (on its skills
   page, or by moving `skills/browser` out of its workspace), then enable the
   pack. Enabling leaves a `skills/browser` that is there as it is, with the old
   text.
3. Take the pack's entry out of `/etc/lanting/components.toml`, and the
   `[[extra_mounts]]` of `/opt/lanting/node` and `/opt/lanting/playwright-cli`
   and the `[[tmpfs_mounts]]` of `/dev/shm` out of `config.toml`, unless
   something else needs them. Until then they do no harm: config.toml's entry
   is used where the pack has the same one. The gateway reads `config.toml` when
   it next restarts.
4. This pack no longer uses `/opt/lanting/node`: delete it if nothing else does.

## Security

Chromium runs without its own sandbox (`--no-sandbox`), as the agent is root in
its user namespace, where Chromium refuses to start with it. What contains it
is the agent's sandbox: namespaces, Landlock, seccomp with Lanting's full
blocklist, and cgroup limits. A page that exploits the renderer gets what the
agent has, its workspace and network included, not the host. Keep the agent's
network to allowed domains if it visits pages you do not trust.

Saved logins (`state-save`) are files in the agent's workspace: treat them as
passwords.

If you added `allow_extra` under `[seccomp]` for an early version of this pack,
remove it.

## From source

The pack is this repository; its archive is made with `git archive`:

```bash
git archive --prefix=lanting-pack-browser/ -o lanting-pack-browser.tar.gz HEAD
sudo lanting pack install ./lanting-pack-browser.tar.gz --unsigned-ok
```

`setup.sh` says what goes where. Node.js is pinned there with its SHA-256,
`@playwright/cli` and with it the Chromium build in `runtime/package-lock.json`.
`bash test/launcher.sh` tests the launcher.

To release, set `version` in `pack.toml` and `pack_version` in `SKILL.md`, and
push the tag `v<version>`: the workflow builds, signs and publishes the archive.

## License

Apache License, Version 2.0. See [LICENSE](LICENSE).
