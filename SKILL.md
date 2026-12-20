---
name: browser
description: Drive a real Chromium browser via Microsoft's playwright-cli. Use when web_fetch can't see the page (SPA, login required, JS-rendered content, click/fill/scroll needed). Otherwise prefer web_fetch.
metadata:
  lanting:
    source: pack
    pack: lanting-pack-browser
    pack_version: "0.1.0"
  requires:
    bins: [playwright-cli]
    install: "see https://github.com/amplimit/lanting-pack-browser"
---

# Browser automation (lanting-pack-browser)

You can drive a real Chromium browser by calling the `playwright-cli` binary
through your `shell` tool. This skill covers **when to reach for the
browser** and **lanting-specific hygiene**. The full command surface is
maintained by Microsoft and lives bundled with the binary — read it on
demand:

```bash
file_read /opt/lanting/playwright-cli/node_modules/@playwright/cli/skills/playwright-cli/SKILL.md
```

Reading it once at the start of a browser-heavy task is cheaper than guessing
commands and burning iterations on `unknown command` errors.

## Decide first: web_fetch or browser?

`web_fetch` is faster, cheaper, leaves no session state. Use the browser only
when web_fetch demonstrably can't help.

| Situation                                       | Use         |
|-------------------------------------------------|-------------|
| Static HTML, server-rendered, REST/JSON API     | `web_fetch` |
| OG metadata, RSS, sitemap, robots.txt           | `web_fetch` |
| Body looks like `<div id="root"></div>` + script tag (React shell) | browser |
| Need to click / fill a form / scroll / hover    | browser     |
| Page requires login state (cookies / auth)      | browser     |
| Data rendered after a `fetch()` in JS           | browser     |
| Infinite-scroll feed                            | browser     |
| File download triggered by a button             | browser     |

If you're unsure, try `web_fetch` first; switching costs almost nothing.
Switching the other way (browser → web_fetch) is cheaper than re-running a
multi-step browser flow.

## Mental model

`playwright-cli` is **stateful**: the browser persists across invocations.
You issue one shell command per action.

The interaction loop is:

1. `playwright-cli open <url>` (or `goto`)
2. `playwright-cli snapshot` → CLI prints the path of a YAML file under
   `.playwright-cli/` in the current directory
3. `file_read` that path to see the accessibility tree
4. Use the `e<n>` / `f0e<n>` element refs from the snapshot in subsequent
   commands (`click e15`, `fill e7 "..."`, etc.)
5. **Re-snapshot after any state change** (navigation, click that re-renders,
   modal). Refs are valid only against the most recent snapshot.

## Minimal example

```bash
shell: playwright-cli open https://example.com
shell: playwright-cli snapshot
# → .playwright-cli/page-2026-05-05T03-42-11-123Z.yml
file_read: .playwright-cli/page-2026-05-05T03-42-11-123Z.yml
# pick the ref of what you want, e.g. e3 for "More information…" link
shell: playwright-cli click e3
shell: playwright-cli snapshot --filename=after-click.yaml
file_read: after-click.yaml
shell: playwright-cli close
```

For anything beyond this — keyboard, drag, network mocking, multiple tabs,
cookies, evaluating JS expressions, recording video, etc. — `file_read` the
canonical SKILL.md (path above). It's ~500 lines of accurate, vendor-
maintained command docs.

## Which browser

This pack installs Playwright's headless Chromium
(`chromium-headless-shell`) and nothing else. `playwright-cli open` gets
the pack's config, which names it. Don't pass `--browser` (its values,
chrome, msedge, firefox and webkit, are not installed) or `--headed`
(there is no display, and the headed Chromium build is not installed). If you pass your own `--config`, or your current directory
has a `.playwright/cli.config.json`, that config replaces the pack's: put
`"browser": {"browserName": "chromium"}` in it.

## lanting-specific hygiene

- **Workspace is the right place to write.** `playwright-cli` lets you
  pick where snapshots / screenshots / PDFs / state.json land — keep them
  inside your agent workspace (current directory by default). Don't write
  to `/tmp` for anything you want again later.
- **Login state is sensitive.** When you `state-save auth.json`, treat
  that file like a credential. Don't read its contents back to the user
  unless asked. Don't copy the contents into typed memory via
  `memory_remember`. The path can go in memory ("login state for site X
  saved at workspace/.playwright-cli/auth.json"), the value can't.
- **Close when done.** `playwright-cli close` ends the browser session.
  Leaving sessions open doesn't break anything — they share the agent's
  cgroup memory cap — but a hung browser eating ~300 MB is noisy and
  visible in `lanting status`.
- **Don't loop forever.** If a page is hostile / flaky after 2-3
  attempts, stop. Take a `screenshot --full-page`, share it with the
  user, and decide together. Your iteration cap will end the loop with
  nothing to show otherwise.
- **Re-snapshot rule, redux.** Every time the page state changes
  (navigation completes, a click triggers re-render, a modal opens or
  closes), re-snapshot before using new refs. The most common error mode
  is "ref e21 not found" because you tried to use a stale ref.

## Errors specific to this pack

| Error                                              | Likely cause                                | Fix |
|----------------------------------------------------|---------------------------------------------|-----|
| `playwright-cli: command not found`                | Pack isn't installed on this host          | Tell the user to run lanting-pack-browser's `setup.sh` |
| `Chromium distribution 'chrome' is not found at /opt/google/chrome/chrome` | `open` ran without the pack's config: your own `--config` or `.playwright/cli.config.json` lacks `browserName`, you passed `--browser chrome`, or the install predates the config | Fix or drop your config and `--browser`; otherwise tell the user to re-run lanting-pack-browser's `setup.sh` |
| `Host system is missing dependencies to run browsers` | Chromium's system libraries are not installed on the host | Tell the user to re-run lanting-pack-browser's `setup.sh` without `LANTING_PACK_SKIP_DEPS` |
| `Browser closed unexpectedly` immediately on open  | No `/dev/shm` in the agent namespace, the agent's memory limit, or `"chromiumSandbox": true` in a config (Chromium refuses its sandbox as root) | Tell the user: the pack's README step 2 covers `/dev/shm` and the memory limit |
| `Executable doesn't exist at .../chromium...`      | You passed `--headed` (only the headless build is installed), `setup.sh`'s `install-browser` step didn't finish, or `PLAYWRIGHT_BROWSERS_PATH` points elsewhere | Drop `--headed`; otherwise tell the user to re-run setup.sh with PLAYWRIGHT_BROWSERS_PATH unset |

For everything else, the canonical SKILL.md's error table covers more.

## Don't use the browser as a fancy curl

If your task is "fetch this REST endpoint and parse the JSON", that's
`web_fetch`. Spinning up Chromium for it costs ~300 MB of memory and 1-2 s of
startup vs `web_fetch`'s ~50 ms and zero RAM. The user is paying tokens for
both your decisions and the browser's screenshots; pick the cheap path when
it works.
