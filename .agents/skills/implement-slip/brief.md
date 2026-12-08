# Brief template: autoweb implementation slice

Paste in full, replace every `{{...}}`, delete nothing else. Delegate via `delegate_task` with `mode: "async"`, `isolation: "worktree"`.

---

Act as the implementation sub-agent for this task.

You are implementing slip task `{{task id}}` of `autoweb`: {{one-line scope}}.

Your checkout is the isolated git worktree T3 created for you on its own branch. Find it once with `git rev-parse --show-toplevel` and use that absolute path (written `$ROOT` below) in every command and file path. Never edit `/Users/gstark/dev/personal/autoweb` directly — that is the main checkout, and the coordinator merges your branch into `main`.

**DO NOT COMMIT.** The coordinator reviews your working tree, runs verification independently, commits, and updates `slip`.

Other children running in parallel (their branches also merge into `main`): {{agent: paths, or "none"}}.

**Allowed paths:** You may create or modify ONLY:
{{allowed paths}}

Leave every other file untouched. Do not run `git stash`, `git checkout -- .`, `git reset`, or anything that alters files outside your scope. Do not create, edit, or close `slip` tasks. If you discover a required file outside your allowed list, stop and report it.

## Read first

1. Current repo files: {{list relevant files in $ROOT, e.g. $ROOT/README.md, $ROOT/Package.swift, existing bridge/app/core files}}.
2. Reference from `agweb` (read-only inspiration, do not edit): {{paths under /Users/gstark/dev/public/agweb/... or "none"}}.
3. Prior spike / blocker decisions from slip: {{key decisions/results from closed blockers, or "none"}}.

## Hard rules

- **Never build Chromium from source.** Reuse prebuilt Spotify CEF (`macosarm64`). Look for an existing cached CEF checkout in `$AUTOWEB_CEF_DIR`, `/Users/gstark/dev/personal/autoweb/.cef`, or `~/Library/Caches/autoweb/cef` before downloading.
- **Never steal focus.** Never activate `Autoweb.app` or raise its window during agent actions; use `/usr/bin/open -g -n` and `window.orderBack(nil)`. No OS dialogs, alerts, or file pickers on agent paths.
- **Isolated tests only.** Never touch `~/Library/Application Support/autoweb`. Always build test copies with `scripts/build.sh --test <tmp-dir>` and run with `AUTOWEB_ROOT=/tmp/aw-{{task id}}`. Clean up temp directories and quit test instances when done.
- **No test-only code in production.** Any test-only env hook must be gated strictly on the `.test` bundle identifier.
- **No new external dependencies** without stopping and reporting why one is needed.
- **Comments explain why, not what** (CEF/AppKit constraints, focus behavior, measurements).
- **Use full paths for OS commands** where appropriate; check `CC=/usr/bin/clang` if Swift/Clang wrappers interfere.

## Test first

Work in vertical slices: write a failing unit or integration test for one behavior, implement the minimal clean code to pass it, then move to the next behavior. Tests should assert public/observable behavior (protocol framing, CLI output, focus invariance, DOM/CDP state), not fragile private internals. Keep a list of tests in the order you wrote them for your report.

## Decided (build exactly this)

{{exact file paths, symbols/APIs, CLI flags/outputs, error handling, CEF settings/handlers, edge cases}}

## Build

{{numbered list of concrete deliverables}}

## Verify (from `$ROOT`)

```bash
{{exact commands to run, e.g.:
CC=/usr/bin/clang swift test
scripts/build.sh --test /tmp/aw-{{task id}}
codesign --verify --deep --strict /tmp/aw-{{task id}}/Autoweb.app
...
}}
```

## Report, briefly

1. Worktree path (`$ROOT`) and branch name.
2. Files added and modified.
3. Verification commands run and exact pass/fail output counts.
4. Tests written in order with the behavior each drove.
5. Decisions made where the brief left room (one sentence each).
6. Deviations from the brief, blockers, or follow-ups discovered.
7. Any unexpected files you saw change.
