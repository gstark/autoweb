# autoweb

A real Chromium browser for coding agents on macOS.

**autoweb** gives your coding agents a shared, visible Chromium window that **never steals focus**, driven from the shell. Every agent works in parallel inside its own isolated workspace while a live Dashboard lets you watch all of them at a glance—and step in with one click whenever a site needs 1Password, MFA, or a human touch.

`autoweb` is the Chromium sibling of [agweb](https://github.com/paul-nameless/agweb) (which runs on WebKit). Building on Chromium Embedded Framework (CEF) adds what WebKit cannot:

- **Chrome DevTools Protocol (CDP)** — attach Playwright (`connectOverCDP`) or any CDP client through a focus-safe proxy.
- **MV3 Chrome extensions** — load Chrome extensions (unpacked directories, `.zip`, or `.crx`) into persistent profiles.
- **Full Chromium compatibility** — sites, WebAuthn passkeys, mobile emulation, and web APIs that expect Chrome.

![Autoweb Dashboard showing four parallel agent workspaces](docs/screenshots/dashboard.png)

*Live Dashboard (`⌘D` or `autoweb dashboard -o`) showing four parallel agent workspaces, their profile type (`ephemeral` vs. named), last command, and an active `ask` handoff.*

---

## Quick example

```sh
# Open a site in an isolated workspace (ephemeral profile by default)
autoweb -w fix-login open https://app.example.com

# Inspect the page as an accessibility tree with stable [ref=eN] handles
autoweb -w fix-login snapshot

# Click and fill; each reply includes a ### Changes diff of what updated
autoweb -w fix-login fill 'role=textbox[name="Email"]' "alice@example.com"
autoweb -w fix-login fill 'role=textbox[name="Password"]' --secret-cmd 'pass show app.example.com'
autoweb -w fix-login click 'role=button[name="Sign in"]'

# Wait for navigation, check for console errors, and clean up
autoweb -w fix-login wait --url /dashboard
autoweb -w fix-login console list error
autoweb -w fix-login close
```

---

## Why autoweb?

### Never steals focus
CLI commands never activate Autoweb, raise its window, or steal keyboard input. File uploads (`upload`) and downloads (`download`) bypass macOS `NSOpenPanel` / `NSSavePanel` dialogs, and the built-in CDP proxy intercepts `Page.bringToFront` and `Target.activateTarget` so even attached Playwright scripts cannot yank focus away from your editor.

### Parallel workspaces & persistent profiles
- **Workspaces (`-w <name>`)** isolate each agent's tabs and give it a private clipboard (`clipboard get|set`) separate from your Mac's clipboard. Agent tabs are muted by default, idle tabs automatically unload after 30 minutes to save memory, `tab clone` duplicates a tab along with its `sessionStorage`, and `ws status [name]` reports each workspace's tabs, URL, console/network errors, and pending `ask` state.
- **Ephemeral vs. named profiles (`-p <name>`)**: Without `-p`, a workspace starts in a clean, extension-free in-memory profile that vanishes on `close`. With `-p work`, logins, cookies, `localStorage`, virtual passkeys, per-profile proxies, and MV3 extensions persist across runs and can be shared concurrently across workspaces.
- **Runtime settings (`config set <key> <value>`)** resolve per tab as workspace > profile (`-p`) > global (`--global`) > default, and a change applies to open tabs at once. `images off` stops image requests. `autoplay off` (the default) holds video and audio until a click or key press. `back-forward-cache off` makes Back and Forward load a fresh page. `proxy <url>` routes traffic; `config set proxy <url> --global` covers every workspace and profile that sets no proxy of its own, and `direct` on a profile opts it out.

### Token-efficient snapshots & smart targeting
- `snapshot` emits a compact accessibility tree with persistent `[ref=eN]` handles that work across open shadow roots and cross-origin iframes.
- Target elements by ref (`e12`), ARIA role (`role=button[name="Save"]`), text (`text="Save"`), or CSS selector, with `>> nth=0` disambiguation.
- Actions auto-wait for visibility and enabled state, detect occluding overlays, run at human speed by default (or `--instant`), and return a `### Changes` diff so agents rarely need to re-snapshot after every click.
- `batch` runs a list of commands in one round-trip: the CLI checks every step first, the app runs them in order and stops at the first failure, and the reply has one step summary plus a single `### Page` for the end state.
- `wait` blocks until an element, text, URL, load state, matching network response (`--response <glob>` with optional `--status`), JavaScript predicate (`--fn`), or console message (`--console`) fires.
- Extract clean readable articles with `markdown` (powered by [Defuddle](https://github.com/kepano/defuddle)) or search the full tree with `find`.
- Read structured parts of a page: `forms` lists each form's fields with label, name, value, checked, required, disabled, and validation message (password values show as `<hidden>`); `tables` prints each visible table as a GitHub-flavored markdown table; `links` lists visible links with text and resolved URLs (`--max-results`, default 100). Each takes an optional target to read one part of the page.

### Secrets, 1Password, and human handoff
- **Zero-leak credentials**: Pass `--secret-cmd` (e.g. `pass`, `op`, `bw`) or `--secret-file` to `fill`, `storage set`, `open --basic-auth`, or `profile proxy set`. The secret is never passed on the command line or stored in the agent transcript, and is redacted to `<hidden>` in replies, snapshots, evals, and logs.
- **Login detection & `ask` bar**: When a page requires login, MFA, or SSO, autoweb flags it in `### Page`. The agent runs `autoweb ask "Please sign in" --url /dashboard`, which reveals a non-activating inline Ask Bar with a native **1Password** button (`⌘\`) that fills credentials (including two-step forms and TOTP codes) via trusted CDP input—and resumes the agent automatically as soon as the condition is met or you click Done.
- **Dock badge & notifications for `ask`**: The Dock icon shows how many workspaces are waiting on `ask`. When an agent asks while you are in another app, Autoweb posts a macOS notification with the workspace name and the question (secrets hidden). Click it to bring Autoweb forward on the waiting tab. The notification goes away when the ask ends. Autoweb never comes forward on its own.

| Parallel workspaces in the sidebar | Inline `ask` handoff with 1Password (`⌘\`) |
| --- | --- |
| ![Autoweb sidebar with parallel agent workspaces](docs/screenshots/workspace.png) | ![Autoweb inline Ask Bar with 1Password button](docs/screenshots/ask-bar.png) |

### Chrome DevTools Protocol & MV3 extensions
- `autoweb -w task cdp url` returns a loopback URL for Playwright's `chromium.connectOverCDP(url)`. Playwright coexists with `autoweb` CLI commands, cannot raise the window, and `browser.close()` cleanly disconnects without killing the app.
- `autoweb ext load ./my-extension` stages Manifest V3 extensions from an unpacked directory, `.zip`, or `.crx` archive for persistent profiles.

### Debugging, mocking, media, and recording
- **Inspect & mock**: `log` (and the in-app `⇧⌘L` activity drawer) for recent workspace commands, `console list`, `net list`, `net show`, `net export` (HAR 1.2), glob-based `net mock` for stubbing API responses, and on-demand Chrome DevTools (`⌥⌘I` or tab context menu) when you want to inspect a tab yourself.
- **Visuals & exports**: Element or full-page `screenshot` (`--2x`, `--annotate` Set-of-Marks `[eN]` ref overlays), built-in visual diffs (`screenshot --baseline old.png --diff-out diff.png` reports the changed pixel count and percentage and marks the changed pixels), `pdf`, and 30 fps H.264 demo recordings (`video start`) with animated cursor, click rings, and idle trimming.
- **Privacy, state & emulation**: Real Chromium `viewport emulate` with device presets (`iphone`, `ipad`, `pixel`, `desktop`, `off`) and `--color-scheme`, `--reduced-motion`, `--timezone`, `--locale`, and `--user-agent` overrides; browser `permissions grant|reset` (`geolocation`, `notifications`, `clipboard-read`, `camera`, `microphone`, and more); per-workspace EasyList/uBO `adblock`, fake `geo` location, fake camera/microphone `media` (test pattern or `.mp4`), `storage` (`localStorage` and `sessionStorage`), Playwright `state save|load`, cookie management, and CDP WebAuthn `passkey` management.

### Record a tab

Run `autoweb -w demo video start demo.mp4` on the Mac with the target tab selected.
Add `--no-cursor` to hide the moving cursor. Add `--no-clicks` to hide click rings. You can use both flags.

Use `video pause` and `video resume` in the same workspace to omit work from the MP4.
Remove private content from the page before you resume. The recorder stays on the original tab.
Use `video status` to check the state and path. Use `video stop` to save the MP4, even while paused.

### Native MCP server (stdio)
Connect any Model Context Protocol (MCP) client directly to `autoweb mcp` with no external wrapper or Node.js process:

```json
{
  "mcpServers": {
    "autoweb": {
      "command": "autoweb",
      "args": ["mcp"]
    }
  }
}
```

`autoweb mcp` speaks newline-delimited JSON-RPC 2.0 over stdin/stdout, exposes Autoweb's browser commands as structured `autoweb_*` tools (`autoweb_open`, `autoweb_snapshot`, `autoweb_click`, `autoweb_screenshot`, `autoweb_net_list`, etc.), and returns screenshots (`autoweb_screenshot`, `autoweb_dashboard -o`) inline as MCP `image` content blocks alongside text output.

### Remote Linux VMs over Tailscale
Drive your Mac's Chromium browser from headless Linux devboxes or CI VMs over Tailscale:

```sh
# On your Mac: install the loopback LaunchAgent and expose it as svc:autoweb
autoweb serve install
```

From any Linux VM on your tailnet (x86_64 or arm64), download the zero-dependency Python 3 remote CLI from the Mac host and run the exact same `autoweb` commands. Endpoint discovery is automatic (`svc:autoweb` or macOS peers on port `19415`), each VM defaults to its own hostname workspace, and file arguments (`screenshot -o`, `pdf`, `net export`, `download`, `upload`, `state`, `media`) transfer transparently over HTTPS. See [skill/SKILL.md](skill/SKILL.md#remote-linux-vms-via-tailscale) for the one-line bootstrap snippet.

---

## Command overview

Run `autoweb help` for all flags or `autoweb help <command>` for detailed options. Every command supports `--raw` (plain output, metadata on stderr), `--json` (structured output), and `-o <path>` (CLI writes the file directly).

| Category | Commands |
| --- | --- |
| **Navigation** | `open`, `goto`, `back`, `forward`, `reload`, `history`, `tab list\|new\|select\|close\|clone` |
| **Reading** | `snapshot`, `find`, `markdown`, `forms`, `tables`, `links`, `eval` (`js`), `screenshot` (`--annotate`, `--baseline`, `--diff-out`), `pdf` |
| **Interaction** | `click`, `check`, `uncheck`, `hover`, `drag`, `fill`, `select`, `type`, `press`, `scroll`, `highlight`, `mouse`, `key` |
| **Sequences** | `batch [file]` (JSON array or JSONL, from a file or stdin; not available to remote clients) |
| **Waiting & handoff** | `wait` (`--text`, `--url`, `--gone`, `--enabled`, `--load`, `--response` `[--status]`, `--fn`, `--console`), `ask`, `dialog accept\|dismiss\|status` |
| **Files & state** | `upload`, `download`, `cookie`, `storage list\|get\|set\|delete\|clear` (`--scope local\|session`), `state save\|load`, `clipboard get\|set`, `passkey list\|delete` |
| **Debugging & CDP** | `log`, `console list\|clear`, `net list\|show\|export\|clear\|mock\|mocks\|unmock`, `cdp url\|targets\|call`, `ext list\|load\|remove` |
| **Emulation & media** | `viewport get\|resize\|emulate`, `permissions grant\|reset`, `adblock status\|update`, `geo set\|clear\|get`, `media set\|clear\|get`, `video start\|pause\|resume\|stop\|status` |
| **App & remote** | `ws list\|status\|close\|close-all`, `profile list\|delete\|proxy`, `config get\|set\|unset\|list`, `dashboard`, `show`, `mcp`, `serve`, `install`, `update` |

---

## Keyboard shortcuts

When you interact with the Autoweb window directly:

| Shortcut | Action |
| --- | --- |
| `⌘D` | Toggle live thumbnail Dashboard |
| `⇧⌘L` | Toggle the activity log of the shown workspace (recent agent commands, duration, ok or error) |
| `⌘K` | Fuzzy tab & workspace switcher |
| `⌃⇥` | Recent tabs switcher |
| `⌘S` | Toggle sidebar |
| `⌘\` | Autofill login with 1Password |
| `⌘L` | Open location |
| `⌘T` / `⇧⌘N` | New tab / New workspace |
| `⌘F` / `⌘G` / `⇧⌘G` | Find in page / Next / Previous |
| `⌘,` | Settings (theme, Chrome UI scale, global config except `proxy`, extensions, passkeys) |
| `⇧⌘0` | Show browser |
| `⌥⌘I` | Toggle Chrome DevTools for the current tab |

---

## Architecture

- **`AutowebCore` (pure Swift)** — CLI parser, IPC protocol, native stdio MCP server, target selector parsing, snapshot formatting, secret redaction, network mock rules, adblock filter lists, Tailscale HTTP bridge, and update verification. Compiles and passes unit tests without a CEF checkout.
- **`CEFBridge` & `CEFHelper` (Objective-C++ / C++20)** — Thin wrapper around Chromium Embedded Framework, loaded dynamically at runtime via `CefScopedLibraryLoader`.
- **`AutowebApp` (Swift / AppKit / SwiftUI)** — Single-window native macOS app hosting CEF browser views, the live Dashboard, inline Ask/Find bars, 1Password autofill, `CDPProxy`, and per-workspace command queues.
- **`autoweb` CLI & `autoweb-remote.py`** — Thin native CLI talking to the running app over a local socket, plus a stdlib-only Python 3 remote CLI served over Tailscale.

---

## Install

Requires **macOS 15+** on **Apple Silicon**.

### Homebrew

```sh
brew install gstark/tap/autoweb

# Install the agent skill for Claude Code, Codex, and Antigravity
autoweb install skill
```

### Build from source

Requires Xcode / Swift toolchain, `cmake`, `ninja`, and `just`.

```sh
# 1. Fetch prebuilt CEF and build libcef_dll_wrapper (cached in ~/Library/Caches/autoweb/cef)
scripts/fetch-cef.sh

# 2. Build and install /Applications/Autoweb.app and link the `autoweb` CLI
just install

# 3. Install the agent skill for Claude Code, Codex, and Antigravity
autoweb install skill
```

### Testing & packaging

```sh
# Pure-Swift unit tests (works with or without .cef)
just test

# Isolated end-to-end selftest suite against a built Autoweb.app
just selftest

# Build a signed release DMG (pass --dry-run to skip notarization)
just dmg --dry-run
```

For the full agent usage guide, patterns, and troubleshooting, see [skill/SKILL.md](skill/SKILL.md).

---

## Credits

- Inspired by [agweb](https://github.com/paul-nameless/agweb) by paul-nameless.
- Readable article extraction powered by [Defuddle](https://github.com/kepano/defuddle) (MIT, Steph Ango).

## License

MIT. See [LICENSE](LICENSE).
