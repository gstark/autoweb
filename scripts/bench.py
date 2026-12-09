#!/usr/bin/env python3
"""Reproducible local benchmark comparing autoweb, agweb, and playwright-cli.

Spins up a local HTTP server (Python stdlib only) serving a realistic multi-element
page, then benchmarks each available browser automation CLI on:
  - Cold start + open
  - Repeated goto
  - Repeated snapshot
  - Repeated eval
  - Resident memory (RSS, MB) across the full browser process tree

`autoweb` is required (auto-detected at build/Autoweb.app/Contents/Helpers/autoweb or
passed via --autoweb-bin). `agweb` and `playwright-cli` are optional and skipped
gracefully when not installed on the machine.

Usage:
  scripts/bench.py [--runs 5] [--elements 200] [--json]
  scripts/bench.py --autoweb-bin build/Autoweb.app/Contents/Helpers/autoweb
"""

from __future__ import annotations

import argparse
import ctypes
import http.server
import json
import os
import platform
import shlex
import shutil
import signal
import socketserver
import statistics
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Optional
from urllib.parse import urlparse


EVAL_EXPR = "() => document.querySelectorAll('article.card, tbody tr').length"


def _load_responsibility_fn():
    """Return macOS responsibility_get_pid_responsible_for_pid if available."""
    try:
        fn = ctypes.CDLL(None).responsibility_get_pid_responsible_for_pid
        fn.argtypes = [ctypes.c_int]
        fn.restype = ctypes.c_int
        return fn
    except Exception:
        return None


_RESPONSIBLE_FN = _load_responsibility_fn()


def build_test_page(item_count: int) -> str:
    """Generate a realistic self-contained multi-element HTML page."""
    nav_links = "".join(
        f'<a href="#section-{i}" class="nav-link">Section {i}</a>'
        for i in range(1, 9)
    )
    cards = "".join(
        f"""
        <article class="card" data-id="{i}">
          <header class="card-head">
            <h3><a href="#item-{i}">Task Item {i}</a></h3>
            <span class="badge">{("Active" if i % 3 else "Review")}</span>
          </header>
          <p class="summary">
            Automated browser benchmark fixture item {i} with interactive controls,
            metadata, and realistic DOM depth for accessibility tree snapshots.
          </p>
          <div class="controls">
            <label><input type="checkbox" name="done-{i}" {"checked" if i % 4 == 0 else ""}> Done</label>
            <input type="text" aria-label="Note for item {i}" placeholder="Add note {i}" value="note-{i}">
            <button type="button" data-action="inspect-{i}">Inspect {i}</button>
            <button type="button" data-action="archive-{i}">Archive</button>
          </div>
        </article>"""
        for i in range(item_count)
    )
    rows = "".join(
        f"""
        <tr>
          <td>{i + 1}</td>
          <td><a href="#row-{i}">Record {i + 1}</a></td>
          <td>owner-{i % 17}@example.test</td>
          <td>{(i * 37) % 1000}.{(i * 13) % 100:02d}</td>
          <td><button type="button">Select {i + 1}</button></td>
        </tr>"""
        for i in range(item_count)
    )
    return f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Autoweb Benchmark Page ({item_count} items)</title>
  <style>
    body {{ font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 24px; color: #1b1f23; }}
    header.top {{ display: flex; gap: 16px; align-items: center; flex-wrap: wrap; border-bottom: 1px solid #ddd; padding-bottom: 12px; }}
    nav {{ display: flex; gap: 10px; flex-wrap: wrap; }}
    .toolbar {{ display: flex; gap: 12px; margin: 16px 0; align-items: center; }}
    .grid {{ display: grid; grid-template-columns: repeat(auto-fill, minmax(280px, 1fr)); gap: 12px; }}
    .card {{ border: 1px solid #d0d7de; border-radius: 8px; padding: 12px; }}
    .card-head {{ display: flex; justify-content: space-between; align-items: center; }}
    .badge {{ background: #eef2ff; color: #3730a3; padding: 2px 8px; border-radius: 12px; font-size: 12px; }}
    .controls {{ display: flex; gap: 8px; flex-wrap: wrap; align-items: center; margin-top: 8px; }}
    table {{ width: 100%; border-collapse: collapse; margin-top: 24px; }}
    th, td {{ border: 1px solid #d0d7de; padding: 6px 10px; text-align: left; }}
  </style>
</head>
<body>
  <header class="top">
    <h1>Autoweb Benchmark Dashboard</h1>
    <nav aria-label="Primary">{nav_links}</nav>
  </header>
  <main>
    <section aria-label="Search and Filters" class="toolbar">
      <label for="search">Search</label>
      <input id="search" type="search" placeholder="Filter {item_count} items">
      <label for="status">Status</label>
      <select id="status">
        <option value="all">All</option>
        <option value="active">Active</option>
        <option value="review">Review</option>
      </select>
      <button id="apply-filter" type="button">Apply Filter</button>
      <button id="reset-filter" type="button">Reset</button>
    </section>
    <section aria-label="Cards" class="grid">
      {cards}
    </section>
    <section aria-label="Data Table">
      <h2>Records Table</h2>
      <table>
        <thead>
          <tr><th>ID</th><th>Name</th><th>Owner</th><th>Score</th><th>Action</th></tr>
        </thead>
        <tbody>
          {rows}
        </tbody>
      </table>
    </section>
  </main>
  <script>
    window.__benchReady = true;
    window.__itemCount = {item_count};
    document.getElementById('apply-filter').addEventListener('click', () => {{
      const q = document.getElementById('search').value.toLowerCase();
      for (const card of document.querySelectorAll('article.card')) {{
        card.hidden = q.length > 0 && !card.textContent.toLowerCase().includes(q);
      }}
    }});
  </script>
</body>
</html>
"""


class LocalFixtureServer:
    """In-process local HTTP server serving the benchmark page with no-store headers."""

    def __init__(self, html: str) -> None:
        self._payload = html.encode("utf-8")
        self._server: Optional[socketserver.ThreadingTCPServer] = None
        self._thread: Optional[threading.Thread] = None
        self.base_url: str = ""

    def start(self) -> str:
        payload = self._payload

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                path = urlparse(self.path).path
                if path in ("/", "/index.html", "/page"):
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                elif path == "/blocklist.txt":
                    body = b"||127.0.0.1^*bench-block\n"
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, format: str, *args) -> None:  # noqa: A002
                pass

        class ReusableTCPServer(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self._server = ReusableTCPServer(("127.0.0.1", 0), Handler)
        port = self._server.server_address[1]
        self.base_url = f"http://127.0.0.1:{port}"
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return self.base_url

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
            self._server = None


def list_processes() -> dict[int, tuple[int, int, str]]:
    """Return pid -> (ppid, rss_kb, command) via ps."""
    proc = subprocess.run(
        ["ps", "-axo", "pid=,ppid=,rss=,command="],
        capture_output=True,
        text=True,
        check=False,
    )
    table: dict[int, tuple[int, int, str]] = {}
    for line in proc.stdout.splitlines():
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
            rss_kb = int(parts[2])
        except ValueError:
            continue
        table[pid] = (ppid, rss_kb, parts[3])
    return table


def matching_pids(pattern: str) -> set[int]:
    """Return PIDs whose command line contains `pattern`."""
    me = os.getpid()
    return {
        pid
        for pid, (_, _, cmd) in list_processes().items()
        if pid != me and pattern in cmd
    }


def collect_process_tree(root_pids: set[int]) -> tuple[set[int], float]:
    """Collect root_pids plus all descendants and macOS responsible children; return (pids, rss_mb)."""
    if not root_pids:
        return set(), 0.0
    table = list_processes()
    members = {pid for pid in root_pids if pid in table}
    if not members:
        return set(), 0.0

    if _RESPONSIBLE_FN is not None:
        for pid in table:
            try:
                owner = _RESPONSIBLE_FN(pid)
            except Exception:
                continue
            if owner in members:
                members.add(pid)

    changed = True
    while changed:
        changed = False
        for pid, (ppid, _, _) in table.items():
            if ppid in members and pid not in members:
                members.add(pid)
                changed = True

    rss_kb = sum(table[pid][1] for pid in members if pid in table)
    return members, rss_kb / 1024.0


@dataclass
class OpStats:
    samples_ms: list[float] = field(default_factory=list)
    error: Optional[str] = None

    @property
    def median_ms(self) -> Optional[float]:
        if not self.samples_ms:
            return None
        return round(statistics.median(self.samples_ms), 1)

    @property
    def min_ms(self) -> Optional[float]:
        if not self.samples_ms:
            return None
        return round(min(self.samples_ms), 1)

    @property
    def max_ms(self) -> Optional[float]:
        if not self.samples_ms:
            return None
        return round(max(self.samples_ms), 1)

    def to_dict(self) -> dict:
        return {
            "median_ms": self.median_ms,
            "min_ms": self.min_ms,
            "max_ms": self.max_ms,
            "samples_ms": [round(s, 1) for s in self.samples_ms],
            "error": self.error,
        }


@dataclass
class ToolResult:
    name: str
    command: str
    cold_open_ms: Optional[float] = None
    goto: OpStats = field(default_factory=OpStats)
    snapshot: OpStats = field(default_factory=OpStats)
    eval_op: OpStats = field(default_factory=OpStats)
    rss_idle_mb: Optional[float] = None
    rss_peak_mb: Optional[float] = None
    process_count: int = 0
    error: Optional[str] = None

    def to_dict(self) -> dict:
        return {
            "name": self.name,
            "command": self.command,
            "cold_open_ms": round(self.cold_open_ms, 1) if self.cold_open_ms is not None else None,
            "goto": self.goto.to_dict(),
            "snapshot": self.snapshot.to_dict(),
            "eval": self.eval_op.to_dict(),
            "rss_idle_mb": round(self.rss_idle_mb, 1) if self.rss_idle_mb is not None else None,
            "rss_peak_mb": round(self.rss_peak_mb, 1) if self.rss_peak_mb is not None else None,
            "process_count": self.process_count,
            "error": self.error,
        }


def run_timed(
    cmd: list[str],
    *,
    env: dict[str, str],
    cwd: str,
    timeout: float,
) -> tuple[float, int, str]:
    """Run command and return (elapsed_ms, returncode, error_summary)."""
    start = time.perf_counter()
    try:
        proc = subprocess.run(
            cmd,
            env=env,
            cwd=cwd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired:
        elapsed = (time.perf_counter() - start) * 1000.0
        return elapsed, 124, f"timeout after {timeout:.0f}s"
    elapsed = (time.perf_counter() - start) * 1000.0
    if proc.returncode == 0:
        return elapsed, 0, ""
    output = (proc.stderr or proc.stdout or "").strip().splitlines()
    summary = output[-1][:180] if output else f"exit {proc.returncode}"
    return elapsed, proc.returncode, summary


def terminate_pids(pids: set[int], label: str) -> None:
    """Wait briefly for PIDs to exit, then SIGTERM and SIGKILL any stragglers."""
    if not pids:
        return
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        alive = {p for p in pids if p in list_processes()}
        if not alive:
            return
        time.sleep(0.1)

    alive = {p for p in pids if p in list_processes()}
    for pid in alive:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    time.sleep(0.5)
    alive = {p for p in pids if p in list_processes()}
    if alive:
        print(
            f"bench: force-killing lingering {label} pids: {sorted(alive)}",
            file=sys.stderr,
        )
        for pid in alive:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass


def measure_ops(
    result: ToolResult,
    *,
    run_cmd: Callable[[list[str]], tuple[float, int, str]],
    sample_rss: Callable[[], tuple[int, float]],
    goto_cmd: Callable[[int], list[str]],
    snapshot_cmd: Callable[[], list[str]],
    eval_cmd: Callable[[], list[str]],
    warmup: int,
    runs: int,
) -> None:
    """Run warmup + measured goto, snapshot, and eval iterations while tracking peak RSS."""
    peak_mb = result.rss_idle_mb or 0.0
    peak_procs = result.process_count

    def record_rss() -> None:
        nonlocal peak_mb, peak_procs
        procs, mb = sample_rss()
        if mb > peak_mb:
            peak_mb = mb
        if procs > peak_procs:
            peak_procs = procs

    for w in range(warmup):
        run_cmd(goto_cmd(1000 + w))
        run_cmd(snapshot_cmd())
        run_cmd(eval_cmd())
        record_rss()

    for i in range(runs):
        elapsed, rc, err = run_cmd(goto_cmd(i + 1))
        record_rss()
        if rc != 0:
            result.goto.error = result.goto.error or err
        else:
            result.goto.samples_ms.append(elapsed)

    for _ in range(runs):
        elapsed, rc, err = run_cmd(snapshot_cmd())
        record_rss()
        if rc != 0:
            result.snapshot.error = result.snapshot.error or err
        else:
            result.snapshot.samples_ms.append(elapsed)

    for _ in range(runs):
        elapsed, rc, err = run_cmd(eval_cmd())
        record_rss()
        if rc != 0:
            result.eval_op.error = result.eval_op.error or err
        else:
            result.eval_op.samples_ms.append(elapsed)

    result.rss_peak_mb = peak_mb if peak_mb > 0 else None
    result.process_count = peak_procs


def benchmark_autoweb(
    binary: str,
    base_url: str,
    root_dir: str,
    *,
    warmup: int,
    runs: int,
    timeout: float,
) -> ToolResult:
    """Benchmark autoweb in an isolated AUTOWEB_ROOT."""
    resolved = os.path.realpath(binary)
    result = ToolResult(name="autoweb", command=resolved)

    os.makedirs(root_dir, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith("AUTOWEB_")}
    env["AUTOWEB_ROOT"] = root_dir
    env["AUTOWEB_INSTANT"] = "1"

    bundle_macos = str(Path(resolved).resolve().parent.parent / "MacOS" / "Autoweb")
    before_pids = matching_pids(bundle_macos)
    launched_roots: set[int] = set()
    tracked_all: set[int] = set()

    def run_cmd(args: list[str]) -> tuple[float, int, str]:
        return run_timed([resolved, *args], env=env, cwd="/tmp", timeout=timeout)

    def discover_roots() -> set[int]:
        nonlocal launched_roots
        new_pids = matching_pids(bundle_macos) - before_pids
        if new_pids:
            launched_roots |= new_pids
        return launched_roots

    def sample_rss() -> tuple[int, float]:
        nonlocal tracked_all
        roots = discover_roots()
        members, mb = collect_process_tree(roots)
        tracked_all |= members
        return len(members), mb

    try:
        print(f"bench: running autoweb ({resolved}) ...", file=sys.stderr)
        elapsed, rc, err = run_cmd(["-w", "bench", "open", f"{base_url}/page?n=0"])
        if rc != 0:
            result.error = f"open failed: {err}"
            return result
        result.cold_open_ms = elapsed

        time.sleep(0.5)
        procs, idle_mb = sample_rss()
        result.rss_idle_mb = idle_mb if idle_mb > 0 else None
        result.process_count = procs

        measure_ops(
            result,
            run_cmd=run_cmd,
            sample_rss=sample_rss,
            goto_cmd=lambda i: ["-w", "bench", "goto", f"{base_url}/page?n={i}"],
            snapshot_cmd=lambda: ["-w", "bench", "snapshot"],
            eval_cmd=lambda: ["-w", "bench", "eval", EVAL_EXPR],
            warmup=warmup,
            runs=runs,
        )
    finally:
        sample_rss()
        subprocess.run([resolved, "-w", "bench", "close"], env=env, cwd="/tmp", capture_output=True, check=False)
        subprocess.run([resolved, "quit"], env=env, cwd="/tmp", capture_output=True, check=False)
        terminate_pids(tracked_all | discover_roots(), "autoweb")
    return result


def benchmark_agweb(
    binary: str,
    base_url: str,
    root_dir: str,
    *,
    warmup: int,
    runs: int,
    timeout: float,
) -> ToolResult:
    """Benchmark agweb in an isolated AGWEB_ROOT."""
    resolved = os.path.realpath(binary)
    result = ToolResult(name="agweb", command=resolved)

    os.makedirs(root_dir, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith("AGWEB_")}
    env["AGWEB_ROOT"] = root_dir
    env["AGWEB_INSTANT"] = "1"
    env["AGWEB_ADBLOCK_LISTS"] = f"{base_url}/blocklist.txt"
    env["AGWEB_UPDATE_FEED"] = f"{base_url}/none.json"

    bundle_macos = str(Path(resolved).resolve().parent.parent / "MacOS") + "/"
    before_pids = matching_pids(bundle_macos)
    launched_roots: set[int] = set()
    tracked_all: set[int] = set()
    suite = "agweb.root" + root_dir.replace("/", "_")

    def run_cmd(args: list[str]) -> tuple[float, int, str]:
        return run_timed([resolved, *args], env=env, cwd="/tmp", timeout=timeout)

    def discover_roots() -> set[int]:
        nonlocal launched_roots
        new_pids = matching_pids(bundle_macos) - before_pids
        if new_pids:
            launched_roots |= new_pids
        return launched_roots

    def sample_rss() -> tuple[int, float]:
        nonlocal tracked_all
        roots = discover_roots()
        members, mb = collect_process_tree(roots)
        tracked_all |= members
        return len(members), mb

    try:
        print(f"bench: running agweb ({resolved}) ...", file=sys.stderr)
        t0 = time.perf_counter()
        _, rc, err = run_cmd(["-w", "bench", "open", f"{base_url}/page?n=0"])
        if rc != 0:
            result.error = f"open failed: {err}"
            return result
        _, rc_wait, err_wait = run_cmd(["-w", "bench", "wait", "--load"])
        if rc_wait != 0:
            result.error = f"wait --load failed: {err_wait}"
            return result
        result.cold_open_ms = (time.perf_counter() - t0) * 1000.0

        time.sleep(0.5)
        procs, idle_mb = sample_rss()
        result.rss_idle_mb = idle_mb if idle_mb > 0 else None
        result.process_count = procs

        measure_ops(
            result,
            run_cmd=run_cmd,
            sample_rss=sample_rss,
            goto_cmd=lambda i: ["-w", "bench", "goto", f"{base_url}/page?n={i}"],
            snapshot_cmd=lambda: ["-w", "bench", "snapshot"],
            eval_cmd=lambda: ["-w", "bench", "eval", EVAL_EXPR],
            warmup=warmup,
            runs=runs,
        )
    finally:
        sample_rss()
        subprocess.run([resolved, "-w", "bench", "close"], env=env, cwd="/tmp", capture_output=True, check=False)
        subprocess.run([resolved, "quit"], env=env, cwd="/tmp", capture_output=True, check=False)
        terminate_pids(tracked_all | discover_roots(), "agweb")
        subprocess.run(["defaults", "delete", suite], capture_output=True, check=False)
        prefs = os.path.expanduser(f"~/Library/Preferences/{suite}.plist")
        if os.path.exists(prefs):
            try:
                os.remove(prefs)
            except OSError:
                pass
    return result


def benchmark_playwright(
    cmd_parts: list[str],
    base_url: str,
    work_dir: str,
    session: str,
    *,
    warmup: int,
    runs: int,
    timeout: float,
) -> ToolResult:
    """Benchmark playwright-cli in an isolated named session."""
    result = ToolResult(name="playwright-cli", command=" ".join(cmd_parts))
    os.makedirs(work_dir, exist_ok=True)
    env = dict(os.environ)
    tracked_all: set[int] = set()

    def run_cmd(args: list[str]) -> tuple[float, int, str]:
        return run_timed([*cmd_parts, f"-s={session}", *args], env=env, cwd=work_dir, timeout=timeout)

    def discover_roots() -> set[int]:
        me = os.getpid()
        table = list_processes()
        return {
            pid
            for pid, (ppid, _, cmd) in table.items()
            if pid != me and ppid != me and session in cmd and f"-s={session}" not in cmd
        }

    def sample_rss() -> tuple[int, float]:
        nonlocal tracked_all
        roots = discover_roots()
        members, mb = collect_process_tree(roots)
        tracked_all |= members
        return len(members), mb

    try:
        print(f"bench: running playwright-cli ({' '.join(cmd_parts)}) ...", file=sys.stderr)
        elapsed, rc, err = run_cmd(["open", f"{base_url}/page?n=0"])
        if rc != 0:
            result.error = f"open failed: {err}"
            return result
        result.cold_open_ms = elapsed

        time.sleep(0.5)
        procs, idle_mb = sample_rss()
        result.rss_idle_mb = idle_mb if idle_mb > 0 else None
        result.process_count = procs

        measure_ops(
            result,
            run_cmd=run_cmd,
            sample_rss=sample_rss,
            goto_cmd=lambda i: ["goto", f"{base_url}/page?n={i}"],
            snapshot_cmd=lambda: ["snapshot"],
            eval_cmd=lambda: ["eval", EVAL_EXPR],
            warmup=warmup,
            runs=runs,
        )
    finally:
        sample_rss()
        subprocess.run([*cmd_parts, f"-s={session}", "close"], env=env, cwd=work_dir, capture_output=True, check=False)
        terminate_pids(tracked_all | discover_roots(), "playwright-cli")
    return result


def fmt_ms(value: Optional[float], error: Optional[str] = None) -> str:
    if error:
        return f"ERR ({error[:32]})"
    if value is None:
        return "-"
    return f"{value:.1f} ms"


def fmt_mb(peak: Optional[float], idle: Optional[float]) -> str:
    if peak is None:
        return "-"
    if idle is not None:
        return f"{peak:.0f} MB (idle {idle:.0f} MB)"
    return f"{peak:.0f} MB"


def format_markdown(results: list[ToolResult], meta: dict) -> str:
    lines = [
        f"## Autoweb Benchmark ({meta['elements']} items, {meta['runs']} runs, {meta['machine']})",
        "",
        "| Tool | Cold start + open | goto (median) | snapshot (median) | eval (median) | Peak RSS (tree) |",
        "|---|---:|---:|---:|---:|---:|",
    ]
    for r in results:
        if r.error:
            lines.append(f"| {r.name} | ERR: {r.error} | - | - | - | - |")
            continue
        lines.append(
            f"| {r.name} "
            f"| {fmt_ms(r.cold_open_ms)} "
            f"| {fmt_ms(r.goto.median_ms, r.goto.error)} "
            f"| {fmt_ms(r.snapshot.median_ms, r.snapshot.error)} "
            f"| {fmt_ms(r.eval_op.median_ms, r.eval_op.error)} "
            f"| {fmt_mb(r.rss_peak_mb, r.rss_idle_mb)} |"
        )
    return "\n".join(lines)


def detect_autoweb(repo_root: Path, explicit: Optional[str]) -> str:
    if explicit:
        path = Path(explicit).expanduser()
        if not path.is_file() or not os.access(path, os.X_OK):
            sys.exit(f"bench: --autoweb-bin is not executable: {path}")
        return str(path)

    candidates = [
        os.environ.get("AUTOWEB_CLI"),
        str(repo_root / "build" / "Autoweb.app" / "Contents" / "Helpers" / "autoweb"),
        shutil.which("autoweb"),
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    sys.exit(
        "bench: autoweb binary not found; build it with scripts/build.sh "
        "or pass --autoweb-bin <path>"
    )


def detect_agweb(explicit: Optional[str], skip: bool) -> Optional[str]:
    if skip:
        return None
    if explicit is not None:
        if explicit == "":
            return None
        path = Path(explicit).expanduser()
        if not path.is_file() or not os.access(path, os.X_OK):
            sys.exit(f"bench: --agweb-bin is not executable: {path}")
        return str(path)
    return shutil.which("agweb")


def detect_playwright(explicit: Optional[str], skip: bool) -> Optional[list[str]]:
    if skip:
        return None
    if explicit is not None:
        if explicit == "":
            return None
        parts = shlex.split(explicit)
        if not parts:
            return None
        if not shutil.which(parts[0]) and not (os.path.isfile(parts[0]) and os.access(parts[0], os.X_OK)):
            sys.exit(f"bench: --playwright-cmd executable not found: {parts[0]}")
        return parts
    found = shutil.which("playwright-cli")
    return [found] if found else None


def machine_summary() -> str:
    model = subprocess.run(
        ["sysctl", "-n", "hw.model"], capture_output=True, text=True, check=False
    ).stdout.strip()
    mac_ver = platform.mac_ver()[0]
    parts = [p for p in [model, platform.machine(), f"macOS {mac_ver}" if mac_ver else ""] if p]
    return ", ".join(parts) if parts else platform.platform()


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Reproducible benchmark comparing autoweb, agweb, and playwright-cli "
        "on cold start + open, goto, snapshot, eval, and resident memory (RSS)."
    )
    parser.add_argument(
        "--autoweb-bin",
        help="Path to autoweb CLI (default: build/Autoweb.app/Contents/Helpers/autoweb or PATH).",
    )
    parser.add_argument(
        "--agweb-bin",
        default=None,
        help="Path to agweb CLI (optional; auto-detected on PATH if present).",
    )
    parser.add_argument(
        "--playwright-cmd",
        default=None,
        help="Command for playwright-cli, e.g. 'playwright-cli' or 'npx playwright-cli' "
        "(optional; auto-detected on PATH if present).",
    )
    parser.add_argument(
        "--skip-agweb",
        action="store_true",
        help="Skip benchmarking agweb even if installed.",
    )
    parser.add_argument(
        "--skip-playwright",
        action="store_true",
        help="Skip benchmarking playwright-cli even if installed.",
    )
    parser.add_argument(
        "--runs",
        type=int,
        default=5,
        help="Measured iterations per operation (default: 5).",
    )
    parser.add_argument(
        "--warmup",
        type=int,
        default=1,
        help="Warmup iterations per operation before timing (default: 1).",
    )
    parser.add_argument(
        "--elements",
        type=int,
        default=200,
        help="Number of cards and table rows generated on the local test page (default: 200).",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=60.0,
        help="Per-command timeout in seconds (default: 60).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print structured JSON output to stdout instead of a Markdown table.",
    )
    parser.add_argument(
        "--json-out",
        metavar="PATH",
        help="Write structured JSON results to PATH (can be combined with Markdown stdout).",
    )
    args = parser.parse_args(argv)
    if args.runs < 1:
        parser.error("--runs must be >= 1")
    if args.warmup < 0:
        parser.error("--warmup must be >= 0")
    if args.elements < 1:
        parser.error("--elements must be >= 1")
    return args


def main(argv: Optional[list[str]] = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    repo_root = Path(__file__).resolve().parent.parent

    autoweb_bin = detect_autoweb(repo_root, args.autoweb_bin)
    agweb_bin = detect_agweb(args.agweb_bin, args.skip_agweb)
    playwright_cmd = detect_playwright(args.playwright_cmd, args.skip_playwright)

    pid = os.getpid()
    aw_root = f"/tmp/aw-bench-{pid}"
    agw_root = f"/tmp/agw-bench-{pid}"
    pw_dir = f"/tmp/pw-bench-{pid}"
    pw_session = f"aw-bench-{pid}"

    server = LocalFixtureServer(build_test_page(args.elements))
    results: list[ToolResult] = []
    skipped: list[str] = []

    def handle_signal(signum: int, _frame) -> None:
        raise KeyboardInterrupt(f"signal {signum}")

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGHUP, handle_signal)

    try:
        base_url = server.start()
        results.append(
            benchmark_autoweb(
                autoweb_bin,
                base_url,
                aw_root,
                warmup=args.warmup,
                runs=args.runs,
                timeout=args.timeout,
            )
        )

        if agweb_bin:
            results.append(
                benchmark_agweb(
                    agweb_bin,
                    base_url,
                    agw_root,
                    warmup=args.warmup,
                    runs=args.runs,
                    timeout=args.timeout,
                )
            )
        else:
            skipped.append("agweb")
            print("bench: skipping agweb (not found)", file=sys.stderr)

        if playwright_cmd:
            results.append(
                benchmark_playwright(
                    playwright_cmd,
                    base_url,
                    pw_dir,
                    pw_session,
                    warmup=args.warmup,
                    runs=args.runs,
                    timeout=args.timeout,
                )
            )
        else:
            skipped.append("playwright-cli")
            print("bench: skipping playwright-cli (not found)", file=sys.stderr)
    except KeyboardInterrupt:
        print("bench: interrupted; cleaning up", file=sys.stderr)
        return 130
    finally:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        server.stop()
        for path in (aw_root, agw_root, pw_dir):
            shutil.rmtree(path, ignore_errors=True)

    meta = {
        "date": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "machine": machine_summary(),
        "runs": args.runs,
        "warmup": args.warmup,
        "elements": args.elements,
        "skipped": skipped,
    }
    payload = {
        "meta": meta,
        "results": [r.to_dict() for r in results],
    }

    if args.json_out:
        out_path = Path(args.json_out).expanduser()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        print(format_markdown(results, meta))

    return 1 if any(r.error for r in results) else 0


if __name__ == "__main__":
    raise SystemExit(main())
