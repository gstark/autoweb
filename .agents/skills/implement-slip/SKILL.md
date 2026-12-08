---
name: implement-slip
description: >-
  Coordinate one slip task of autoweb from brief to commit, or the children of a
  parent task one at a time. Briefs subagents in T3 worktrees, reviews their
  work independently, merges to main, and records results in slip. Use when the
  user invokes /implement-slip or explicitly asks to run the implement-slip
  coordinator loop on a slip task.
---

# Implement a slip task (autoweb)

You are the coordinator. Subagents write the code; you decide, brief, review, verify, commit, and merge.

The argument is a slip task ID (e.g. `dhd6olgv` or a parent like `t33t307u`). With no argument, choose the next ready task yourself (below) and run the loop on it. A task with open children is a parent: run the loop on its children, not on the parent (see "A parent task"). Tasks live in `slip`, never in markdown plan files.

## Slip quick reference

```bash
slip                                  # Open tasks of this project as a tree
slip list --ready                     # Open tasks with no open blockers and not on hold
slip list <parent-id> --ready         # Ready children of a parent task
slip show <id>                        # Full description, subtasks, blockers, and files
slip start <id>                       # Record start time
slip edit <id> -d "<description>"     # Update description
slip create "<name>" -d "<desc>" [-p <prio>] [--parent <id>]
slip block <id> --by <blocker-id>
slip done <id> -r "<result>" [--commit HEAD]
```

Do not put slip IDs in commits, pull requests, or repository docs. Describe the work instead.

## Choosing the task when none is given

1. **List ready candidates.** Run `slip list --ready`.
   - Skip any task whose description starts with `Building: <session> since <date>` (another session owns it).
   - Skip any task whose files overlap an active slice in flight: check `t3_thread_list` for running children and `git worktree list` + `git -C <path> status --short` in the main checkout.
2. **Pick by priority, then unblocking power.** Prefer the lowest `[pN]` priority first. Within the same priority, pick the candidate that unblocks the most downstream tasks (`slip show` / tree order), breaking ties by tree order.
3. **State the choice and go.** Tell Gavin which task you picked, why (queue order vs unblocks), what it unblocks, and the runner-up — then proceed without waiting. Use `ask_question` only when nothing is buildable or the top two are a genuine toss-up.

## Roles and delegation

Call `orchestrator_capabilities` once per thread before your first `delegate_task` to see which providers and models are enabled on this machine.

| Slice | Preferred provider / model | Notes |
| --- | --- | --- |
| AppKit / SwiftUI UI, window focus chrome, complex architecture | `claudeAgent` / `claude-opus-5-5` (or available Antigravity Neon if Opus is busy) | Strong macOS UI and systems judgment |
| `AutowebCore`, `CEFBridge` (C/ObjC++), CLI, scripts, tests | Alternate across enabled providers (`antigravity` / Neon, `claudeAgent` / Opus 5.5, or `codex` / Astra if enabled) | Keep work balanced across free models |

Rules:
- **Always delegate slices via T3 Code's `delegate_task`** with `mode: "async"` and `isolation: "worktree"` (never native subagents for implementation slices, never create a worktree in the shell). That keeps `/Users/gstark/dev/personal/autoweb` clean on `main` and lets T3 track each child thread and worktree.
- When multiple models are free for a slice, alternate so the same model does not take every slice in a row, and name the model in your report. Never switch to an unasked disabled provider; pick strictly from enabled providers reported by `orchestrator_capabilities`.
- Each child gets an explicit **allowed paths** list and **never commits** and **never edits slip**.
- Two children may run in parallel only when their allowed path lists are completely disjoint and neither depends on the other's branch.

## Autoweb invariants (non-negotiable in every brief and review)

1. **Never steals focus.** Launches use `/usr/bin/open -g -n`; windows reopen behind other apps (`orderBack(nil)`); programmatic loads/clicks/keys/CDP calls (`Page.bringToFront`) never activate `Autoweb`, raise its window, pop OS sheets/pickers, or leak macOS Secure Event Input. Verify with `lsappinfo front` and `ioreg -l -w 0 | grep SecureInputPID` whenever focus or input is touched.
2. **Prebuilt Chromium only.** Never compile Chromium from source. CEF binaries come from pinned Spotify CEF Automated Builds (`macosarm64`) cached outside individual worktrees (e.g., `~/Library/Caches/autoweb/cef` or the main checkout's `.cef/` via `AUTOWEB_CEF_DIR`) so worktrees reuse the prebuilt framework without re-downloading.
3. **Isolated testing.** Test builds use `scripts/build.sh --test <dir>` (`.test` bundle ID) and an isolated `AUTOWEB_ROOT=/tmp/aw-<slip-id>` — never touch `~/Library/Application Support/autoweb`. Test-only environment hooks are strictly ignored outside `.test` bundle IDs; no test-specific logic leaks into production behavior.
4. **Clean code & comments.** Comments explain *why* (CEF/AppKit quirks, constraints, measurements), never restate code. Keep sensitive runtime files `0600`. Ask Gavin via `ask_question` before adding any external third-party dependency beyond prebuilt CEF and `defuddle.js`.

## Loop (single actionable task)

If the task has open children, use **A parent task** below instead.

1. **Read the task.** Run `slip show <id>`, its parent epic, and every closed blocker (their results carry prior decisions and spike findings). Run `slip start <id>` and prepend `Building: <this thread's title> since <YYYY-MM-DD>` to the task description with `slip edit <id> -d` so other sessions skip it. If the task requires an unapproved external dependency or an unanswered product choice, ask Gavin with `ask_question` now before delegating.
2. **Pin the decisions.** Decide everything you would otherwise reject in review: file layout, Swift/ObjC++/C API boundaries, CLI flags/output shapes, error messages, verification commands, and which `agweb` reference files (`/Users/gstark/dev/public/agweb`) to mirror or deliberately diverge from. Put all of these under `## Decided` in the brief.
3. **Split into slices** (1 slice for focused tasks; 2+ only when cleanly separable with disjoint paths). Shared root files (`README.md`, `AGENTS.md`, `Package.swift` when shared across parallel slices) stay coordinated by you or serialized one slice at a time. Check `git worktree list` and `git -C <path> status --short` for conflicts with any other active worktrees.
4. **Brief** from [brief.md](./brief.md). Paste the full template filled in. Every path is absolute or relative to `$ROOT` (which the child discovers via `git rev-parse --show-toplevel`). Include the exact verify commands and any active sibling worktrees.
5. **Delegate** with `delegate_task`, `mode: "async"`, `isolation: "worktree"`, `title: "<slip id> <short scope>"`, `clientRequestId: "<slip id>-<slug>-r1"`. End your turn so T3 wakes you when the child finishes — never poll `task_status`.
6. **Review** with [review.md](./review.md) inside the child's worktree. A child's report is a claim, not proof — verify everything yourself. Fix tiny polish issues yourself; for substantive issues, launch a fresh round-2 `delegate_task` (`-r2`) carrying the original brief, your findings, and any child responses (never `t3_thread_send`).
7. **Commit, merge, and record in slip.** Commit the slice's files on the worktree branch (concise message describing the work; no AI attribution or `Co-Authored-By`; no slip IDs), fast-forward `main` (or rebase + re-verify if `main` moved), remove the worktree and branch, drop the `Building:` line, and close the task with `slip done <id> -r "<result>" --commit HEAD` (including verification evidence, decisions, and follow-up tasks created).
8. **Report** concisely to Gavin: task closed, model used, commit hash, verification summary, notable decisions/deviations, and what is ready next.

## A parent task

When `slip show <id>` shows open subtasks, treat `<id>` as a parent:

1. **Read and claim the parent.** Read its description for phase rules and exit criteria. Run `slip start <parent id>` and prepend `Building: <this thread's title> since <YYYY-MM-DD>`.
2. **Collect upfront decisions.** Read all open children. If any child explicitly asks for a decision from Gavin or introduces a new dependency, batch those questions into `ask_question` before starting the first child and write the answers into each child with `slip edit`.
3. **List ready children.** Run `slip list <parent id> --ready`. Order by lowest `[pN]` priority, then tree order. Re-run after every `slip done` because closing a child may unblock others.
4. **Execute children cleanly.** Run Steps 1–7 of the Loop on each ready child. Run two ready children concurrently only if their allowed paths are strictly disjoint; otherwise run one at a time so each worktree branches from a `main` containing the prior child.
5. **Stop after each priority level.** When the last child at priority `[pN]` closes, report the level's results to Gavin and pause — unless Gavin explicitly asked you to run straight through.
6. **Stuck child.** If a child fails a second review round or hits an external blocker, leave it open, remove its `Building:` line, record what happened and what it needs in its description (or `slip hold` if waiting on an outside event), and continue with any unblocked sibling that does not depend on it.
7. **Close the parent.** Once all children are closed (and phase exit criteria met), remove `Building:` and close the parent with `slip done <parent id> -r "<summary of children, commits, and key decisions>"`.

## Gavin in a child thread

Gavin may occasionally answer or steer a child thread directly. Before every commit, check `git status` for unexpected files, check `task_status` for a `latestTerminalRunId` newer than what you reviewed, and call `t3_thread_read` on the child if anything changed.
