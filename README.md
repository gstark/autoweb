# autoweb

A browser for coding agents on macOS, built on Chromium.

autoweb is the Chromium sibling of [agweb](https://github.com/paul-nameless/agweb), which runs on WebKit. The goal is the same: one window that never takes focus, driven by agents from the shell, with a dashboard that shows every agent's tabs live.

Chromium adds what WebKit cannot give agweb:

- The Chrome DevTools Protocol, so Playwright and other CDP tools can attach.
- Chrome extensions.
- Sites that only work in Chrome.

## Build, Install, and Test

Requires macOS 15+ (Apple Silicon), Xcode/Swift toolchain, `cmake`, `ninja`, and `just`.

```sh
# 1. Fetch prebuilt CEF and build libcef_dll_wrapper (cached across worktrees)
scripts/fetch-cef.sh

# 2. Build and install /Applications/Autoweb.app and link the `autoweb` CLI
just install

# 3. Install the agent skill for Claude Code, Codex, and Antigravity
autoweb install skill

# Run unit tests (works with or without .cef)
just test
```

See [skill/SKILL.md](skill/SKILL.md) for the full CLI usage guide, agent patterns, and remote Tailscale setup.
