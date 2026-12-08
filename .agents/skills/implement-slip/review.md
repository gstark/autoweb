# Review a slice before committing (autoweb)

Run every check yourself inside the child's worktree using absolute paths (reported by the child or listed via `git worktree list`). `/Users/gstark/dev/personal/autoweb` is the main checkout; do not edit it until Step 6. A child's green report is a claim, not evidence.

## 1. Drift & thread check

- Run `git -C <worktree> status --short` and confirm every changed/untracked file is on the brief's allowed paths list. Investigate anything unexpected before touching it.
- Check `task_status` on the child task. If `latestTerminalRunId` is newer than the run you are reviewing, call `t3_thread_read` on the child in case Gavin intervened directly.
- Never commit `.cef/`, build artifacts, logs, temp roots, or slip IDs.

## 2. Read the diff in full

Read every added and modified file (Swift, C/ObjC++, shell scripts, Info.plists, tests) against the brief's `## Decided` section and `autoweb` invariants:
- **Focus invariance**: no calls that activate the app or raise the window on agent paths (`NSApp.activate`, `makeKeyAndOrderFront` outside explicit human actions, unguarded `Page.bringToFront`, leaked Secure Event Input).
- **Prebuilt CEF & clean bundle**: no Chromium source builds; nested CEF Helper `.app` bundles carry `LSUIElement=YES` and derived bundle IDs; `.cef/` stays gitignored and reusable across worktrees.
- **Isolation & security**: test hooks gated on `.test` bundle ID; sensitive runtime files created `0600`; secrets redacted to `<hidden>` and never logged.
- **Comments & minimalism**: comments capture *why* (CEF/AppKit behavior, constraints), no dead code or unasked backwards-compatibility shims, no unapproved dependencies.

Defensible micro-decisions beyond the brief can stay (note them in the slip result). Violations of `Decided` or invariants go back in a fresh round-2 `delegate_task` (`-r2`). Fix trivial one-line nits yourself.

## 3. Run verification independently

In `<worktree>`, run all checks relevant to the slice yourself:
- Unit tests (when `Package.swift` / `Tests/` exist):
  `CC=/usr/bin/clang swift test`
- Isolated test bundle build & signature check (when app/CEF/scripts changed):
  `scripts/build.sh --test /tmp/aw-review-<slip-id>`
  `codesign --verify --deep --strict /tmp/aw-review-<slip-id>/Autoweb.app`
- Automated spike / E2E selftest (when present), using an isolated `AUTOWEB_ROOT=/tmp/aw-review-<slip-id>/root` and confirming `lsappinfo front` never switches to `Autoweb` during automated actions.
- Clean up `/tmp/aw-review-<slip-id>` and ensure no lingering `Autoweb` test processes remain.

## 4. Test-first & behavior evidence

- Confirm every behavior in `## Decided` has a real test or executable proof (not mocks hiding runtime behavior).
- Confirm tests exercise public interfaces (CLI, socket protocol, CEF/CDP observable behavior) and clean up any temp processes/files.

## 5. Commit, fast-forward merge, and clean up

Stage only the slice's intended files by name and commit on the worktree's branch with a clear, concise message describing the work (no AI attribution, no `Co-Authored-By`, no slip IDs):

```bash
git -C <worktree> add <files...>
git -C <worktree> commit -m "<concise message>"
```

Bring the commit onto `main` in the main checkout and clean up:

```bash
git -C /Users/gstark/dev/personal/autoweb merge --ff-only <branch>
git -C /Users/gstark/dev/personal/autoweb worktree remove <worktree>
git -C /Users/gstark/dev/personal/autoweb branch -d <branch>
```

If `main` moved since the worktree branched, rebase in the worktree (`git -C <worktree> rebase main`), re-run Step 3 verification, then fast-forward merge and clean up.

## 6. Update slip and report

1. Remove any `Building: ...` line from the task description if leaving it open, or close it directly:
   ```bash
   slip done <id> -r "<what shipped, key decisions/deviations, exact verification commands and pass counts, follow-ups>" --commit HEAD
   ```
2. Create separate `slip create` tasks for any discovered follow-ups (and wire blockers if needed).
3. Report concisely to Gavin:
   - Slip task closed, model used, and commit hash on `main`
   - Verification table (commands + observed results)
   - Decisions / deviations / follow-up tasks created
   - Next ready task(s) from `slip list --ready`
